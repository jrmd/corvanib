import Foundation

/// Schema, lossless atomization, CRF decoders, safety kernel, and renderer for Corvanib Tagger.
enum TaggerSchema {
    struct Atom: Equatable {
        var core: String
        var sep: String
    }

    struct RuntimeConfig: Decodable {
        struct ActionCRF: Decodable {
            let start: [Double]
            let end: [Double]
            let trans: [[Double]]
        }
        struct PunctPair: Decodable {
            let weight: [[Double]]
            let bias: [Double]
        }
        let schema_version: Int
        let backbone: String
        let max_seq_len: Int
        let action_crf: ActionCRF
        let punct_pair: PunctPair
    }

    static let actKeep = 0
    static let actSDel = 1
    static let actBDel = 2
    static let actIDel = 3
    static let actEDel = 4
    static let numActions = 5

    static let spanNames = [
        "O",
        "B_NUM", "I_NUM",
        "B_PRICE", "I_PRICE",
        "B_TIME", "I_TIME",
        "B_PCT", "I_PCT",
        "B_ORD", "I_ORD",
        "B_SMALL", "I_SMALL",
        "B_EMAIL", "I_EMAIL",
    ]
    static let numSpans = spanNames.count // 15

    static let punctKeepRaw = 0
    static let punctNone = 1
    static let punctComma = 2
    static let punctPeriod = 3
    static let punctQuestion = 4
    static let punctExclamation = 5
    static let punctColon = 6
    static let punctSemicolon = 7
    static let punctNewline = 8
    static let punctNewpara = 9
    static let punctCommaNewline = 10
    static let punctCommaNewpara = 11
    static let punctColonNewline = 12
    static let punctPeriodNewline = 13
    static let punctPeriodNewpara = 14
    static let punctQuestionNewpara = 15
    static let punctHyphen = 16
    static let numPuncts = 17
    static let punctProjDim = 64

    static let caseKeepRaw = 0
    static let caseLower = 1
    static let caseCapFirst = 2
    static let caseAllCaps = 3
    static let numCases = 4

    static func punctRender(_ id: Int) -> (trail: String, sep: String) {
        switch id {
        case punctNone: return ("", " ")
        case punctComma: return (",", " ")
        case punctPeriod: return (".", " ")
        case punctQuestion: return ("?", " ")
        case punctExclamation: return ("!", " ")
        case punctColon: return (":", " ")
        case punctSemicolon: return (";", " ")
        case punctNewline: return ("", "\n")
        case punctNewpara: return ("", "\n\n")
        case punctCommaNewline: return (",", "\n")
        case punctCommaNewpara: return (",", "\n\n")
        case punctColonNewline: return (":", "\n")
        case punctPeriodNewline: return (".", "\n")
        case punctPeriodNewpara: return (".", "\n\n")
        case punctQuestionNewpara: return ("?", "\n\n")
        case punctHyphen: return ("-", "")
        default: return ("", " ")
        }
    }

    // MARK: - Atomization

    static func atomize(_ text: String) -> [Atom] {
        atomizeMappingSeams(text, seamUTF16Offsets: []).atoms
    }

    static func atomizeMappingSeams(_ text: String, seamUTF16Offsets: [Int]) -> (atoms: [Atom], chunkSeamAtoms: Set<Int>) {
        var atoms: [Atom] = []
        var atomUTF16Ends: [Int] = []
        let chars = Array(text)
        let n = chars.count
        var i = 0
        var utf16Cursor = 0
        while i < n && chars[i].isWhitespace {
            utf16Cursor += chars[i].utf16.count
            i += 1
        }
        while i < n {
            let start = i
            let chunkUTF16Start = utf16Cursor
            while i < n && !chars[i].isWhitespace {
                utf16Cursor += chars[i].utf16.count
                i += 1
            }
            let chunk = String(chars[start..<i])
            let wsStart = i
            while i < n && chars[i].isWhitespace {
                utf16Cursor += chars[i].utf16.count
                i += 1
            }
            let chunkUTF16EndWithWS = utf16Cursor
            let wsRaw = String(chars[wsStart..<i])
            let normWS: String
            if wsRaw.contains("\n\n") { normWS = "\n\n" }
            else if wsRaw.contains("\n") { normWS = "\n" }
            else if !wsRaw.isEmpty { normWS = " " }
            else { normWS = "" }

            if !chunk.contains("://") && !chunk.contains("@") && !chunk.hasPrefix("--") {
                let splitParts = splitOnDashes(chunk)
                if splitParts.count > 1 {
                    var k = 0
                    var subCursor = chunkUTF16Start
                    while k < splitParts.count {
                        let core = splitParts[k]
                        let dash = k + 1 < splitParts.count ? splitParts[k + 1] : ""
                        let isLast = (k + 2 >= splitParts.count)
                        subCursor += (core as NSString).length + (dash as NSString).length
                        let pieceEnd = isLast ? chunkUTF16EndWithWS : subCursor
                        if !core.isEmpty {
                            atoms.append(Atom(core: core, sep: isLast ? (dash + normWS) : dash))
                            atomUTF16Ends.append(pieceEnd)
                        } else if !dash.isEmpty && !atoms.isEmpty {
                            atoms[atoms.count - 1].sep += dash + (isLast ? normWS : "")
                            atomUTF16Ends[atomUTF16Ends.count - 1] = pieceEnd
                        }
                        k += 2
                    }
                    continue
                }
            }
            atoms.append(Atom(core: chunk, sep: normWS))
            atomUTF16Ends.append(chunkUTF16EndWithWS)
        }

        var chunkSeamAtoms = Set<Int>()
        if !seamUTF16Offsets.isEmpty && atoms.count > 1 {
            let sorted = seamUTF16Offsets.sorted()
            var atomIdx = 0
            for offset in sorted {
                guard offset > 0 else { continue }
                while atomIdx < atomUTF16Ends.count && atomUTF16Ends[atomIdx] < offset {
                    atomIdx += 1
                }
                if atomIdx < atoms.count - 1 {
                    chunkSeamAtoms.insert(atomIdx)
                }
            }
        }
        return (atoms, chunkSeamAtoms)
    }

    /// Splits a token on U+2014 (—), U+2013 (–), or internal `--`, alternating `[core, dash, core, ...]`.
    private static func splitOnDashes(_ s: String) -> [String] {
        let chars = Array(s)
        var parts: [String] = []
        var buf = ""
        var i = 0
        while i < chars.count {
            if chars[i] == "\u{2014}" || chars[i] == "\u{2013}" {
                parts.append(buf)
                parts.append(String(chars[i]))
                buf = ""
                i += 1
            } else if chars[i] == "-" && i + 1 < chars.count && chars[i + 1] == "-" {
                parts.append(buf)
                parts.append("--")
                buf = ""
                i += 2
            } else {
                buf.append(chars[i])
                i += 1
            }
        }
        parts.append(buf)
        return parts
    }

    private static let leadQuoteSet: Set<Character> = ["\"", "'", "(", "[", "{"]
    private static let trailClauseSet: Set<Character> = [",", ".", "!", "?", ";", ":"]

    static func splitCorePunct(_ core: String) -> (lead: String, bare: String, trail: String) {
        let chars = Array(core)
        var li = 0
        while li < chars.count && leadQuoteSet.contains(chars[li]) { li += 1 }
        var ti = chars.count
        while ti > li && trailClauseSet.contains(chars[ti - 1]) { ti -= 1 }
        return (String(chars[0..<li]), String(chars[li..<ti]), String(chars[ti..<chars.count]))
    }

    static func hasTerminalPunct(_ core: String) -> Bool {
        if core.contains("://") || core.contains("@") { return false }
        var s = core
        while let last = s.last, "\"')]}".contains(last) { s.removeLast() }
        guard let last = s.last else { return false }
        return ".?!".contains(last)
    }

    static func applyCase(_ word: String, caseID: Int) -> String {
        guard !word.isEmpty, caseID != caseKeepRaw else { return word }
        switch caseID {
        case caseLower:
            return word.lowercased()
        case caseCapFirst:
            let chars = Array(word)
            for idx in chars.indices where chars[idx].isLetter {
                let up = String(chars[idx]).uppercased()
                return String(chars[..<idx]) + up + String(chars[(idx + 1)...])
            }
            return word
        case caseAllCaps:
            return word.uppercased()
        default:
            return word
        }
    }

    // MARK: - CRF Decoders

    static func decodeActionCRF(
        emissions: [[Double]],
        start: [Double],
        end: [Double],
        trans: [[Double]],
        keepBias: Double = 0.0,
        minSpanProb: Double = 0.0
    ) -> [Int] {
        let T = emissions.count
        guard T > 0 else { return [] }
        let negInf = -1e9
        let validStarts: Set<Int> = [actKeep, actSDel, actBDel]
        let validEnds: Set<Int> = [actKeep, actSDel, actEDel]

        var sEff = start
        var eEff = end
        var tEff = trans
        for s in 0..<numActions {
            if !validStarts.contains(s) { sEff[s] = negInf }
            if !validEnds.contains(s) { eEff[s] = negInf }
        }
        for prev in 0..<numActions {
            let allowed: Set<Int> = (prev == actBDel || prev == actIDel) ? [actIDel, actEDel] : validStarts
            for nxt in 0..<numActions where !allowed.contains(nxt) {
                tEff[prev][nxt] = negInf
            }
        }
        if keepBias != 0.0 {
            for s in 1..<numActions {
                sEff[s] -= keepBias
                tEff[actKeep][s] -= keepBias
            }
        }

        // Viterbi
        var dp = Array(repeating: Array(repeating: negInf, count: numActions), count: T)
        var bp = Array(repeating: Array(repeating: 0, count: numActions), count: T)
        for s in 0..<numActions { dp[0][s] = sEff[s] + emissions[0][s] }
        if T > 1 {
            for t in 1..<T {
                for cur in 0..<numActions {
                    var bestVal = negInf
                    var bestPrev = 0
                    for prev in 0..<numActions {
                        let v = dp[t - 1][prev] + tEff[prev][cur]
                        if v > bestVal { bestVal = v; bestPrev = prev }
                    }
                    bp[t][cur] = bestPrev
                    dp[t][cur] = bestVal + emissions[t][cur]
                }
            }
        }
        var path = Array(repeating: 0, count: T)
        var bestLast = negInf
        var bestState = 0
        for s in 0..<numActions {
            let v = dp[T - 1][s] + eEff[s]
            if v > bestLast { bestLast = v; bestState = s }
        }
        path[T - 1] = bestState
        if T > 1 {
            for t in stride(from: T - 2, through: 0, by: -1) {
                path[t] = bp[t + 1][path[t + 1]]
            }
        }

        guard minSpanProb > 0.0 else { return path }

        // Exact forward-backward joint span posterior gate
        var alpha = Array(repeating: Array(repeating: negInf, count: numActions), count: T)
        for s in 0..<numActions { alpha[0][s] = sEff[s] + emissions[0][s] }
        if T > 1 {
            for t in 1..<T {
                for cur in 0..<numActions {
                    var col = [Double](repeating: negInf, count: numActions)
                    for prev in 0..<numActions { col[prev] = alpha[t - 1][prev] + tEff[prev][cur] }
                    alpha[t][cur] = logSumExp(col) + emissions[t][cur]
                }
            }
        }
        let logZ = logSumExp((0..<numActions).map { alpha[T - 1][$0] + eEff[$0] })
        var beta = Array(repeating: Array(repeating: negInf, count: numActions), count: T)
        beta[T - 1] = eEff
        if T > 1 {
            for t in stride(from: T - 2, through: 0, by: -1) {
                for prev in 0..<numActions {
                    var row = [Double](repeating: negInf, count: numActions)
                    for nxt in 0..<numActions { row[nxt] = tEff[prev][nxt] + emissions[t + 1][nxt] + beta[t + 1][nxt] }
                    beta[t][prev] = logSumExp(row)
                }
            }
        }

        var i = 0
        while i < T {
            if path[i] == actKeep { i += 1; continue }
            let a = i
            while i < T && path[i] != actKeep { i += 1 }
            let b = i - 1
            var cur = [Double](repeating: negInf, count: numActions - 1)
            if a == 0 {
                for s in 1..<numActions { cur[s - 1] = sEff[s] + emissions[0][s] }
            } else {
                for s in 1..<numActions {
                    let vals = (0..<numActions).map { alpha[a - 1][$0] + tEff[$0][s] }
                    cur[s - 1] = logSumExp(vals) + emissions[a][s]
                }
            }
            if b > a {
                for t in (a + 1)...b {
                    var nextCur = [Double](repeating: negInf, count: numActions - 1)
                    for s in 1..<numActions {
                        let vals = (1..<numActions).map { cur[$0 - 1] + tEff[$0][s] }
                        nextCur[s - 1] = logSumExp(vals) + emissions[t][s]
                    }
                    cur = nextCur
                }
            }
            let logSpan = logSumExp((1..<numActions).map { cur[$0 - 1] + beta[b][$0] })
            let prob = exp(min(0.0, logSpan - logZ))
            if prob < minSpanProb {
                for k in a...b { path[k] = actKeep }
            }
        }
        return path
    }

    static func decodeSpanBIO(emissions: [[Double]]) -> [Int] {
        let T = emissions.count
        guard T > 0 else { return [] }
        let K = numSpans
        let negInf = -1e9
        var startM = Array(repeating: negInf, count: K)
        startM[0] = 0.0
        for b in stride(from: 1, to: K, by: 2) { startM[b] = 0.0 }
        var transM = Array(repeating: Array(repeating: negInf, count: K), count: K)
        for prev in 0..<K {
            transM[prev][0] = 0.0
            for b in stride(from: 1, to: K, by: 2) { transM[prev][b] = 0.0 }
            if prev > 0 {
                let iState = (prev % 2 == 1) ? prev + 1 : prev
                transM[prev][iState] = 0.0
            }
        }

        var dp = Array(repeating: Array(repeating: negInf, count: K), count: T)
        var bp = Array(repeating: Array(repeating: 0, count: K), count: T)
        for s in 0..<K { dp[0][s] = startM[s] + emissions[0][s] }
        if T > 1 {
            for t in 1..<T {
                for cur in 0..<K {
                    var bestVal = negInf
                    var bestPrev = 0
                    for prev in 0..<K {
                        let v = dp[t - 1][prev] + transM[prev][cur]
                        if v > bestVal { bestVal = v; bestPrev = prev }
                    }
                    bp[t][cur] = bestPrev
                    dp[t][cur] = bestVal + emissions[t][cur]
                }
            }
        }
        var path = Array(repeating: 0, count: T)
        var bestLast = negInf
        var bestState = 0
        for s in 0..<K where dp[T - 1][s] > bestLast { bestLast = dp[T - 1][s]; bestState = s }
        path[T - 1] = bestState
        if T > 1 {
            for t in stride(from: T - 2, through: 0, by: -1) {
                path[t] = bp[t + 1][path[t + 1]]
            }
        }
        return path
    }

    private static func logSumExp(_ values: [Double]) -> Double {
        guard let m = values.max(), m.isFinite else { return -1e9 }
        var sum = 0.0
        for v in values { sum += exp(v - m) }
        return m + log(sum)
    }

    // MARK: - Deterministic Safety Kernel

    private static let fillerWords: Set<String> = [
        "like", "basically", "so", "well", "right", "yeah", "oh", "okay", "ok",
        "you", "know", "i", "mean", "sort", "kind", "of",
    ]
    private static let spokenPunctWords: Set<String> = [
        "comma", "period", "full", "stop", "question", "exclamation", "mark", "point",
        "colon", "semicolon", "semi", "new", "line", "newline", "paragraph",
    ]
    private static let backtrackCueWords: Set<String> = [
        "no", "wait", "sorry", "actually", "mean", "meant", "scratch", "forget",
        "start", "again", "over", "rephrase", "rather", "make", "mind", "never",
        "correction", "nope", "nah", "oops", "whoops",
    ]
    private static let loneRestrictedFillers: Set<String> = [
        "of", "i", "you", "know", "mean", "sort", "kind", "new", "line", "full",
        "stop", "mark", "point", "question", "exclamation", "semi",
    ]
    private static let youKnowBefore: Set<String> = [
        "do", "don't", "did", "didn't", "if", "as", "let", "would", "should", "can", "could", "will", "might", "that",
    ]
    private static let youKnowAfter: Set<String> = [
        "where", "who", "what", "when", "why", "how", "if", "whether", "that", "the", "my", "our", "your",
        "this", "these", "those", "him", "her", "them", "about", "anyone", "someone", "nothing", "everything",
    ]
    private static let iMeanBefore: Set<String> = ["when", "whenever", "what", "whatever", "if", "that", "which"]
    private static let likeBefore: Set<String> = [
        "things", "thing", "stuff", "something", "anything", "nothing", "everything",
        "someone", "anyone", "everyone", "nobody",
        "look", "looks", "looked", "looking",
        "feel", "feels", "felt", "feeling",
        "sound", "sounds", "sounded", "sounding",
        "seem", "seems", "seemed", "seeming",
        "taste", "tastes", "tasted",
        "smell", "smells", "smelled",
        "more", "less",
    ]
    private static let likeDemonstrativeAfter: Set<String> = ["that", "this", "these", "those"]
    private static let likeDesireBefore: Set<String> = ["would", "wouldn't", "i'd", "we'd", "you'd", "he'd", "she'd", "they'd"]
    private static let likeDesireAfter: Set<String> = ["to", "a", "an", "the", "some", "it", "that", "this", "one"]
    private static let basicallyAnswerAfter: Set<String> = ["yes", "no", "yeah", "nope", "fine", "done", "right", "correct", "true", "false"]
    private static let yearPreps: Set<String> = ["in", "since", "until", "till", "from", "before", "after", "by", "around", "during", "year", "circa"]
    private static let months: Set<String> = ["january", "february", "march", "april", "may", "june", "july", "august", "september", "october", "november", "december"]
    private static let labelWords: Set<String> = [
        "room", "number", "no", "version", "v", "platform", "gate", "terminal", "level",
        "page", "chapter", "season", "episode", "series", "phase", "sprint", "issue", "ticket", "bay",
        "flat", "unit", "desk", "table", "step", "option", "plan", "tier", "screen", "slide", "figure",
        "section", "line", "row", "column", "court", "pitch", "studio", "block", "zone", "track", "part",
        "ios", "macos", "android", "windows", "python", "swift", "iphone", "pixel", "m", "lfm", "gpt",
        "week", "day", "year", "stage", "round", "lane", "bus", "route", "the", "a",
    ]
    private static let smallNumWords: Set<String> = ["one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
    private static let negationWords: Set<String> = [
        "not", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor",
        "don't", "doesn't", "didn't", "won't", "wouldn't", "can't", "cannot", "couldn't", "shouldn't",
        "isn't", "aren't", "wasn't", "weren't",
    ]
    private static let hesitationRegex = try! NSRegularExpression(pattern: "^(?:u+m+|u+h+|a+h+|e+r+m*|h+m+|m{2,})$")

    static func isHesitation(_ word: String) -> Bool {
        guard !word.isEmpty else { return false }
        let ns = word as NSString
        return hesitationRegex.firstMatch(in: word, range: NSRange(location: 0, length: ns.length)) != nil
    }

    private static func isFillerWord(_ word: String) -> Bool {
        fillerWords.contains(word) || isHesitation(word)
    }

    private static func isPunctuatedCleanLooking(_ atoms: [Atom]) -> Bool {
        guard let firstAtom = atoms.first, let lastAtom = atoms.last else { return false }
        let firstBare = splitCorePunct(firstAtom.core).bare
        guard let firstChar = firstBare.first, firstChar.isUppercase else { return false }
        let lastTrail = splitCorePunct(lastAtom.core).trail
        guard [".", "?", "!"].contains(lastTrail) else { return false }
        for a in atoms where isHesitation(splitCorePunct(a.core).bare.lowercased()) {
            return false
        }
        return true
    }

    private static func spanHasJustification(lows: [String], a: Int, b: Int, keep: [Bool]) -> Bool {
        let spanWords = Array(lows[a...b])
        guard !spanWords.isEmpty else { return true }

        if spanWords.allSatisfy({ isFillerWord($0) || spokenPunctWords.contains($0) || $0.isEmpty }) {
            if spanWords.count == 1 && loneRestrictedFillers.contains(spanWords[0]) {
                let prevW = (0..<a).reversed().first(where: { keep[$0] }).map { lows[$0] } ?? ""
                let nextW = ((b + 1)..<lows.count).first(where: { keep[$0] }).map { lows[$0] } ?? ""
                return spanWords[0] == prevW || spanWords[0] == nextW
            }
            return true
        }

        if spanWords.contains(where: { backtrackCueWords.contains($0) }) {
            if spanWords == ["rather", "not"] || spanWords == ["rather"] { return false }
            return true
        }

        var nextSurv: [String] = []
        for k in (b + 1)..<lows.count where keep[k] {
            nextSurv.append(lows[k])
            if nextSurv.count == 6 { break }
        }
        var prevSurv: [String] = []
        for k in stride(from: a - 1, through: 0, by: -1) where keep[k] {
            prevSurv.append(lows[k])
            if prevSurv.count == 6 { break }
        }
        prevSurv.reverse()

        let contentInSpan = spanWords.filter { !isFillerWord($0) && !spokenPunctWords.contains($0) && !$0.isEmpty }
        if !contentInSpan.isEmpty {
            if let firstNext = nextSurv.first, contentInSpan[0] == firstNext { return true }
            if contentInSpan.count <= 2 {
                let nextSlice = Set(nextSurv.prefix(3))
                let prevSlice = Set(prevSurv.suffix(3))
                if contentInSpan.allSatisfy({ nextSlice.contains($0) || prevSlice.contains($0) }) { return true }
            }
        }
        return false
    }

    static func applyActionSafety(atoms: [Atom], keep inputKeep: [Bool], protected: Set<String>) -> [Bool] {
        let n = atoms.count
        guard n > 0 else { return inputKeep }
        var keep = inputKeep
        let lows = atoms.map { splitCorePunct($0.core).bare.lowercased() }

        // 1. Context vetoes for lexical fillers that are real content
        for i in 0..<n {
            if i + 1 < n && lows[i] == "you" && lows[i + 1] == "know" && !keep[i] && !keep[i + 1] {
                var delEnd = i + 1
                while delEnd + 1 < n && !keep[delEnd + 1] { delEnd += 1 }
                let followedByCue = delEnd >= i + 2 && (i + 2...delEnd).contains(where: { backtrackCueWords.contains(lows[$0]) })
                if !followedByCue {
                    let prevW = i > 0 ? lows[i - 1] : ""
                    let prevTr = i > 0 ? splitCorePunct(atoms[i - 1].core).trail : ""
                    let nextW = i + 2 < n ? lows[i + 2] : ""
                    let nextSurv = ((i + 2)..<n).first(where: { keep[$0] }).map { lows[$0] } ?? ""
                    if (youKnowBefore.contains(prevW) && prevTr.isEmpty) || youKnowAfter.contains(nextW) || youKnowAfter.contains(nextSurv) {
                        keep[i] = true
                        keep[i + 1] = true
                    }
                }
            }
            if i + 1 < n && lows[i] == "i" && lows[i + 1] == "mean" && !keep[i] && !keep[i + 1] {
                if i > 0 && iMeanBefore.contains(lows[i - 1]) && splitCorePunct(atoms[i - 1].core).trail.isEmpty {
                    keep[i] = true
                    keep[i + 1] = true
                }
            }
            if lows[i] == "basically" && !keep[i] && i + 1 < n {
                if let nextSurvIdx = ((i + 1)..<n).first(where: { keep[$0] }), basicallyAnswerAfter.contains(lows[nextSurvIdx]) {
                    let betweenHasCue = ((i + 1)..<nextSurvIdx).contains(where: { backtrackCueWords.contains(lows[$0]) })
                    if !betweenHasCue { keep[i] = true }
                }
            }
            if lows[i] == "like" && !keep[i] && i > 0 {
                var delStart = i
                while delStart > 0 && !keep[delStart - 1] { delStart -= 1 }
                var delEnd = i
                while delEnd + 1 < n && !keep[delEnd + 1] { delEnd += 1 }
                let spanHasCue = (delStart...delEnd).contains(where: { backtrackCueWords.contains(lows[$0]) })
                if !spanHasCue {
                    let prevSurv = (0..<i).reversed().first(where: { keep[$0] }).map { lows[$0] } ?? ""
                    let nextSurv = ((i + 1)..<n).first(where: { keep[$0] }).map { lows[$0] } ?? ""
                    let prevTr = splitCorePunct(atoms[i - 1].core).trail
                    if prevTr.isEmpty && prevSurv != "like" && nextSurv != "like" {
                        let prevW = lows[i - 1]
                        let nextW = i + 1 < n ? lows[i + 1] : ""
                        let isProtectedBefore = likeBefore.contains(prevW)
                        let isProtectedDemoAfter = likeDemonstrativeAfter.contains(nextW) || likeDemonstrativeAfter.contains(nextSurv)
                        let isProtectedDesire = likeDesireBefore.contains(prevW)
                            && (likeDesireAfter.contains(nextW) || likeDesireAfter.contains(nextSurv))
                        if isProtectedBefore || isProtectedDemoAfter || isProtectedDesire {
                            keep[i] = true
                        }
                    }
                }
            }
        }

        // 2. Structural span-justification veto (never restore pure hesitations)
        var i = 0
        while i < n {
            if keep[i] { i += 1; continue }
            let a = i
            while i < n && !keep[i] { i += 1 }
            let b = i - 1
            if !spanHasJustification(lows: lows, a: a, b: b, keep: keep) {
                for k in a...b where !isHesitation(lows[k]) {
                    keep[k] = true
                }
            }
        }

        // 3. Isolated negation / protected-term veto
        for idx in 0..<n where !keep[idx] {
            let isIsolated = (idx == 0 || keep[idx - 1]) && (idx == n - 1 || keep[idx + 1])
            if isIsolated {
                let prevW = (0..<idx).reversed().first(where: { keep[$0] }).map { lows[$0] } ?? ""
                let nextW = ((idx + 1)..<n).first(where: { keep[$0] }).map { lows[$0] } ?? ""
                if lows[idx] != prevW && lows[idx] != nextW && (negationWords.contains(lows[idx]) || protected.contains(lows[idx])) {
                    keep[idx] = true
                }
            }
        }

        // 4. Never delete the entire utterance
        if !keep.contains(true) { return Array(repeating: true, count: n) }
        return keep
    }

    static func applyITNSafety(atoms: [Atom], keep: [Bool], spanIDs inputSpans: [Int]) -> [Int] {
        let n = atoms.count
        var spans = inputSpans
        let lows = atoms.map { splitCorePunct($0.core).bare.lowercased() }
        let bNum = spanNames.firstIndex(of: "B_NUM")!
        let iNum = spanNames.firstIndex(of: "I_NUM")!

        var idx = 0
        while idx < n {
            let sp = spans[idx]
            if !keep[idx] || sp == 0 || sp % 2 == 0 { idx += 1; continue }
            let kind = String(spanNames[sp].dropFirst(2))
            let iState = sp + 1
            var run = [idx]
            var j = idx + 1
            while j < n && keep[j] && spans[j] == iState {
                run.append(j)
                j += 1
            }

            let runLows = run.map { lows[$0] }
            let prevSurv = (0..<run[0]).reversed().first(where: { keep[$0] }).map { lows[$0] } ?? ""
            let nextSurv = ((run.last! + 1)..<n).first(where: { keep[$0] }).map { lows[$0] } ?? ""

            if kind == "TIME" {
                let hasMer = runLows.contains(where: { ["am", "pm", "a.m.", "p.m.", "o'clock", "o’clock"].contains($0) })
                    || (runLows.count >= 2 && (Array(runLows.suffix(2)) == ["a", "m"] || Array(runLows.suffix(2)) == ["p", "m"]))
                if !hasMer, let first = runLows.first, (first == "nineteen" || first == "twenty"), yearPreps.contains(prevSurv) {
                    spans[run[0]] = bNum
                    for k in run.dropFirst() { spans[k] = iNum }
                }
            }

            if kind == "NUM" && runLows.count == 1 && smallNumWords.contains(runLows[0]) {
                if !months.contains(nextSurv) && !labelWords.contains(prevSurv) && !nextSurv.hasPrefix("x") {
                    spans[run[0]] = 0
                }
            }
            idx = j
        }
        return spans
    }

    static func applyPunctCaseSafety(
        atoms: [Atom],
        keep: [Bool],
        survSpans: [(first: Int, last: Int)],
        punctLogitsList: [[Double]],
        caseLogits: [[Double]],
        protected: Set<String>,
        chunkSeamAtoms: Set<Int> = [],
        cleanNonseamPunctThresh: Double = 0.92,
        cleanCaseThresh: Double = 0.92
    ) -> (punctIDs: [Int], caseIDs: [Int]) {
        let n = atoms.count
        let isCleanSurface = isPunctuatedCleanLooking(atoms) && keep.allSatisfy({ $0 })

        var punctIDs: [Int] = []
        punctIDs.reserveCapacity(survSpans.count)
        for (si, span) in survSpans.enumerated() {
            let probs = softmax(punctLogitsList[si])
            var bestP = argmax(probs)
            let nextS = si + 1 < survSpans.count ? survSpans[si + 1] : nil
            let lo = span.last + 1
            let hi = nextS?.first ?? n
            let isSeam = lo < hi || chunkSeamAtoms.contains(span.last)
            if isCleanSurface && !isSeam && bestP != punctKeepRaw && probs[bestP] < cleanNonseamPunctThresh {
                bestP = punctKeepRaw
            }
            punctIDs.append(bestP)
        }

        var caseIDs = caseLogits.map { argmax($0) }
        if isCleanSurface {
            for i in 0..<n {
                if i > 0 && chunkSeamAtoms.contains(i - 1) { continue }
                let probs = softmax(caseLogits[i])
                let bestC = argmax(probs)
                if bestC != caseKeepRaw && probs[bestC] < cleanCaseThresh {
                    caseIDs[i] = caseKeepRaw
                }
            }
        }

        let termPunctIDs: Set<Int> = [
            punctPeriod, punctQuestion, punctExclamation,
            punctNewline, punctNewpara,
            punctCommaNewline, punctCommaNewpara, punctColonNewline,
            punctPeriodNewline, punctPeriodNewpara, punctQuestionNewpara,
        ]
        for (si, span) in survSpans.enumerated() {
            let bare = splitCorePunct(atoms[span.first].core).bare
            if protected.contains(bare.lowercased()) { continue }
            var isSentStart = (si == 0)
            if si > 0 {
                let prevP = punctIDs[si - 1]
                if termPunctIDs.contains(prevP) {
                    isSentStart = true
                } else if prevP == punctKeepRaw {
                    let prevLast = survSpans[si - 1].last
                    let ptr = splitCorePunct(atoms[prevLast].core).trail
                    if [".", "?", "!"].contains(ptr) || atoms[prevLast].sep.contains("\n") {
                        isSentStart = true
                    }
                }
            }
            if isSentStart && caseIDs[span.first] != caseAllCaps {
                if let ch = bare.first, ch.isLowercase {
                    caseIDs[span.first] = caseCapFirst
                } else if caseIDs[span.first] == caseLower {
                    caseIDs[span.first] = caseCapFirst
                }
            }
        }
        return (punctIDs, caseIDs)
    }

    // MARK: - Lossless Renderer

    static func render(
        atoms: [Atom],
        keep: [Bool],
        spanIDs: [Int],
        caseIDs: [Int],
        punctIDs: [Int],
        protected: Set<String>
    ) -> String {
        guard !atoms.isEmpty, keep.contains(true) else {
            return atoms.map { $0.core + $0.sep }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }

        struct Survivor {
            let text: String
            let firstIdx: Int
            let rawSep: String
            let isITN: Bool
        }

        var survivors: [Survivor] = []
        var i = 0
        let n = atoms.count
        while i < n {
            if !keep[i] { i += 1; continue }
            let sp = spanIDs[i]
            if sp > 0 && sp % 2 == 1 {
                let kind = String(spanNames[sp].dropFirst(2))
                let iState = sp + 1
                var run = [i]
                var j = i + 1
                while j < n && keep[j] && spanIDs[j] == iState {
                    run.append(j)
                    j += 1
                }
                let lead0 = splitCorePunct(atoms[run[0]].core).lead
                let trailLast = splitCorePunct(atoms[run.last!].core).trail
                let bareToks = run.map { splitCorePunct(atoms[$0].core).bare }
                if let formatted = TaggerITN.format(kind: kind, rawTokens: bareToks) {
                    survivors.append(Survivor(
                        text: lead0 + formatted + trailLast,
                        firstIdx: run[0],
                        rawSep: atoms[run.last!].sep,
                        isITN: true
                    ))
                    i = j
                    continue
                }
            }
            survivors.append(Survivor(
                text: atoms[i].core,
                firstIdx: i,
                rawSep: atoms[i].sep,
                isITN: false
            ))
            i += 1
        }

        var out = ""
        let m = survivors.count
        for (si, s) in survivors.enumerated() {
            let parts = splitCorePunct(s.text)
            var bare = parts.bare
            if !s.isITN && !protected.contains(bare.lowercased()) {
                bare = applyCase(bare, caseID: caseIDs[s.firstIdx])
            } else if s.isITN, let first = bare.first, first.isLetter, caseIDs[s.firstIdx] == caseCapFirst {
                bare = applyCase(bare, caseID: caseCapFirst)
            }
            let pid = si < punctIDs.count ? punctIDs[si] : punctKeepRaw
            let isLast = (si == m - 1)
            let trail: String
            let sep: String
            if pid == punctKeepRaw {
                trail = parts.trail
                sep = isLast ? "" : (s.rawSep.isEmpty ? " " : s.rawSep)
            } else {
                let rendered = punctRender(pid)
                trail = rendered.trail
                sep = isLast ? "" : rendered.sep
            }
            out += parts.lead + bare + trail + sep
        }
        return out
    }

    private static func softmax(_ logits: [Double]) -> [Double] {
        guard let m = logits.max() else { return [] }
        let ex = logits.map { exp($0 - m) }
        let sum = ex.reduce(0, +)
        return sum > 0 ? ex.map { $0 / sum } : ex
    }

    private static func argmax(_ values: [Double]) -> Int {
        var bestIdx = 0
        var bestVal = -Double.infinity
        for (i, v) in values.enumerated() where v > bestVal { bestVal = v; bestIdx = i }
        return bestIdx
    }
}
