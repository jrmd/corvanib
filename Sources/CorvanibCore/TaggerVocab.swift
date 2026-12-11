import Foundation

/// Deterministic vocabulary injector for Corvanib Tagger:
/// 1. Explicit `DictionaryReplacer` (`heard -> replacement`) rules,
/// 2. Canonical case/compound/spaced-acronym joins (`tail scale` -> `Tailscale`, `quill d b` -> `QuillDB`, `macos` -> `macOS`),
/// 3. Conservative phonetic / edit-distance-1 matching for rare/proper vocabulary terms,
/// preserving possessives (`'s` / `’s`) and returning the set of protected words so the tagger preserves casing.
enum TaggerVocab {
    private static let commonGuard: Set<String> = [
        "the", "and", "for", "that", "this", "with", "from", "have", "were", "been",
        "they", "them", "their", "there", "where", "when", "what", "which", "will",
        "would", "could", "should", "about", "after", "before", "other", "some",
        "more", "most", "very", "just", "also", "into", "over", "only", "then",
        "than", "well", "back", "good", "time", "work", "make", "take", "know",
        "think", "want", "need", "call", "send", "look", "find", "give", "tell",
        "crisp", "pickle", "laura", "eva", "list", "note", "notes", "week", "next",
    ]

    private static let leadPunct: Set<Character> = ["\"", "'", "(", "[", "{"]
    private static let trailPunct: Set<Character> = [",", ".", "!", "?", ";", ":", "\"", "'", ")", "]", "}"]

    static func apply(
        _ text: String,
        dictionary: [DictionaryEntry],
        applyExplicitReplacements: Bool = true,
        useFuzzy: Bool = true
    ) -> (text: String, protected: Set<String>) {
        let res = applyMappingOffsets(
            text,
            dictionary: dictionary,
            applyExplicitReplacements: applyExplicitReplacements,
            useFuzzy: useFuzzy,
            utf16Offsets: []
        )
        return (res.text, res.protected)
    }

    static func applyMappingOffsets(
        _ text: String,
        dictionary: [DictionaryEntry],
        applyExplicitReplacements: Bool = true,
        useFuzzy: Bool = true,
        utf16Offsets: [Int]
    ) -> (text: String, protected: Set<String>, utf16Offsets: [Int]) {
        let base: String
        let baseOffsets: [Int]
        if applyExplicitReplacements {
            let replaced = DictionaryReplacer.applyMappingOffsets(text, entries: dictionary, utf16Offsets: utf16Offsets)
            base = replaced.text
            baseOffsets = replaced.utf16Offsets
        } else {
            base = text
            baseOffsets = utf16Offsets
        }
        var seen = Set<String>()
        let terms = dictionary
            .filter { $0.enabled && !$0.isSnippet && !$0.replacement.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { $0.replacement.trimmingCharacters(in: .whitespacesAndNewlines) }
            .sorted { $0.count > $1.count }
            .filter { seen.insert($0.lowercased()).inserted }

        guard !terms.isEmpty else { return (base, [], baseOffsets) }

        var exactByNorm: [String: String] = [:]
        var phonByKey: [String: [(norm: String, canon: String)]] = [:]
        var termNorms: [(norm: String, canon: String)] = []
        var protected = Set<String>()

        for t in terms {
            protected.insert(t.lowercased())
            for w in t.split(whereSeparator: \.isWhitespace) {
                protected.insert(w.lowercased())
            }
            let nk = normKey(t)
            if nk.count >= 2 && exactByNorm[nk] == nil { exactByNorm[nk] = t }
            let pk = phoneticKey(t)
            if pk.count >= 4 { phonByKey[pk, default: []].append((nk, t)) }
            if nk.count >= 5 { termNorms.append((nk, t)) }
        }

        struct Token {
            let lead: String
            let core: String
            let trail: String
            let ws: String
            let utf16Start: Int
            let utf16End: Int
        }

        var toks: [Token] = []
        let chars = Array(base)
        let total = chars.count
        var idx = 0
        var utf16Cursor = 0
        var leadingWS = ""
        while idx < total && chars[idx].isWhitespace {
            let ch = chars[idx]
            leadingWS.append(ch)
            utf16Cursor += ch.utf16.count
            idx += 1
        }
        while idx < total {
            let tokUTF16Start = utf16Cursor
            let start = idx
            while idx < total && !chars[idx].isWhitespace {
                utf16Cursor += chars[idx].utf16.count
                idx += 1
            }
            let chunk = Array(chars[start..<idx])
            let wsStart = idx
            while idx < total && chars[idx].isWhitespace {
                utf16Cursor += chars[idx].utf16.count
                idx += 1
            }
            let ws = String(chars[wsStart..<idx])

            var li = 0
            while li < chunk.count && leadPunct.contains(chunk[li]) { li += 1 }
            var ti = chunk.count
            while ti > li && trailPunct.contains(chunk[ti - 1]) { ti -= 1 }
            toks.append(Token(
                lead: String(chunk[0..<li]),
                core: String(chunk[li..<ti]),
                trail: String(chunk[ti..<chunk.count]),
                ws: ws,
                utf16Start: tokUTF16Start,
                utf16End: utf16Cursor
            ))
        }

        guard !toks.isEmpty else { return (base, protected, baseOffsets) }

        var out = leadingWS
        var outUTF16Len = (leadingWS as NSString).length
        let sortedOffsets = baseOffsets.sorted()
        var nextOffsetIdx = 0
        var mappedOffsets: [Int] = []
        mappedOffsets.reserveCapacity(sortedOffsets.count)
        while nextOffsetIdx < sortedOffsets.count && sortedOffsets[nextOffsetIdx] <= outUTF16Len {
            mappedOffsets.append(sortedOffsets[nextOffsetIdx])
            nextOffsetIdx += 1
        }

        func appendEmitted(content: String, ws: String, spanEndUTF16: Int) {
            let contentLen = (content as NSString).length
            let wsLen = (ws as NSString).length
            let outContentEnd = outUTF16Len + contentLen
            while nextOffsetIdx < sortedOffsets.count && sortedOffsets[nextOffsetIdx] <= spanEndUTF16 {
                mappedOffsets.append(outContentEnd)
                nextOffsetIdx += 1
            }
            out += content + ws
            outUTF16Len = outContentEnd + wsLen
        }

        var i = 0
        let n = toks.count
        while i < n {
            var matched = false
            for spanLen in [3, 2, 1] {
                if i + spanLen > n { continue }
                if spanLen > 1 {
                    var blocked = false
                    for k in i..<(i + spanLen - 1) where !toks[k].trail.isEmpty || toks[k].ws.contains("\n") {
                        blocked = true; break
                    }
                    if !blocked {
                        for k in (i + 1)..<(i + spanLen) where !toks[k].lead.isEmpty {
                            blocked = true; break
                        }
                    }
                    if blocked { continue }
                }

                var cores = (i..<(i + spanLen)).map { toks[$0].core }
                var poss = ""
                if let last = cores.last {
                    let lowerLast = last.lowercased()
                    if lowerLast.hasSuffix("'s") || lowerLast.hasSuffix("\u{2019}s") {
                        poss = String(last.suffix(2))
                        cores[cores.count - 1] = String(last.dropLast(2))
                    }
                }
                let rawJoined = cores.joined(separator: " ")
                let nk = normKey(rawJoined)
                guard !nk.isEmpty else { continue }

                if let canon = exactByNorm[nk] {
                    if spanLen == 1 && commonGuard.contains(cores[0].lowercased()) && cores[0].lowercased() != canon.lowercased() {
                        continue
                    }
                    appendEmitted(
                        content: toks[i].lead + canon + poss + toks[i + spanLen - 1].trail,
                        ws: toks[i + spanLen - 1].ws,
                        spanEndUTF16: toks[i + spanLen - 1].utf16End
                    )
                    i += spanLen
                    matched = true
                    break
                }

                if useFuzzy {
                    if spanLen == 1 && commonGuard.contains(cores[0].lowercased()) { continue }
                    if spanLen > 1 && cores.allSatisfy({ commonGuard.contains($0.lowercased()) }) && nk.count < 6 { continue }
                    var candCanon: String?
                    let pk = phoneticKey(rawJoined)
                    if pk.count >= 4, let bucket = phonByKey[pk] {
                        for item in bucket {
                            if abs(item.norm.count - nk.count) <= 2 && editDistance(item.norm, nk) <= 3 {
                                candCanon = item.canon
                                break
                            }
                        }
                    }
                    if candCanon == nil && nk.count >= 5 {
                        for item in termNorms {
                            if editDistance(item.norm, nk) == 1 && (item.norm.first == nk.first || spanLen > 1) {
                                candCanon = item.canon
                                break
                            }
                        }
                    }
                    if let canon = candCanon {
                        appendEmitted(
                            content: toks[i].lead + canon + poss + toks[i + spanLen - 1].trail,
                            ws: toks[i + spanLen - 1].ws,
                            spanEndUTF16: toks[i + spanLen - 1].utf16End
                        )
                        i += spanLen
                        matched = true
                        break
                    }
                }
            }
            if !matched {
                appendEmitted(
                    content: toks[i].lead + toks[i].core + toks[i].trail,
                    ws: toks[i].ws,
                    spanEndUTF16: toks[i].utf16End
                )
                i += 1
            }
        }
        while nextOffsetIdx < sortedOffsets.count {
            mappedOffsets.append(outUTF16Len)
            nextOffsetIdx += 1
        }
        return (out, protected, mappedOffsets)
    }

    private static func normKey(_ s: String) -> String {
        var lowered = s.lowercased().replacingOccurrences(of: "&", with: " and ")
        lowered = lowered.replacingOccurrences(of: #"\bdr\.?\b"#, with: "doctor", options: .regularExpression)
        var out = ""
        out.reserveCapacity(lowered.count)
        for ch in lowered where ch.isASCII && (ch.isLetter || ch.isNumber) {
            out.append(ch)
        }
        return out
    }

    private static func phoneticKey(_ s: String) -> String {
        var k = normKey(s)
        guard !k.isEmpty else { return "" }
        let reps: [(String, String)] = [
            ("wr", "r"), ("kn", "n"), ("pt", "t"), ("ps", "s"), ("gh", ""),
            ("ph", "f"), ("ck", "k"), ("qu", "kw"), ("x", "ks"), ("c", "k"),
            ("z", "s"), ("v", "f"), ("y", "i"), ("ou", "o"), ("ea", "e"),
            ("ee", "e"), ("oo", "u"), ("ai", "e"), ("ay", "e"), ("ie", "e"),
        ]
        for (a, b) in reps { k = k.replacingOccurrences(of: a, with: b) }
        var collapsed = ""
        for ch in k where collapsed.last != ch { collapsed.append(ch) }
        if collapsed.count > 3 && collapsed.hasSuffix("h") { collapsed.removeLast() }
        return collapsed
    }

    private static func editDistance(_ a: String, _ b: String) -> Int {
        if a == b { return 0 }
        let ca = Array(a), cb = Array(b)
        if abs(ca.count - cb.count) > 3 { return 4 }
        var prev = Array(0...cb.count)
        for i in 1...ca.count {
            var cur = [Int](repeating: 0, count: cb.count + 1)
            cur[0] = i
            for j in 1...cb.count {
                let cost = ca[i - 1] == cb[j - 1] ? 0 : 1
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + cost)
            }
            prev = cur
        }
        return prev[cb.count]
    }
}
