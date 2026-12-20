import Foundation
#if canImport(llama)
import llama
#endif

public protocol TextTidying: Sendable {
    func prepare() async throws
    /// The same as `prepare()`, reporting download progress as a fraction from 0 to 1.
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    /// Downloads and verifies the model file on disk without loading it into memory.
    func download(progress: @escaping @Sendable (Double) -> Void) async throws
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String
    /// Cleans up `text` with optional UTF-16 offsets marking softened streaming chunk boundaries.
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, chunkSeamUTF16Offsets: [Int]) async throws -> String
    /// Cleans up `text` with optional streaming chunk seams and explicit fuzzy dictionary matching control.
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, chunkSeamUTF16Offsets: [Int], fuzzyDictionaryMatching: Bool) async throws -> String
    /// Frees the model's memory (used before its file is removed).
    func unload() async
}

public extension TextTidying {
    /// A tidier only has to implement one of the two `prepare` methods; the other forwards to it.
    func prepare() async throws { try await prepare(progress: { _ in }) }
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws { try await prepare() }
    func download(progress: @escaping @Sendable (Double) -> Void) async throws { try await prepare(progress: progress) }
    func tidy(_ text: String, dictionary: [DictionaryEntry]) async throws -> String { try await tidy(text, dictionary: dictionary, level: .balanced) }
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, chunkSeamUTF16Offsets: [Int]) async throws -> String {
        try await tidy(text, dictionary: dictionary, level: level)
    }
    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, chunkSeamUTF16Offsets: [Int], fuzzyDictionaryMatching: Bool) async throws -> String {
        try await tidy(text, dictionary: dictionary, level: level, chunkSeamUTF16Offsets: chunkSeamUTF16Offsets)
    }
    func unload() async {}
}

public enum TidyPrompt {
    /// A slice of the prompt and whether llama.cpp may read control tokens inside it. Only the template scaffolding is
    /// parsed as special tokens, so a dictated `<|im_end|>` stays text instead of ending the turn.
    struct Segment: Equatable {
        let text: String
        let parseSpecial: Bool
    }

    /// One piece of a long dictation, split so it fits the model's context on its own.
    struct Chunk: Equatable {
        let text: String
        /// The split fell on a paragraph break, so the cleaned pieces should be joined with one.
        var endsParagraph: Bool
    }

    /// The context a clean-up runs in and the budgets derived from it, kept in one place so the prompt limit, the chunk
    /// size and the generation budget can never disagree.
    enum Limits {
        /// Context window for every clean-up run.
        static let nContext: Int32 = 4096
        /// Prompt tokens one chunk may use, including the system prompt and chat scaffolding.
        static let maxPromptTokens = 1200
        /// Most tokens one clean-up may generate; a rewrite is never much longer than its input.
        static let outputReserve = 1536
        /// Prompt decoding is chunked to respect n_batch.
        static let batchSize = 512
        /// Conservative characters per token, so a chunk sized in characters stays inside its token budget.
        static let charactersPerToken = 3
        /// Smallest prompt budget worth running; below this the model has no room to work.
        static let minPromptTokens = 256
        /// Maximum characters of dictionary terms injected into a system prompt, leaving healthy room for dictated text.
        static let maxVocabularyCharacters = 1200

        /// Tokens one clean-up may generate: enough to rewrite its chunk, never more than the context allows.
        static func outputBudget(promptTokens: Int) -> Int {
            max(1, min(outputReserve, promptTokens + 256, Int(nContext) - promptTokens - 8))
        }
    }

    /// Enabled, non-empty, deduplicated replacements capped to `maxCharacters` so a large dictionary cannot crowd out
    /// the dictated text.
    static func vocabularyTerms(from dictionary: [DictionaryEntry], maxCharacters: Int = Limits.maxVocabularyCharacters) -> [String] {
        var seen = Set<String>()
        var terms: [String] = []
        var used = 0
        for entry in dictionary where entry.enabled && !entry.isSnippet && !entry.replacement.isEmpty {
            let term = entry.replacement
            guard seen.insert(term).inserted else { continue }
            let added = term.count + (terms.isEmpty ? 0 : 2)
            if used + added > maxCharacters { break }
            terms.append(term)
            used += added
        }
        return terms
    }

    /// Keeps the longest prefix of enabled entries whose empty-input prompt stays within `maxOverhead` tokens,
    /// ensuring the prompt always leaves at least `Limits.minPromptTokens` for dictated text.
    static func fittingDictionary(
        _ dictionary: [DictionaryEntry],
        maxOverhead: Int = Limits.maxPromptTokens - Limits.minPromptTokens,
        overhead: ([DictionaryEntry]) -> Int
    ) -> [DictionaryEntry] {
        let enabled = dictionary.filter { $0.enabled && !$0.isSnippet && !$0.replacement.isEmpty }
        guard !enabled.isEmpty else { return [] }
        if overhead(enabled) <= maxOverhead { return enabled }
        guard overhead([]) <= maxOverhead else { return [] }
        var low = 0, high = enabled.count
        while low < high {
            let mid = (low + high + 1) / 2
            if overhead(Array(enabled.prefix(mid))) <= maxOverhead { low = mid } else { high = mid - 1 }
        }
        return Array(enabled.prefix(low))
    }

    /// Shrinks a chunk's character limit proportionally to how far its content tokens exceeded the remaining prompt budget.
    static func resplitLimit(characterCount: Int, totalTokens: Int, overhead: Int, maxPromptTokens: Int = Limits.maxPromptTokens) -> Int {
        let available = max(1, maxPromptTokens - overhead)
        let contentTokens = max(1, totalTokens - overhead)
        let scaled = characterCount * available / contentTokens
        return max(1, min(max(1, characterCount - 1), scaled))
    }

    /// Instructions live in the system turn so the dictation itself is just the user turn;
    /// putting both in one message made LFM3 start reasoning about the "request" instead of cleaning the text.
    public static func system(dictionary: [DictionaryEntry], level: CleanupLevel = .balanced) -> String {
        let terms = vocabularyTerms(from: dictionary)
        let encodedTerms = (try? String(data: JSONEncoder().encode(terms), encoding: .utf8)) ?? "[]"
        let task: String
        switch level {
        case .light:
            task = "Rewrite the user's dictated text as written text, changing as little as possible. Fix punctuation and capitalization only. Keep every word the speaker said, including fillers."
        case .balanced:
            task = "Rewrite the user's dictated text as clean written text. Remove filler words (um, uh, like, you know), stutters and false starts. If the speaker corrects themselves, keep only the corrected version. Fix punctuation and capitalization."
        case .strict:
            task = "Rewrite the user's dictated text as clean, tight written text. Remove filler words (um, uh, like, you know), stutters, false starts and repeated words or phrases. If the speaker corrects themselves, keep only the corrected version. Fix punctuation and capitalization, and split run-on sentences."
        }
        return """
        You are a dictation editor. \(task) \
        Keep the speaker's meaning, tone and every question or request; do not summarise or answer anything. \
        Reply with the cleaned text only. Spelling hints for names and terms: \(encodedTerms)
        """
    }

    public static func make(text: String, dictionary: [DictionaryEntry], level: CleanupLevel = .balanced) -> String {
        system(dictionary: dictionary, level: level) + "\n\n" + text
    }

    /// The exact prompt Corvanib Clean v1 was fine-tuned on, with `{{VOCAB}}` filled from the dictionary.
    /// The model learned this wording, so edit it only together with retraining.
    static let corvanibCleanTemplate = """
    You clean up raw speech-to-text dictation. Return the same words the speaker meant, tidied up:
    - Fix punctuation, capitalisation and spacing.
    - Remove filler words (um, uh, er, like, you know, sort of, I mean) when they are just filler, and remove stutters and accidentally repeated words.
    - When the speaker corrects themselves, keep only the corrected version. Keep every other word they meant, including short phrases like "sorry" or "talk later".
    - Turn spoken formatting into symbols: "comma", "full stop", "question mark", "new line", "new paragraph".
    - Write numbers one to nine as words and 10 upwards as digits. Always write times, dates, prices and percentages as digits.
    - Spell these terms exactly as written: {{VOCAB}}
    Never rephrase, summarise, translate, answer, or add words. If the text is already clean, return it unchanged. Output only the cleaned text.
    """

    /// The exact prompt Corvanib Clean v2 was fine-tuned on, with `{{VOCAB}}` filled from the dictionary.
    /// The model learned this wording, so edit it only together with retraining.
    static let corvanibCleanV2Template = """
    You clean up raw speech-to-text dictation. Return the same words the speaker meant, tidied up:
    - Fix punctuation, capitalisation and spacing.
    - Remove filler words (um, uh, ah, er, erm, hmm, like, you know, sort of, I mean) when they are just filler, and remove stutters and accidentally repeated words.
    - When the speaker backtracks, restarts, or corrects themselves (using cues like "actually", "sorry", "no wait", "I mean", "scratch that", "make that", "let me start again"), discard the abandoned attempt and keep only the corrected version. Keep every other word they meant, including short phrases like "sorry" or "talk later".
    - Turn spoken formatting into symbols: "comma", "full stop", "question mark", "new line", "new paragraph".
    - Write numbers one to nine as words and 10 upwards as digits. Always write times, dates, prices and percentages as digits.
    - Spell these terms exactly as written: {{VOCAB}}
    Never rephrase, summarise, translate, answer, or add words. If the text is already clean, return it unchanged. Output only the cleaned text.
    """

    static func corvanibCleanSystem(dictionary: [DictionaryEntry]) -> String {
        substitutingVocabulary(in: corvanibCleanTemplate, dictionary: dictionary)
    }

    static func corvanibCleanV2System(dictionary: [DictionaryEntry]) -> String {
        substitutingVocabulary(in: corvanibCleanV2Template, dictionary: dictionary)
    }

    /// Fills `{{VOCAB}}` from the enabled dictionary entries. With no vocabulary the line is dropped
    /// rather than left as a dangling instruction.
    static func substitutingVocabulary(in template: String, dictionary: [DictionaryEntry]) -> String {
        let placeholder = CustomCleanupModel.vocabularyPlaceholder
        let terms = vocabularyTerms(from: dictionary)
        guard !terms.isEmpty else {
            return template.split(separator: "\n", omittingEmptySubsequences: false).filter { !$0.contains(placeholder) }.joined(separator: "\n")
        }
        return template.replacingOccurrences(of: placeholder, with: terms.joined(separator: ", "))
    }

    /// Plain ChatML with no thinking block and no worked example, matching how Corvanib Clean was trained.
    static func corvanibCleanSegments(text: String, dictionary: [DictionaryEntry], template: String = corvanibCleanTemplate) -> [Segment] {
        [
            Segment(text: "<|im_start|>system\n", parseSpecial: true),
            Segment(text: substitutingVocabulary(in: template, dictionary: dictionary), parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>user\n", parseSpecial: true),
            Segment(text: text, parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>assistant\n", parseSpecial: true),
        ]
    }

    static func corvanibCleanV2Segments(text: String, dictionary: [DictionaryEntry]) -> [Segment] {
        corvanibCleanSegments(text: text, dictionary: dictionary, template: corvanibCleanV2Template)
    }

    /// Plain ChatML with explicit `<|startoftext|>` BOS token for Corvanib Clean 1.7B, whose LFM3-based GGUF sets
    /// `add_bos_token = false` and relies on the prompt template to supply it. Uses the exact same system prompt as v2.
    static func corvanibClean1_7BSegments(text: String, dictionary: [DictionaryEntry]) -> [Segment] {
        [
            Segment(text: "<|startoftext|><|im_start|>system\n", parseSpecial: true),
            Segment(text: substitutingVocabulary(in: corvanibCleanV2Template, dictionary: dictionary), parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>user\n", parseSpecial: true),
            Segment(text: text, parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>assistant\n", parseSpecial: true),
        ]
    }

    static func corvanibCleanFormatted(text: String, dictionary: [DictionaryEntry]) -> String {
        joined(corvanibCleanSegments(text: text, dictionary: dictionary))
    }

    static func corvanibCleanV2Formatted(text: String, dictionary: [DictionaryEntry]) -> String {
        joined(corvanibCleanV2Segments(text: text, dictionary: dictionary))
    }

    static func corvanibClean1_7BFormatted(text: String, dictionary: [DictionaryEntry]) -> String {
        joined(corvanibClean1_7BSegments(text: text, dictionary: dictionary))
    }

    static func segments(model: CleanupModel, text: String, dictionary: [DictionaryEntry], level: CleanupLevel) -> [Segment] {
        switch model {
        case .corvanibClean1_7B, .corvanibClean1_7BQ4: corvanibClean1_7BSegments(text: text, dictionary: dictionary)
        case .corvanibCleanV2, .corvanibTagger68M, .corvanibTagger32M: corvanibCleanV2Segments(text: text, dictionary: dictionary)
        case .corvanibClean: corvanibCleanSegments(text: text, dictionary: dictionary)
        case .custom: customSegments(text: text, dictionary: dictionary, template: nil)
        }
    }

    static func formatted(model: CleanupModel, text: String, dictionary: [DictionaryEntry], level: CleanupLevel) -> String {
        joined(segments(model: model, text: text, dictionary: dictionary, level: level))
    }

    static func joined(_ segments: [Segment]) -> String { segments.map(\.text).joined() }

    /// Splits a prompt's segments into the invariant prefix before the dictated text (system prompt + chat scaffolding)
    /// and the varying suffix starting at the user's dictation, so the KV cache for the prefix can be reused across runs.
    static func splitPrefix(_ segments: [Segment]) -> (prefix: [Segment], suffix: [Segment]) {
        guard let userIndex = segments.lastIndex(where: { !$0.parseSpecial }) else { return ([], segments) }
        return (Array(segments[..<userIndex]), Array(segments[userIndex...]))
    }

    static func chatMLSegments(system: String, user: String, suffix: String = "") -> [Segment] {
        [
            Segment(text: "<|im_start|>system\n", parseSpecial: true),
            Segment(text: system, parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>user\n", parseSpecial: true),
            Segment(text: user, parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>assistant\n" + suffix, parseSpecial: true),
        ]
    }

    static func chatML(system: String, user: String) -> String { joined(chatMLSegments(system: system, user: user)) }

    /// Renders system + user through a model's own chat template. nil when llama.cpp does not recognise the template
    /// (it supports a fixed list of formats, not arbitrary Jinja), so callers can fall back to ChatML.
    static func applyChatTemplate(_ template: String, system: String, user: String) -> String? {
        #if canImport(llama)
        system.withCString { systemContent in
            user.withCString { userContent in
                "system".withCString { systemRole in
                    "user".withCString { userRole in
                        let messages = [llama_chat_message(role: systemRole, content: systemContent), llama_chat_message(role: userRole, content: userContent)]
                        var capacity = 2 * (system.utf8.count + user.utf8.count) + 512
                        for _ in 0..<2 {
                            var buffer = [CChar](repeating: 0, count: capacity)
                            let needed = llama_chat_apply_template(template, messages, messages.count, true, &buffer, Int32(capacity))
                            if needed < 0 { return nil }
                            if Int(needed) > capacity { capacity = Int(needed) + 1; continue }
                            return String(decoding: buffer.prefix(Int(needed)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
                        }
                        return nil
                    }
                }
            }
        }
        #else
        return nil
        #endif
    }

    /// The user's prompt in the model's own chat format. Thinking-capable templates get an empty think block, as with
    /// Qwen3's non-thinking mode, so the model answers straight away.
    static func customSegments(text: String, dictionary: [DictionaryEntry], template: String?) -> [Segment] {
        let configured = CustomCleanupModel.stored?.systemPrompt.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let prompt = configured.isEmpty ? CustomCleanupModel.defaultPrompt : configured
        let system = substitutingVocabulary(in: prompt, dictionary: dictionary)
        let suffix = template?.contains("<think>") == true ? "<think>\n\n</think>\n\n" : ""
        // Render the template around a marker so the dictated text can be cut back out as its own segment.
        let marker = "\u{E000}user\u{E000}"
        let rendered = template.flatMap { applyChatTemplate($0, system: system, user: marker) } ?? chatML(system: system, user: marker)
        guard let range = rendered.range(of: marker) else { return chatMLSegments(system: system, user: text, suffix: suffix) }
        return [
            Segment(text: String(rendered[..<range.lowerBound]), parseSpecial: true),
            Segment(text: text, parseSpecial: false),
            Segment(text: String(rendered[range.upperBound...]) + suffix, parseSpecial: true),
        ]
    }

    static func customFormatted(text: String, dictionary: [DictionaryEntry], template: String?) -> String {
        joined(customSegments(text: text, dictionary: dictionary, template: template))
    }

    /// Drops a leading `<think>…</think>` block that a reasoning model emitted before its answer.
    static func strippingThinking(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("<think>"), let end = trimmed.range(of: "</think>") else { return trimmed }
        return String(trimmed[end.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// LFM3 sometimes answers and then keeps talking: a fresh paragraph of reasoning, or a parenthetical aside about
    /// its own edit. A cleanup is one block of prose, so the answer ends where that aside begins.
    static func trimmingCommentary(_ text: String) -> String {
        var end = text.range(of: "\n\n")?.lowerBound ?? text.endIndex
        var search = text.startIndex
        while let aside = text.range(of: " (", range: search..<end) {
            if commentaryOpeners.contains(where: { text[aside.upperBound...].lowercased().hasPrefix($0) }) { end = aside.lowerBound; break }
            search = aside.upperBound
        }
        return String(text[..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The words LFM3 opens a parenthetical aside with when it starts commenting on its own answer.
    private static let commentaryOpeners = ["wait", "or:", "note", "actually", "hmm", "let me", "i mean", "the user"]

    /// True when the text ends in `repeats` consecutive copies of the same phrase (at least `window` units long):
    /// how a small model loops instead of stopping, without false-positiving on separated list intros.
    static func isRepeating(_ text: String, window: Int = 24, repeats: Int = 3) -> Bool {
        isRepeating(Array(text), window: window, repeats: repeats)
    }

    /// The same consecutive-tail scan over any equatable units. The generation loop calls this on raw UTF-8 bytes,
    /// so it never has to decode and re-slice the whole buffer per token; for ASCII output bytes and characters agree.
    static func isRepeating<C: Collection>(_ units: C, window: Int = 24, repeats: Int = 3) -> Bool where C.Element: Equatable, C.Index == Int {
        let count = units.count
        guard window > 0, repeats >= 2, count >= window * repeats else { return false }
        let maxPeriod = min(count / repeats, max(window, 128))
        for period in window...maxPeriod {
            let tailStart = count - period
            let tail = units[tailStart..<count]
            var matched = true
            for copy in 1..<repeats {
                let start = count - (copy + 1) * period
                if !units[start..<(start + period)].elementsEqual(tail) {
                    matched = false
                    break
                }
            }
            if matched { return true }
        }
        return false
    }

    /// Whether a run that hit the token limit still produced a finished cleanup rather than a half-written thought.
    static func isCompleteCleanup(_ text: String) -> Bool {
        guard let last = text.last else { return false }
        return ".!?".contains(last)
    }

    /// LFM3 chat template with thinking disabled. The worked example sits in the system turn: as a fake
    /// user/assistant exchange the model read it as conversation history and kept talking after its answer.
    static func segments(text: String, dictionary: [DictionaryEntry], level: CleanupLevel = .balanced) -> [Segment] {
        // One worked example anchors the "edit, don't rewrite" behaviour for a small model.
        let example = "\n\nExample dictation: uh so we need to send the invoice to acme by friday actually no make that thursday and could you copy finance\nExample cleaned text: So we need to send the invoice to Acme by Thursday, and could you copy Finance?"
        return [
            Segment(text: "<|im_start|>system\n", parseSpecial: true),
            Segment(text: system(dictionary: dictionary, level: level) + example, parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>user\n", parseSpecial: true),
            Segment(text: text, parseSpecial: false),
            Segment(text: "<|im_end|>\n<|im_start|>assistant\n<think></think>", parseSpecial: true),
        ]
    }

    static func formatted(text: String, dictionary: [DictionaryEntry], level: CleanupLevel = .balanced) -> String {
        joined(segments(text: text, dictionary: dictionary, level: level))
    }

    /// Splits a dictation into pieces that each fit the model's context, preferring paragraph breaks, then sentence
    /// ends, then clause marks, then word breaks, and only cutting mid-word when a single word is longer than the limit.
    static func chunks(of text: String, maxCharacters: Int) -> [Chunk] {
        let limit = max(maxCharacters, 1)
        let characters = Array(text)
        guard characters.count > limit else { return text.isEmpty ? [] : [Chunk(text: text, endsParagraph: false)] }
        var chunks: [Chunk] = []
        var start = 0
        while start < characters.count {
            var end = min(start + limit, characters.count)
            if end < characters.count { end = splitPoint(in: characters, from: start, to: end) }
            let piece = String(characters[start..<end]).trimmingCharacters(in: .whitespacesAndNewlines)
            var scan = end, paragraph = false
            while scan < characters.count, characters[scan].isWhitespace {
                if characters[scan] == "\n" { paragraph = true }
                scan += 1
            }
            if !piece.isEmpty { chunks.append(Chunk(text: piece, endsParagraph: paragraph)) }
            start = scan
        }
        return chunks
    }

    /// The best place to cut at or before `end`: a paragraph break, else a sentence end, else a clause mark, else a space.
    /// Nothing before the halfway point counts, so a stray early break cannot leave a chunk almost empty.
    private static func splitPoint(in characters: [Character], from start: Int, to end: Int) -> Int {
        let floor = max(start + 1, start + (end - start) / 2)
        for index in stride(from: end, through: floor, by: -1) where characters[index] == "\n" { return index }
        for marks in [".!?…", ",;:—–"] {
            for index in stride(from: end, through: floor, by: -1) where marks.contains(characters[index - 1]) && characters[index].isWhitespace { return index }
        }
        for index in stride(from: end, through: floor, by: -1) where characters[index].isWhitespace { return index }
        return end
    }

    /// Joins cleaned chunks with a single space, or a paragraph break where the split fell on one.
    static func joining(_ cleaned: [String], chunks: [Chunk]) -> String {
        var output = ""
        for (index, part) in cleaned.enumerated() {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            if !output.isEmpty {
                let paragraph = index > 0 && chunks.indices.contains(index - 1) && chunks[index - 1].endsParagraph
                output += paragraph ? "\n\n" : " "
            }
            output += trimmed
        }
        return output
    }
}

enum CoreError: LocalizedError {
    case message(String)
    var errorDescription: String? { if case .message(let value) = self { return value }; return nil }
}

/// Bridges Swift task cancellation into blocking C inference loops running on a dedicated queue.
final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    func cancel() { lock.withLock { cancelled = true } }
    var isCancelled: Bool { lock.withLock { cancelled } }
}

#if canImport(llama)
/// Exclusive owner of llama.cpp's C handles (`model`, `context`, and `cachedPrefixTokens`).
/// Every method runs on `LlamaTidier.worker`, so `unload()` can never free handles while `generate` is suspended on the actor.
/// `deinit` runs only after the last `worker` closure referencing `self` exits.
final class LlamaRuntime: @unchecked Sendable {
    let cleanupModel: CleanupModel
    private let modelURL: URL
    private(set) var model: OpaquePointer?
    private var context: OpaquePointer?
    private var cachedPrefixTokens: [llama_token] = []

    init(model: CleanupModel, modelURL: URL) {
        self.cleanupModel = model
        self.modelURL = modelURL
    }

    /// `llama_backend_init()` is idempotent and runs on load; `llama_backend_free()` is process-wide (MPI only),
    /// so it is deliberately not called here.
    deinit {
        if let context { llama_free(context) }
        if let model { llama_model_free(model) }
    }

    var isLoaded: Bool { model != nil }

    func load(cancelFlag: CancelFlag) throws {
        if model != nil { return }
        if cancelFlag.isCancelled { throw CancellationError() }
        let path = modelURL.path
        let fileBytes = (try? FileManager.default.attributesOfItem(atPath: path)[.size] as? Int64) ?? nil
        DiagnosticLog.log(.cleanup, "loading \(cleanupModel.shortName) (file \(fileBytes.map { "\($0 / 1_048_576) MB" } ?? "missing")) with GPU offload · \(DiagnosticLog.memory())")
        llama_backend_init()
        var params = llama_model_default_params(); params.n_gpu_layers = 99
        guard let loaded = llama_model_load_from_file(path, params) else {
            DiagnosticLog.log(.cleanup, "llama could not load the model file")
            throw CoreError.message("Could not load \(cleanupModel.displayName) at \(path).")
        }
        if cancelFlag.isCancelled {
            llama_model_free(loaded)
            throw CancellationError()
        }
        model = loaded
        DiagnosticLog.log(.cleanup, "model loaded · \(DiagnosticLog.memory())")
    }

    func unload() {
        DiagnosticLog.log(.cleanup, "unloading \(cleanupModel.shortName)")
        cachedPrefixTokens = []
        if let context { llama_free(context); self.context = nil }
        if let model { llama_model_free(model); self.model = nil }
    }

    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, cancelFlag: CancelFlag) throws -> String {
        guard let model else { throw CoreError.message("Tidy model is not prepared.") }
        let vocab = llama_model_get_vocab(model)!
        let template = cleanupModel == .custom ? llama_model_chat_template(model, nil).map { String(cString: $0) } : nil
        func prompt(for text: String, entries: [DictionaryEntry]) -> [TidyPrompt.Segment] {
            cleanupModel == .custom
                ? TidyPrompt.customSegments(text: text, dictionary: entries, template: template)
                : TidyPrompt.segments(model: cleanupModel, text: text, dictionary: entries, level: level)
        }
        let maxOverhead = TidyPrompt.Limits.maxPromptTokens - TidyPrompt.Limits.minPromptTokens
        let activeDictionary = TidyPrompt.fittingDictionary(dictionary, maxOverhead: maxOverhead) { entries in
            tokenize(prompt(for: "", entries: entries), vocab: vocab).count
        }
        let overhead = tokenize(prompt(for: "", entries: activeDictionary), vocab: vocab).count
        let room = TidyPrompt.Limits.maxPromptTokens - overhead
        guard room > 0 else { throw CoreError.message("Prompt is too long for the tidy model context.") }
        var pending = TidyPrompt.chunks(of: text, maxCharacters: room * TidyPrompt.Limits.charactersPerToken)
        var cleaned: [String] = [], chunks: [TidyPrompt.Chunk] = []
        while !pending.isEmpty {
            if cancelFlag.isCancelled { throw CancellationError() }
            let chunk = pending.removeFirst()
            let segments = prompt(for: chunk.text, entries: activeDictionary)
            let split = TidyPrompt.splitPrefix(segments)
            let prefixTokens = tokenize(split.prefix, vocab: vocab, isStart: true)
            let suffixTokens = tokenize(split.suffix, vocab: vocab, isStart: prefixTokens.isEmpty)
            let tokens = prefixTokens + suffixTokens
            guard tokens.count <= TidyPrompt.Limits.maxPromptTokens else {
                let scaled = TidyPrompt.resplitLimit(characterCount: chunk.text.count, totalTokens: tokens.count, overhead: overhead)
                var smaller = TidyPrompt.chunks(of: chunk.text, maxCharacters: scaled)
                guard smaller.count > 1 else { throw CoreError.message("Dictation is too long for the tidy model context.") }
                smaller[smaller.count - 1].endsParagraph = chunk.endsParagraph
                pending.insert(contentsOf: smaller, at: 0)
                continue
            }
            cleaned.append(try generate(tokens, prefixCount: prefixTokens.count, model: model, vocab: vocab, cancelFlag: cancelFlag))
            chunks.append(chunk)
        }
        let output = TidyPrompt.joining(cleaned, chunks: chunks)
        guard !output.isEmpty else { throw CoreError.message("\(cleanupModel.shortName) returned empty output.") }
        return output
    }

    func tokenize(_ segments: [TidyPrompt.Segment], vocab: OpaquePointer, isStart: Bool = true) -> [llama_token] {
        var tokens: [llama_token] = []
        for segment in segments where !segment.text.isEmpty {
            let addSpecial = isStart && tokens.isEmpty
            var capacity = segment.text.utf8.count + 16
            var buffer = [llama_token](repeating: 0, count: capacity)
            var count = llama_tokenize(vocab, segment.text, Int32(segment.text.utf8.count), &buffer, Int32(capacity), addSpecial, segment.parseSpecial)
            if count < 0 {
                capacity = Int(-count) + 8
                buffer = [llama_token](repeating: 0, count: capacity)
                count = llama_tokenize(vocab, segment.text, Int32(segment.text.utf8.count), &buffer, Int32(capacity), addSpecial, segment.parseSpecial)
            }
            guard count > 0 else { continue }
            tokens.append(contentsOf: buffer.prefix(Int(count)))
        }
        return tokens
    }

    private func ensureContext(_ model: OpaquePointer) throws -> OpaquePointer {
        if let context { return context }
        DiagnosticLog.log(.cleanup, "creating context (n_ctx \(TidyPrompt.Limits.nContext)) · \(DiagnosticLog.memory())")
        var params = llama_context_default_params()
        params.n_ctx = UInt32(TidyPrompt.Limits.nContext)
        params.n_batch = UInt32(TidyPrompt.Limits.batchSize)
        guard let created = llama_init_from_model(model, params) else { throw CoreError.message("Could not initialize the \(cleanupModel.shortName) context.") }
        context = created
        cachedPrefixTokens = []
        return created
    }

    private func discardContext() {
        cachedPrefixTokens = []
        if let context { llama_free(context); self.context = nil }
    }

    func generate(_ prompt: [llama_token], prefixCount: Int, model: OpaquePointer, vocab: OpaquePointer, cancelFlag: CancelFlag, maxOutputTokens: Int? = nil, stripThinking: Bool? = nil) throws -> String {
        let context = try ensureContext(model)
        let shortName = cleanupModel.shortName
        let mem = llama_get_memory(context)
        var startOffset = 0
        if prefixCount > 0, cachedPrefixTokens.count == prefixCount, prompt.starts(with: cachedPrefixTokens),
           llama_memory_seq_rm(mem, 0, Int32(prefixCount), -1),
           llama_memory_seq_pos_max(mem, 0) == Int32(prefixCount - 1) {
            startOffset = prefixCount
        } else {
            // First run, changed dictionary/prompt, or a hybrid architecture that rejects partial eviction.
            llama_memory_clear(mem, true)
            cachedPrefixTokens = []
        }
        for offset in stride(from: startOffset, to: prompt.count, by: TidyPrompt.Limits.batchSize) {
            if cancelFlag.isCancelled { cachedPrefixTokens = []; throw CancellationError() }
            var batch = Array(prompt[offset..<min(offset + TidyPrompt.Limits.batchSize, prompt.count)])
            let status = batch.withUnsafeMutableBufferPointer { llama_decode(context, llama_batch_get_one($0.baseAddress, Int32($0.count))) }
            guard status == 0 else {
                DiagnosticLog.log(.cleanup, "llama_decode (prompt) returned \(status)")
                discardContext()
                throw CoreError.message("\(shortName) prompt decoding failed (\(status)).")
            }
        }
        cachedPrefixTokens = prefixCount > 0 ? Array(prompt.prefix(prefixCount)) : []
        let sampler = llama_sampler_chain_init(llama_sampler_chain_default_params())!
        defer { llama_sampler_free(sampler) }
        llama_sampler_chain_add(sampler, llama_sampler_init_greedy())
        var bytes = [UInt8](), ended = false
        var piece = [CChar](repeating: 0, count: 256)
        let budget = maxOutputTokens ?? TidyPrompt.Limits.outputBudget(promptTokens: prompt.count)
        for step in 0..<budget {
            if cancelFlag.isCancelled { cachedPrefixTokens = []; throw CancellationError() }
            var token = llama_sampler_sample(sampler, context, -1)
            if llama_vocab_is_eog(vocab, token) { ended = true; break }
            var n = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, false)
            if n < 0 {
                piece = [CChar](repeating: 0, count: Int(-n))
                n = llama_token_to_piece(vocab, token, &piece, Int32(piece.count), 0, false)
            }
            guard n >= 0 else { discardContext(); throw CoreError.message("\(shortName) token decoding failed.") }
            if n > 0 {
                piece.withUnsafeBytes { raw in
                    bytes.append(contentsOf: raw.prefix(Int(n)))
                }
            }
            // A model that starts repeating a phrase consecutively is looping; fail cleanly so the raw transcript survives.
            if bytes.count >= 72 && (step & 3) == 0 && TidyPrompt.isRepeating(bytes) {
                throw CoreError.message("\(shortName) started repeating itself.")
            }
            guard llama_decode(context, llama_batch_get_one(&token, 1)) == 0 else {
                DiagnosticLog.log(.cleanup, "llama_decode (generation) failed after \(bytes.count) bytes")
                discardContext()
                throw CoreError.message("\(shortName) generation failed.")
            }
        }
        if bytes.count >= 72 && TidyPrompt.isRepeating(bytes) {
            throw CoreError.message("\(shortName) started repeating itself.")
        }
        var output = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if stripThinking ?? (cleanupModel == .custom) { output = TidyPrompt.strippingThinking(output) }
        if !ended {
            throw CoreError.message("\(shortName) output exceeded its token limit.")
        }
        guard !output.isEmpty else { throw CoreError.message("\(shortName) returned empty output.") }
        return output
    }
}

/// Runs a quantized GGUF through the llama.cpp C interface, entirely in process.
public actor LlamaTidier: TextTidying {
    private let cleanupModel: CleanupModel
    private let modelURL: URL
    /// Dedicated serial queue so blocking C model loads, inference, and unloads never starve Swift's cooperative pool
    /// and never race with each other across actor suspension points.
    private let worker = DispatchQueue(label: "corvanib.llama", qos: .userInitiated)
    private let runtime: LlamaRuntime

    public init(model: CleanupModel = .corvanibClean1_7B, modelURL: URL? = nil) {
        self.cleanupModel = model
        let resolvedURL = modelURL ?? model.url
        self.modelURL = resolvedURL
        self.runtime = LlamaRuntime(model: model, modelURL: resolvedURL)
    }

    func runOnWorker<T: Sendable>(_ body: @escaping @Sendable (LlamaRuntime, CancelFlag) throws -> T) async throws -> T {
        let runtime = self.runtime
        let flag = CancelFlag()
        if Task.isCancelled { throw CancellationError() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                worker.async {
                    do { continuation.resume(returning: try body(runtime, flag)) }
                    catch { continuation.resume(throwing: error) }
                }
            }
        } onCancel: {
            flag.cancel()
        }
    }

    public func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        if cleanupModel == .custom, CustomCleanupModel.stored == nil { throw CoreError.message("Choose a custom clean-up model in Settings first.") }
        if !FileManager.default.fileExists(atPath: modelURL.path) {
            let expected = cleanupModel.approximateBytes
            let downloader = ModelDownloader(expectedBytes: expected > 0 ? expected : nil)
            try await downloader.download(from: cleanupModel.downloadURL, to: modelURL, expectedSHA256: cleanupModel.sha256, progress: progress)
        }
    }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        let alreadyLoaded = try await runOnWorker { runtime, _ in runtime.isLoaded }
        if alreadyLoaded { return }
        try await download(progress: progress)
        try Task.checkCancellation()
        try await runOnWorker { runtime, flag in try runtime.load(cancelFlag: flag) }
    }

    public func unload() async {
        let runtime = self.runtime
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            worker.async {
                runtime.unload()
                continuation.resume()
            }
        }
    }

    public func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
        try await runOnWorker { runtime, flag in
            try runtime.tidy(text, dictionary: dictionary, level: level, cancelFlag: flag)
        }
    }

    /// Test hook: runs `work` on the same serial worker queue as inference and `unload()`.
    func runSerializedForTesting(_ work: @escaping @Sendable () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            worker.async {
                work()
                continuation.resume()
            }
        }
    }
}
#else
/// Fallback tidier used on platforms without llama.cpp (e.g. iOS) if a GGUF cleanup model is ever selected.
struct UnavailableTidier: TextTidying {
    let model: CleanupModel

    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        throw CoreError.message("\(model.displayName) is not supported on this platform.")
    }

    func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel) async throws -> String {
        throw CoreError.message("\(model.displayName) is not supported on this platform.")
    }
}
#endif
