import Foundation

/// Pure-Swift GPT-2 byte-level BPE tokenizer reading Hugging Face `tokenizer.json` directly (no Python or external crates).
final class TaggerTokenizer: @unchecked Sendable {
    let clsID: Int32
    let sepID: Int32
    let unkID: Int32

    private let vocab: [String: Int32]
    private let merges: [Pair: Int]
    private let byteToScalar: [Character]
    private let splitRegex: NSRegularExpression
    private let cacheLock = NSLock()
    private var pieceCache: [String: [Int32]] = [:]

    private struct Pair: Hashable {
        let a: String
        let b: String
    }

    init(tokenizerJSONURL: URL) throws {
        let data = try Data(contentsOf: tokenizerJSONURL)
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let model = root["model"] as? [String: Any],
              let rawVocab = model["vocab"] as? [String: Any],
              let rawMerges = model["merges"] as? [Any] else {
            throw CoreError.message("Could not parse tagger tokenizer at \(tokenizerJSONURL.lastPathComponent).")
        }

        var vocabMap: [String: Int32] = [:]
        vocabMap.reserveCapacity(rawVocab.count + 32)
        for (k, v) in rawVocab {
            if let num = v as? NSNumber { vocabMap[k] = num.int32Value }
        }

        var specialIDs: [String: Int32] = [:]
        if let added = root["added_tokens"] as? [[String: Any]] {
            for item in added {
                if let content = item["content"] as? String, let num = item["id"] as? NSNumber {
                    vocabMap[content] = num.int32Value
                    if (item["special"] as? Bool) == true {
                        specialIDs[content] = num.int32Value
                    }
                }
            }
        }

        guard let cls = specialIDs["[CLS]"] ?? vocabMap["[CLS]"],
              let sep = specialIDs["[SEP]"] ?? vocabMap["[SEP]"] else {
            throw CoreError.message("Tagger tokenizer is missing [CLS] or [SEP] token IDs.")
        }
        self.clsID = cls
        self.sepID = sep
        self.unkID = specialIDs["[UNK]"] ?? vocabMap["[UNK]"] ?? 0
        self.vocab = vocabMap

        var mergeMap: [Pair: Int] = [:]
        mergeMap.reserveCapacity(rawMerges.count)
        for (rank, entry) in rawMerges.enumerated() {
            if let arr = entry as? [String], arr.count == 2 {
                mergeMap[Pair(a: arr[0], b: arr[1])] = rank
            } else if let str = entry as? String {
                let parts = str.split(separator: " ", maxSplits: 1, omittingEmptySubsequences: false)
                if parts.count == 2 {
                    mergeMap[Pair(a: String(parts[0]), b: String(parts[1]))] = rank
                }
            }
        }
        self.merges = mergeMap
        self.byteToScalar = Self.buildByteToUnicodeTable()
        // Standard GPT-2 / ByteLevel pre-tokenizer regex
        self.splitRegex = try NSRegularExpression(
            pattern: "'s|'t|'re|'ve|'m|'ll|'d| ?\\p{L}+| ?\\p{N}+| ?[^\\s\\p{L}\\p{N}]+|\\s+(?!\\S)|\\s+",
            options: []
        )
    }

    /// Encodes a single atom string (already prefixed with leading space when appropriate) with NFC normalization.
    func encodeAtom(_ text: String) -> [Int32] {
        let nfc = text.precomposedStringWithCanonicalMapping
        guard !nfc.isEmpty else { return [unkID] }
        let ns = nfc as NSString
        let matches = splitRegex.matches(in: nfc, range: NSRange(location: 0, length: ns.length))
        var result: [Int32] = []
        result.reserveCapacity(matches.count * 2)
        for m in matches {
            let chunk = ns.substring(with: m.range)
            result.append(contentsOf: encodeChunk(chunk))
        }
        return result.isEmpty ? [unkID] : result
    }

    private func encodeChunk(_ chunk: String) -> [Int32] {
        cacheLock.lock()
        if let cached = pieceCache[chunk] {
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        var encodedBytes = String()
        encodedBytes.reserveCapacity(chunk.utf8.count)
        for b in chunk.utf8 {
            encodedBytes.append(byteToScalar[Int(b)])
        }

        let ids: [Int32]
        if let direct = vocab[encodedBytes] {
            ids = [direct]
        } else {
            let symbols = bpe(encodedBytes)
            ids = symbols.map { vocab[$0] ?? unkID }
        }

        cacheLock.lock()
        if pieceCache.count > 8192 { pieceCache.removeAll(keepingCapacity: true) }
        pieceCache[chunk] = ids
        cacheLock.unlock()
        return ids
    }

    private func bpe(_ token: String) -> [String] {
        var word = token.map { String($0) }
        if word.count <= 1 { return word }
        while word.count > 1 {
            var bestRank = Int.max
            var bestPair: Pair?
            for i in 0..<(word.count - 1) {
                let p = Pair(a: word[i], b: word[i + 1])
                if let rank = merges[p], rank < bestRank {
                    bestRank = rank
                    bestPair = p
                }
            }
            guard let pair = bestPair else { break }
            var next: [String] = []
            next.reserveCapacity(word.count)
            var i = 0
            while i < word.count {
                if i + 1 < word.count && word[i] == pair.a && word[i + 1] == pair.b {
                    next.append(pair.a + pair.b)
                    i += 2
                } else {
                    next.append(word[i])
                    i += 1
                }
            }
            word = next
        }
        return word
    }

    /// Standard GPT-2 `bytes_to_unicode()` bijection mapping every byte 0...255 to a printable Unicode scalar.
    private static func buildByteToUnicodeTable() -> [Character] {
        var bs: [Int] = []
        bs.append(contentsOf: 33...126)
        bs.append(contentsOf: 161...172)
        bs.append(contentsOf: 174...255)
        var cs = bs
        var n = 0
        for b in 0..<256 where !bs.contains(b) {
            bs.append(b)
            cs.append(256 + n)
            n += 1
        }
        var table = [Character](repeating: " ", count: 256)
        for (b, c) in zip(bs, cs) {
            if let scalar = UnicodeScalar(c) {
                table[b] = Character(scalar)
            }
        }
        return table
    }
}
