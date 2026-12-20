import Foundation

/// Closed-grammar British-English Inverse Text Normalization for Corvanib Tagger spans.
/// Cannot invent words: if a tagged span fails the closed grammar, it returns `nil` and raw words stay intact.
enum TaggerITN {
    private static let ones: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5,
        "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
        "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15,
        "sixteen": 16, "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    private static let tens: [String: Int] = [
        "twenty": 20, "thirty": 30, "forty": 40, "fifty": 50,
        "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90,
    ]
    private static let smallWords = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
    private static let ordOnes: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5,
        "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9, "tenth": 10,
        "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14,
        "fifteenth": 15, "sixteenth": 16, "seventeenth": 17, "eighteenth": 18, "nineteenth": 19,
    ]
    private static let ordTens: [String: Int] = [
        "twentieth": 20, "thirtieth": 30, "fortieth": 40, "fiftieth": 50,
        "sixtieth": 60, "seventieth": 70, "eightieth": 80, "ninetieth": 90,
    ]
    private static let stripPunct = CharacterSet(charactersIn: ",.!?;:")

    static func format(kind: String, rawTokens: [String]) -> String? {
        guard !rawTokens.isEmpty else { return nil }
        let toks = rawTokens.map { $0.trimmingCharacters(in: stripPunct) }
        let low = toks.map { $0.lowercased() }

        switch kind {
        case "SMALL":
            if low.count == 1, low[0].count == 1, let digit = Int(low[0]), (0...9).contains(digit) {
                return smallWords[digit]
            }
            return nil

        case "ORD":
            if let v = parseOrdinal(low) { return ordSuffix(v) }
            if let v = parseCardinal(low) { return ordSuffix(v) }
            return nil

        case "PCT":
            let numPart: [String]
            if low.count >= 2 && Array(low.suffix(2)) == ["per", "cent"] {
                numPart = Array(low.dropLast(2))
            } else if low.last == "percent" || low.last == "%" {
                numPart = Array(low.dropLast())
            } else if let last = low.last, last.hasSuffix("%") {
                return toks.last
            } else {
                numPart = low
            }
            guard !numPart.isEmpty else { return nil }
            if let pi = numPart.firstIndex(of: "point") {
                if let lhs = parseCardinal(Array(numPart[..<pi])) {
                    let rhsWords = flattenNumWords(Array(numPart[(pi + 1)...]))
                    let rhsDigits = rhsWords.compactMap { w -> String? in
                        guard let v = ones[w], v < 10 else { return nil }
                        return String(v)
                    }
                    if !rhsDigits.isEmpty && rhsDigits.count == rhsWords.count {
                        return "\(lhs).\(rhsDigits.joined())%"
                    }
                }
            }
            if let v = parseCardinal(numPart) { return "\(v)%" }
            if numPart.count == 1, isPlainDecimal(numPart[0]) { return "\(numPart[0])%" }
            return nil

        case "PRICE":
            let currencies: [(String, Set<String>)] = [
                ("£", ["pound", "pounds", "quid"]),
                ("$", ["dollar", "dollars"]),
                ("€", ["euro", "euros"]),
            ]
            for (sym, cwords) in currencies {
                for (idx, w) in low.enumerated() where cwords.contains(w) && idx > 0 {
                    guard let whole = parseCardinal(Array(low[..<idx])) else { continue }
                    let rest = Array(low[(idx + 1)...])
                    let wStr = whole >= 1000 ? formatWithCommas(whole) : String(whole)
                    if rest.isEmpty { return "\(sym)\(wStr)" }
                    if let cents = parseCardinal(rest), (0..<100).contains(cents) {
                        return String(format: "%@%@.%02d", sym, wStr, cents)
                    }
                }
            }
            if let first = toks.first?.first, "£$€".contains(first) {
                return toks.joined()
            }
            let flat = flattenNumWords(low)
            if flat.count >= 2 {
                for split in 1..<flat.count {
                    if let whole = parseCardinal(Array(flat[..<split])),
                       let cents = parseCardinal(Array(flat[split...])),
                       (1...999).contains(whole), (10...99).contains(cents) {
                        return String(format: "£%d.%02d", whole, cents)
                    }
                }
            }
            if low.count >= 2, let last = low.last, (last == "pence" || last == "p") {
                if let v = parseCardinal(Array(low.dropLast())) { return "\(v)p" }
            }
            return nil

        case "TIME":
            var mer = ""
            var body = low
            if body.count >= 2, (Array(body.suffix(2)) == ["a", "m"] || Array(body.suffix(2)) == ["p", "m"]) {
                mer = body[body.count - 2] + body[body.count - 1]
                body = Array(body.dropLast(2))
            } else if let last = body.last, ["am", "pm", "a.m.", "p.m."].contains(last) {
                mer = last.replacingOccurrences(of: ".", with: "")
                body = Array(body.dropLast())
            }
            guard !body.isEmpty else { return nil }
            if let last = body.last, ["o'clock", "o’clock", "oclock"].contains(last) {
                if let h = parseCardinal(Array(body.dropLast())), (0...23).contains(h) {
                    return mer.isEmpty ? "\(h):00" : "\(h)\(mer)"
                }
            }
            if !mer.isEmpty, let hOnly = parseCardinal(body), (1...12).contains(hOnly) {
                return "\(hOnly)\(mer)"
            }
            if body.count == 1, isClockToken(body[0]) {
                return "\(body[0])\(mer)"
            }
            let flat = flattenNumWords(body)
            if flat.count >= 2 {
                if let oi = flat.firstIndex(of: "oh") {
                    if let h = parseCardinal(Array(flat[..<oi])),
                       let m = parseCardinal(Array(flat[(oi + 1)...])),
                       (0...23).contains(h), (0...9).contains(m) {
                        return String(format: "%d:%02d%@", h, m, mer)
                    }
                }
                for split in [1, 2] where split < flat.count {
                    if let h = parseCardinal(Array(flat[..<split])),
                       let m = parseCardinal(Array(flat[split...])),
                       (0...23).contains(h), (0...59).contains(m) {
                        if m < 10 && !flat.contains("oh") { continue }
                        return String(format: "%d:%02d%@", h, m, mer)
                    }
                }
            }
            return nil

        case "NUM":
            if toks.count == 1 && toks[0].contains("-") {
                let parts = toks[0].split(separator: "-", omittingEmptySubsequences: false).map(String.init)
                if let last = parts.last, last.allSatisfy(\.isLetter) {
                    let ll = last.lowercased()
                    if ones[ll] == nil && tens[ll] == nil && ll != "hundred" && ll != "thousand" {
                        if let v = parseCardinal(Array(parts.dropLast())) {
                            return "\(v)-\(last)"
                        }
                    }
                }
            }
            if toks.count >= 2, let last = toks.last, let dashIdx = last.lastIndex(of: "-") {
                let lhsP = String(last[..<dashIdx])
                let rhsP = String(last[last.index(after: dashIdx)...])
                let rl = rhsP.lowercased()
                if !rhsP.isEmpty && rhsP.allSatisfy(\.isLetter) && ones[rl] == nil && tens[rl] == nil {
                    if let v = parseCardinal(Array(low.dropLast()) + [lhsP.lowercased()]) {
                        return "\(v)-\(rhsP)"
                    }
                }
            }
            if let pi = low.firstIndex(of: "point") {
                if let lhs = parseCardinal(Array(low[..<pi])) {
                    let rhsWords = flattenNumWords(Array(low[(pi + 1)...]))
                    let rhsDigits = rhsWords.compactMap { w -> String? in
                        guard let v = ones[w], v < 10 else { return nil }
                        return String(v)
                    }
                    if !rhsDigits.isEmpty && rhsDigits.count == rhsWords.count {
                        return "\(lhs).\(rhsDigits.joined())"
                    }
                }
            }
            if let ov = parseOrdinal(low), (1...31).contains(ov) {
                return String(ov)
            }
            let flat = flattenNumWords(low)
            if flat.count >= 4 && flat.allSatisfy({ w in if let v = ones[w] { return v < 10 }; return false }) {
                return flat.compactMap { ones[$0].map(String.init) }.joined()
            }
            if let v = parseCardinal(low) {
                let isYearSpoken = flat.count >= 2 && (flat[0] == "nineteen" || flat[0] == "twenty")
                    && !flat.contains("thousand") && (1900...2099).contains(v)
                let is200x = flat.count >= 3 && flat[0] == "two" && flat[1] == "thousand" && (2000...2009).contains(v)
                if isYearSpoken || is200x { return String(v) }
                if v >= 1000 && (flat.contains("thousand") || flat.contains("hundred") || v >= 10000) {
                    return formatWithCommas(v)
                }
                return String(v)
            }
            return nil

        case "EMAIL":
            var out: [String] = []
            for w in low {
                switch w {
                case "at": out.append("@")
                case "dot": out.append(".")
                case "dash", "hyphen": out.append("-")
                case "underscore": out.append("_")
                case "slash": out.append("/")
                default: out.append(w)
                }
            }
            let res = out.joined()
            return (res.contains("@") || res.contains(".")) ? res : nil

        default:
            return nil
        }
    }

    private static func flattenNumWords(_ tokens: [String]) -> [String] {
        var out: [String] = []
        for t in tokens {
            let cleaned = t.lowercased().trimmingCharacters(in: stripPunct).replacingOccurrences(of: "-", with: " ")
            for part in cleaned.split(whereSeparator: \.isWhitespace) {
                out.append(String(part))
            }
        }
        return out
    }

    private static func parseCardinal(_ tokens: [String]) -> Int? {
        let words = flattenNumWords(tokens)
        guard !words.isEmpty else { return nil }
        if words.count == 1 {
            let raw = words[0].replacingOccurrences(of: ",", with: "")
            if !raw.isEmpty && raw.allSatisfy(\.isNumber), let v = Int(raw) { return v }
        }
        if words.count >= 2 && words.last == "hundred" {
            if let prefix = parseCardinal(Array(words.dropLast())), (1...99).contains(prefix) {
                return prefix * 100
            }
        }
        if (2...4).contains(words.count) && (words[0] == "nineteen" || words[0] == "twenty") {
            if words[0] == "nineteen" && words[1] != "hundred" && !words.contains("thousand") {
                if words[1] == "oh" && words.count == 3, let d = ones[words[2]], d < 10 { return 1900 + d }
                if let lo = parseCardinal(Array(words.dropFirst())), (10...99).contains(lo) { return 1900 + lo }
            }
            if words[0] == "twenty" && words[1] != "hundred" && words[1] != "thousand" && !words.contains("thousand") {
                if words[1] == "oh" && words.count == 3, let d = ones[words[2]], d < 10 { return 2000 + d }
                if (ones[words[1]] ?? 0) >= 10 || tens[words[1]] != nil, let lo = parseCardinal(Array(words.dropFirst())), (10...99).contains(lo) { return 2000 + lo }
            }
        }
        if words.count >= 4 && words.allSatisfy({ w in if let v = ones[w] { return v < 10 }; return false }) {
            return Int(words.compactMap { ones[$0].map(String.init) }.joined())
        }

        var total = 0
        var cur = 0
        var used = false
        var prevKind = ""
        for w in words {
            if w == "and" { prevKind = "and"; continue }
            if let val = ones[w] {
                if prevKind == "ones" || (prevKind == "tens" && (val == 0 || val >= 10)) { return nil }
                cur += val
                used = true
                prevKind = "ones"
            } else if let val = tens[w] {
                if prevKind == "ones" || prevKind == "tens" { return nil }
                cur += val
                used = true
                prevKind = "tens"
            } else if w == "hundred" {
                if prevKind == "hundred" { return nil }
                cur = (cur == 0 ? 1 : cur) * 100
                used = true
                prevKind = "hundred"
            } else if w == "thousand" {
                total += (cur == 0 ? 1 : cur) * 1000
                cur = 0
                used = true
                prevKind = "scale"
            } else if w == "million" {
                total += (cur == 0 ? 1 : cur) * 1_000_000
                cur = 0
                used = true
                prevKind = "scale"
            } else if w == "billion" {
                total += (cur == 0 ? 1 : cur) * 1_000_000_000
                cur = 0
                used = true
                prevKind = "scale"
            } else {
                return nil
            }
        }
        return used ? total + cur : nil
    }

    private static func parseOrdinal(_ tokens: [String]) -> Int? {
        let words = flattenNumWords(tokens)
        guard let last = words.last else { return nil }
        if words.count == 1 {
            for suf in ["st", "nd", "rd", "th"] where last.hasSuffix(suf) {
                let stem = String(last.dropLast(2))
                if !stem.isEmpty && stem.allSatisfy(\.isNumber), let v = Int(stem) { return v }
            }
        }
        if let base = ordOnes[last] {
            if words.count == 1 { return base }
            if let prefix = parseCardinal(Array(words.dropLast())) { return prefix + base }
        }
        if let base = ordTens[last] {
            if words.count == 1 { return base }
            if let prefix = parseCardinal(Array(words.dropLast())) { return prefix + base }
        }
        if last == "hundredth" {
            let prefix = words.count > 1 ? parseCardinal(Array(words.dropLast())) : 1
            if let p = prefix { return p * 100 }
        }
        if last == "thousandth" {
            let prefix = words.count > 1 ? parseCardinal(Array(words.dropLast())) : 1
            if let p = prefix { return p * 1000 }
        }
        return nil
    }

    private static func ordSuffix(_ n: Int) -> String {
        let mod100 = n % 100
        if (11...13).contains(mod100) { return "\(n)th" }
        switch n % 10 {
        case 1: return "\(n)st"
        case 2: return "\(n)nd"
        case 3: return "\(n)rd"
        default: return "\(n)th"
        }
    }

    private static func formatWithCommas(_ n: Int) -> String {
        let digits = String(n)
        var out = ""
        for (i, ch) in digits.enumerated() {
            let rem = digits.count - i
            if i > 0 && rem % 3 == 0 { out.append(",") }
            out.append(ch)
        }
        return out
    }

    private static func isPlainDecimal(_ s: String) -> Bool {
        guard !s.isEmpty else { return false }
        let parts = s.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return false }
        return parts.allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    private static func isClockToken(_ s: String) -> Bool {
        let parts = s.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, (1...2).contains(parts[0].count), parts[1].count == 2 else { return false }
        return parts[0].allSatisfy(\.isNumber) && parts[1].allSatisfy(\.isNumber)
    }
}
