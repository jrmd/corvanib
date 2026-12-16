import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Availability status of Apple's on-device Foundation Models for Quill Markdown tidying.
public enum NoteMarkdownTidierAvailability: Equatable, Sendable {
    case available
    case appleIntelligenceNotEnabled
    case modelNotReady
    case deviceNotEligible
    case unsupportedOS

    public var isAvailable: Bool {
        self == .available
    }

    public var userFacingReason: String {
        switch self {
        case .available:
            "Apple Intelligence is ready to tidy notes into Markdown."
        case .appleIntelligenceNotEnabled:
            "Turn on Apple Intelligence in System Settings › Apple Intelligence & Siri to tidy notes with Markdown."
        case .modelNotReady:
            "Apple Intelligence is still preparing its on-device model. Try again in a moment."
        case .deviceNotEligible:
            "Apple Intelligence isn’t available on this Mac."
        case .unsupportedOS:
            "Markdown tidying with Apple Intelligence requires macOS 26 or later."
        }
    }

    public init(_ appleAvailability: AppleFoundationModelsAvailability) {
        switch appleAvailability {
        case .available: self = .available
        case .appleIntelligenceNotEnabled: self = .appleIntelligenceNotEnabled
        case .modelNotReady: self = .modelNotReady
        case .deviceNotEligible: self = .deviceNotEligible
        case .unsupportedOS: self = .unsupportedOS
        }
    }
}

/// Scope of Markdown tidying applied by `NoteMarkdownTidier`.
public enum NoteMarkdownTidyScope: Equatable, Sendable {
    /// Formats a full note into structured Markdown (section headings, lists, checklists, concise paragraphs).
    case fullNote
    /// Tidies a selected passage or dictated snippet in place without inventing a top-level document title.
    case selection
}

/// Typed failures produced by `NoteMarkdownTidier`.
public enum NoteMarkdownTidierError: LocalizedError, Equatable, Sendable {
    case unavailable(NoteMarkdownTidierAvailability)
    case emptyInput
    case contextTooLong
    case unsupportedLanguage
    case guardrailRefusal
    case busy
    case rateLimited
    case timeout
    case emptyOutput
    case failed(String)

    public var errorDescription: String? {
        switch self {
        case .unavailable(let availability):
            availability.userFacingReason
        case .emptyInput:
            "Add or select some text before tidying."
        case .contextTooLong:
            "This note is too long to tidy all at once. Select a smaller section to tidy it in parts."
        case .unsupportedLanguage:
            "Apple Intelligence doesn’t support tidying notes in this language yet."
        case .guardrailRefusal:
            "Apple Intelligence couldn’t tidy this text."
        case .busy:
            "Markdown tidying is already running. Try again in a moment."
        case .rateLimited:
            "Apple Intelligence is busy right now. Try again in a moment."
        case .timeout:
            "Apple Intelligence timed out while tidying. Try again."
        case .emptyOutput:
            "Apple Intelligence returned empty output."
        case .failed(let message):
            message
        }
    }
}

/// Prompt construction and output sanitization for Apple Foundation Models Markdown tidying.
public enum NoteMarkdownTidyPrompt {
    static let fullNoteSystemTemplate = """
    You format raw dictated or typed notes into clean, well-structured standard Markdown.
    - Organize natural sections with `##` or `###` headings when the note covers distinct topics. Do not repeat the note's title as a top-level `#` heading unless it is already present in the body.
    - Turn enumerated points into `- ` bullet lists and sequential steps into `1. ` numbered lists.
    - Turn explicit to-dos, reminders, or action items into Markdown task checklists (`- [ ] `), preserving any already-checked items (`- [x] `).
    - Keep narrative prose in concise, well-spaced paragraphs, fixing filler words, speech hesitations, punctuation, and capitalization.
    - Preserve existing valid Markdown formatting (links, inline code, fenced code blocks, blockquotes, strikethrough, bold, italic, checked tasks).
    - Preserve every fact, name, number, date, URL, and the user's exact meaning, tone, and language. Never invent or embellish facts.
    - Spell these terms exactly as written: {{VOCAB}}
    Output ONLY the formatted Markdown body with no preamble, explanation, commentary, or outer ```markdown code fences.
    """

    static let selectionSystemTemplate = """
    You tidy a selected snippet or dictated passage from a note into clean standard Markdown.
    - Fix filler words, punctuation, capitalization, and line structure cleanly.
    - Use bullet lists (`- `), numbered lists (`1. `), task checklists (`- [ ] ` / `- [x] `), or concise paragraphs when they fit the passage.
    - Do not add a top-level `#` document title or extra headings unless the passage clearly contains distinct subsections.
    - Preserve existing valid Markdown formatting (links, inline code, fenced code blocks, blockquotes, strikethrough, bold, italic, checked tasks).
    - Preserve every fact, name, number, date, URL, and the user's exact meaning, tone, and language. Never invent or embellish facts.
    - Spell these terms exactly as written: {{VOCAB}}
    Output ONLY the tidied Markdown snippet with no preamble, explanation, commentary, or outer ```markdown code fences.
    """

    public static func systemInstructions(
        scope: NoteMarkdownTidyScope,
        dictionary: [DictionaryEntry] = []
    ) -> String {
        let template = scope == .fullNote ? fullNoteSystemTemplate : selectionSystemTemplate
        return TidyPrompt.substitutingVocabulary(in: template, dictionary: dictionary)
    }

    public static func userPrompt(
        for text: String,
        scope: NoteMarkdownTidyScope,
        noteTitle: String? = nil
    ) -> String {
        switch scope {
        case .fullNote:
            if let title = noteTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
               !title.isEmpty,
               title != NoteDocument.defaultUntitledTitle {
                return "Note title (for context only, do not repeat as an H1): \(title)\n\nFormat the following note into clean Markdown:\n\n\(text)"
            }
            return "Format the following note into clean Markdown:\n\n\(text)"
        case .selection:
            return "Tidy the following note excerpt into clean Markdown:\n\n\(text)"
        }
    }

    /// Cleans raw model output: removes reasoning tags, strips accidental outer ` ```markdown ` fences
    /// (without corrupting legitimate inner code blocks), removes conservative LLM preambles, normalizes
    /// line endings, and trims trailing spaces per line.
    public static func sanitizeOutput(_ raw: String) -> String {
        var text = TidyPrompt.strippingThinking(raw)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        text = stripConversationalPreamble(text)
        text = stripOuterMarkdownFence(text)

        let cleanedLines = text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                var slice = line
                while let last = slice.last, last == " " || last == "\t" {
                    slice = slice.dropLast()
                }
                return String(slice)
            }

        // Trim blank edge lines without touching internal spacing.
        var start = 0
        var end = cleanedLines.count
        while start < end && cleanedLines[start].isEmpty { start += 1 }
        while end > start && cleanedLines[end - 1].isEmpty { end -= 1 }
        return cleanedLines[start..<end].joined(separator: "\n")
    }

    private static let preamblePatterns: [String] = [
        "here is the formatted markdown:",
        "here's the formatted markdown:",
        "here is your formatted markdown:",
        "here's your formatted markdown:",
        "here is the tidied markdown:",
        "here's the tidied markdown:",
        "here is the tidied note:",
        "here's the tidied note:",
        "here is your tidied note:",
        "here's your tidied note:",
        "here is the formatted note:",
        "here's the formatted note:",
        "formatted markdown:",
        "tidied markdown:",
    ]

    private static func stripConversationalPreamble(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2 else { return text }
        let firstLower = lines[0].trimmingCharacters(in: .whitespaces).lowercased()
        guard preamblePatterns.contains(firstLower) else { return text }
        var rest = Array(lines.dropFirst())
        while rest.first?.trimmingCharacters(in: .whitespaces).isEmpty == true {
            rest.removeFirst()
        }
        return rest.joined(separator: "\n")
    }

    private static func stripOuterMarkdownFence(_ text: String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 2 else { return text }

        let first = lines[0].trimmingCharacters(in: .whitespaces)
        let last = lines[lines.count - 1].trimmingCharacters(in: .whitespaces)

        guard first.hasPrefix("```") else { return text }
        let fenceCount = first.prefix { $0 == "`" }.count
        guard fenceCount >= 3 else { return text }

        let closingFence = String(repeating: "`", count: fenceCount)
        guard last == closingFence else { return text }

        let infoString = first.dropFirst(fenceCount).trimmingCharacters(in: .whitespaces).lowercased()
        let innerLines = Array(lines[1..<(lines.count - 1)])

        let isExplicitMarkdownFence = infoString == "markdown" || infoString == "md"
        if isExplicitMarkdownFence {
            return innerLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        }

        // For a bare ``` fence, unwrap only if there are no inner triple-backtick lines
        // (avoiding corruption when a note starts and ends with two distinct code blocks).
        if infoString.isEmpty {
            let hasInnerFence = innerLines.contains { line in
                line.trimmingCharacters(in: .whitespaces).hasPrefix("```")
            }
            if !hasInnerFence {
                return innerLines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        return text
    }
}

// MARK: - Backend Protocol

protocol NoteMarkdownTidyBackend: Sendable {
    func prewarm(instructions: String) async
    func generate(instructions: String, prompt: String) async throws -> String
}

#if canImport(FoundationModels)
@available(macOS 26.0, iOS 26.0, *)
private actor AppleFoundationModelsNoteTidyBackend: NoteMarkdownTidyBackend {
    private let model: SystemLanguageModel

    init() {
        self.model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    func prewarm(instructions: String) async {
        guard NoteMarkdownTidier.currentAvailability() == .available else { return }
        let session = LanguageModelSession(model: model, instructions: Instructions(instructions))
        session.prewarm()
    }

    func generate(instructions: String, prompt: String) async throws -> String {
        let session = LanguageModelSession(model: model, instructions: Instructions(instructions))
        #if compiler(>=6.4)
        let options = GenerationOptions(samplingMode: .greedy)
        #else
        let options = GenerationOptions(sampling: .greedy)
        #endif
        do {
            let response = try await session.respond(to: prompt, options: options)
            return response.content
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapError(error)
        }
    }

    private static func mapError(_ error: Error) -> Error {
        #if compiler(>=6.4)
        if #available(macOS 27.0, iOS 27.0, *) {
            if let lmError = error as? LanguageModelError {
                switch lmError {
                case .contextSizeExceeded:
                    return NoteMarkdownTidierError.contextTooLong
                case .unsupportedLanguageOrLocale:
                    return NoteMarkdownTidierError.unsupportedLanguage
                case .guardrailViolation, .refusal:
                    return NoteMarkdownTidierError.guardrailRefusal
                case .rateLimited:
                    return NoteMarkdownTidierError.rateLimited
                case .timeout:
                    return NoteMarkdownTidierError.timeout
                default:
                    return NoteMarkdownTidierError.failed(lmError.localizedDescription)
                }
            }
            if let sysError = error as? SystemLanguageModel.Error {
                switch sysError {
                case .assetsUnavailable:
                    return NoteMarkdownTidierError.unavailable(.modelNotReady)
                @unknown default:
                    return NoteMarkdownTidierError.failed(sysError.localizedDescription)
                }
            }
        }
        #endif
        return mapLegacyGenerationError(error)
    }

    @available(macOS, introduced: 26.0, deprecated: 27.0)
    @available(iOS, introduced: 26.0, deprecated: 27.0)
    private static func mapLegacyGenerationError(_ error: Error) -> Error {
        guard let genError = error as? LanguageModelSession.GenerationError else {
            return NoteMarkdownTidierError.failed(error.localizedDescription)
        }
        switch genError {
        case .exceededContextWindowSize:
            return NoteMarkdownTidierError.contextTooLong
        case .assetsUnavailable:
            return NoteMarkdownTidierError.unavailable(.modelNotReady)
        case .unsupportedLanguageOrLocale:
            return NoteMarkdownTidierError.unsupportedLanguage
        case .guardrailViolation, .refusal:
            return NoteMarkdownTidierError.guardrailRefusal
        case .rateLimited:
            return NoteMarkdownTidierError.rateLimited
        case .concurrentRequests:
            return NoteMarkdownTidierError.busy
        case .unsupportedGuide, .decodingFailure:
            return NoteMarkdownTidierError.failed(genError.localizedDescription)
        @unknown default:
            return NoteMarkdownTidierError.failed(genError.localizedDescription)
        }
    }
}
#endif

private struct UnavailableNoteTidyBackend: NoteMarkdownTidyBackend {
    func prewarm(instructions: String) async {}
    func generate(instructions: String, prompt: String) async throws -> String {
        throw NoteMarkdownTidierError.unavailable(.unsupportedOS)
    }
}

// MARK: - Tidier Actor

/// On-device Markdown formatter for Quill notes powered by Apple Foundation Models (`SystemLanguageModel`).
public actor NoteMarkdownTidier {
    public static let shared = NoteMarkdownTidier()

    private let availabilityProvider: @Sendable () -> NoteMarkdownTidierAvailability
    private let backend: any NoteMarkdownTidyBackend

    public init() {
        self.availabilityProvider = { Self.currentAvailability() }
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            self.backend = AppleFoundationModelsNoteTidyBackend()
        } else {
            self.backend = UnavailableNoteTidyBackend()
        }
        #else
        self.backend = UnavailableNoteTidyBackend()
        #endif
    }

    init(
        availabilityProvider: @escaping @Sendable () -> NoteMarkdownTidierAvailability,
        backend: any NoteMarkdownTidyBackend
    ) {
        self.availabilityProvider = availabilityProvider
        self.backend = backend
    }

    /// Synchronous availability check suitable for SwiftUI view/toolbar state.
    public static func currentAvailability() -> NoteMarkdownTidierAvailability {
        NoteMarkdownTidierAvailability(VoiceRewriteModelResolver.currentAppleAvailability())
    }

    /// Returns the tidier's current Apple Foundation Models availability.
    public func availability() -> NoteMarkdownTidierAvailability {
        availabilityProvider()
    }

    /// Prewarms Apple's on-device language model session so the first tidy action responds quickly.
    public func prewarm() async {
        guard availabilityProvider().isAvailable else { return }
        let instructions = NoteMarkdownTidyPrompt.systemInstructions(scope: .fullNote)
        await backend.prewarm(instructions: instructions)
    }

    /// Tidies a full note's body into well-structured standard Markdown.
    public func tidyNote(
        _ text: String,
        title: String? = nil,
        dictionary: [DictionaryEntry] = []
    ) async throws -> String {
        try await tidy(text, scope: .fullNote, title: title, dictionary: dictionary)
    }

    /// Tidies a selected passage or dictated snippet into clean Markdown in place.
    public func tidySelection(
        _ text: String,
        dictionary: [DictionaryEntry] = []
    ) async throws -> String {
        try await tidy(text, scope: .selection, title: nil, dictionary: dictionary)
    }

    /// Tidies raw dictated or typed note text according to `scope`.
    public func tidy(
        _ text: String,
        scope: NoteMarkdownTidyScope,
        title: String? = nil,
        dictionary: [DictionaryEntry] = []
    ) async throws -> String {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw NoteMarkdownTidierError.emptyInput
        }
        let status = availabilityProvider()
        guard status.isAvailable else {
            throw NoteMarkdownTidierError.unavailable(status)
        }

        let instructions = NoteMarkdownTidyPrompt.systemInstructions(scope: scope, dictionary: dictionary)
        let prompt = NoteMarkdownTidyPrompt.userPrompt(for: text, scope: scope, noteTitle: title)
        DiagnosticLog.log(.cleanup, "quill tidy · scope \(scope) · input \(text.count) chars")

        let rawOutput = try await backend.generate(instructions: instructions, prompt: prompt)
        let cleaned = NoteMarkdownTidyPrompt.sanitizeOutput(rawOutput)
        guard !cleaned.isEmpty else {
            throw NoteMarkdownTidierError.emptyOutput
        }
        return cleaned
    }
}
