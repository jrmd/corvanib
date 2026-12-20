import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif
#if canImport(llama)
import llama
#endif

/// Local text-rewriting engine that transforms selected text according to a spoken instruction.
public protocol TextRewriting: Sendable {
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry]) async throws -> String
    func unload() async
}

/// Availability state of Apple's on-device Foundation Models (`SystemLanguageModel`, macOS 26+).
public enum AppleFoundationModelsAvailability: Equatable, Sendable {
    case available
    case appleIntelligenceNotEnabled
    case modelNotReady
    case deviceNotEligible
    case unsupportedOS
}

/// Which on-device language model backend powers Voice Rewrite.
public enum VoiceRewriteBackend: Equatable, Sendable {
    /// Apple's on-device Foundation Models (`SystemLanguageModel`, macOS 26+ with Apple Intelligence).
    case appleFoundationModels
    /// The user's configured custom instruct GGUF model via llama.cpp.
    case customModel

    public var shortName: String {
        switch self {
        case .appleFoundationModels: "Apple Foundation Models"
        case .customModel: CleanupModel.custom.shortName
        }
    }

    public var displayName: String {
        switch self {
        case .appleFoundationModels: "Apple Foundation Models"
        case .customModel: CleanupModel.custom.displayName
        }
    }
}

/// Internal wrapper signalling that Apple Foundation Models could not fulfill a specific rewrite request
/// and `DictationPipeline` may retry with an installed custom instruct GGUF if one is available.
struct VoiceRewriteFallbackEligibleError: LocalizedError, Sendable {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

/// Chooses which on-device backend should power Voice Rewrite.
/// Prefers Apple Foundation Models (macOS 26+) and falls back to an installed custom instruct GGUF.
/// Built-in Corvanib Clean models are never used because they are single-task dictation cleaners, not general instruction followers.
public enum VoiceRewriteModelResolver {
    public static func currentAppleAvailability() -> AppleFoundationModelsAvailability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, iOS 26.0, *) {
            let model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
            switch model.availability {
            case .available:
                return .available
            case .unavailable(.appleIntelligenceNotEnabled):
                return .appleIntelligenceNotEnabled
            case .unavailable(.modelNotReady):
                return .modelNotReady
            case .unavailable(.deviceNotEligible):
                return .deviceNotEligible
            @unknown default:
                return .deviceNotEligible
            }
        }
        #endif
        return .unsupportedOS
    }

    public static func isCustomModelInstalled() -> Bool {
        #if canImport(llama)
        return CustomCleanupModel.stored != nil && CleanupModel.custom.isInstalled
        #else
        return false
        #endif
    }

    /// Returns `.appleFoundationModels` when Apple's on-device model is available,
    /// otherwise `.customModel` when a custom GGUF is configured and installed, or `nil` when neither is available.
    public static func resolve(
        appleAvailability: AppleFoundationModelsAvailability = currentAppleAvailability(),
        customModelInstalled: Bool = isCustomModelInstalled()
    ) -> VoiceRewriteBackend? {
        if appleAvailability == .available {
            return .appleFoundationModels
        }
        if customModelInstalled {
            return .customModel
        }
        return nil
    }

    public static func makeRewriter(for backend: VoiceRewriteBackend) -> any TextRewriting {
        switch backend {
        case .appleFoundationModels:
            #if canImport(FoundationModels)
            if #available(macOS 26.0, iOS 26.0, *) {
                return FoundationModelsRewriter()
            }
            #endif
            return UnavailableRewriter(error: unavailableError(for: .unsupportedOS))
        case .customModel:
            #if canImport(llama)
            return LlamaTidier(model: .custom)
            #else
            return UnavailableRewriter(error: unavailableError(for: .unsupportedOS))
            #endif
        }
    }

    public static func unavailableError(for availability: AppleFoundationModelsAvailability = currentAppleAvailability()) -> DictationError {
        switch availability {
        case .appleIntelligenceNotEnabled:
            DictationError(
                .rewriteModelUnavailable,
                "Voice Rewrite needs Apple Intelligence (turn it on in System Settings › Apple Intelligence & Siri) or a custom model in Settings › Models."
            )
        case .modelNotReady:
            DictationError(
                .rewriteModelUnavailable,
                "Apple Intelligence is still preparing its on-device model. Try again shortly, or configure a custom model in Settings › Models."
            )
        case .deviceNotEligible, .unsupportedOS, .available:
            DictationError(
                .rewriteModelUnavailable,
                "Voice Rewrite needs Apple Intelligence or a custom model in Settings › Models."
            )
        }
    }

    public static var unavailableError: DictationError {
        unavailableError(for: currentAppleAvailability())
    }
}

private struct UnavailableRewriter: TextRewriting {
    let error: DictationError
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws { throw error }
    func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry]) async throws -> String { throw error }
    func unload() async {}
}

#if canImport(FoundationModels)
/// On-device rewriter powered by Apple's `SystemLanguageModel` (macOS 26+ / iOS 26+ with Apple Intelligence).
@available(macOS 26.0, iOS 26.0, *)
public actor FoundationModelsRewriter: TextRewriting {
    private let model: SystemLanguageModel

    public init() {
        self.model = SystemLanguageModel(useCase: .general, guardrails: .permissiveContentTransformations)
    }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        let availability = VoiceRewriteModelResolver.currentAppleAvailability()
        guard availability == .available else {
            throw VoiceRewriteModelResolver.unavailableError(for: availability)
        }
        // Prewarm the on-device system model with the base rewrite instructions so first-token latency stays low.
        let session = LanguageModelSession(model: model, instructions: Instructions(VoiceRewritePrompt.system(dictionary: [])))
        session.prewarm()
    }

    public func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry]) async throws -> String {
        guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationError(.noSelectedText, "Select some text before running Voice Rewrite.")
        }
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return selectedText
        }
        let availability = VoiceRewriteModelResolver.currentAppleAvailability()
        guard availability == .available else {
            throw VoiceRewriteFallbackEligibleError(underlying: VoiceRewriteModelResolver.unavailableError(for: availability))
        }

        let instructions = VoiceRewritePrompt.system(dictionary: dictionary)
        let userPrompt = VoiceRewritePrompt.userMessage(selectedText: selectedText, instruction: instruction)
        DiagnosticLog.log(.cleanup, "voice rewrite · model Apple Foundation Models · selection \(selectedText.count) chars")

        let session = LanguageModelSession(model: model, instructions: Instructions(instructions))
        #if compiler(>=6.4)
        let options = GenerationOptions(samplingMode: .greedy)
        #else
        let options = GenerationOptions(sampling: .greedy)
        #endif
        do {
            let response = try await session.respond(to: userPrompt, options: options)
            let output = VoiceRewritePrompt.cleaningOutput(response.content)
            guard !output.isEmpty else {
                throw CoreError.message("Apple Foundation Models returned empty output.")
            }
            return output
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw Self.mapError(error)
        }
    }

    public func unload() async {
        // SystemLanguageModel memory is managed by macOS.
    }

    private static func mapError(_ error: Error) -> Error {
        #if compiler(>=6.4)
        if #available(macOS 27.0, iOS 27.0, *) {
            if let lmError = error as? LanguageModelError {
                switch lmError {
                case .contextSizeExceeded:
                    return DictationError(.other, "Selected text is too long to rewrite at once. Try selecting a shorter passage.")
                case .unsupportedLanguageOrLocale:
                    return VoiceRewriteFallbackEligibleError(
                        underlying: DictationError(.other, "Apple Intelligence doesn’t support rewriting in this language. Configure a custom model in Settings › Models to rewrite in this language.")
                    )
                case .guardrailViolation, .refusal:
                    return VoiceRewriteFallbackEligibleError(
                        underlying: DictationError(.other, "Apple Intelligence couldn’t rewrite this selection.")
                    )
                case .rateLimited:
                    return DictationError(.other, "Apple Intelligence is busy right now. Try again in a moment.")
                case .timeout:
                    return DictationError(.other, "Apple Intelligence timed out while rewriting. Try again.")
                default:
                    return DictationError(.other, lmError.localizedDescription)
                }
            }
            if let sysError = error as? SystemLanguageModel.Error {
                switch sysError {
                case .assetsUnavailable:
                    return VoiceRewriteFallbackEligibleError(underlying: VoiceRewriteModelResolver.unavailableError(for: .modelNotReady))
                @unknown default:
                    return DictationError(.other, sysError.localizedDescription)
                }
            }
        }
        #endif
        return mapLegacyGenerationError(error)
    }

    @available(macOS, introduced: 26.0, deprecated: 27.0)
    @available(iOS, introduced: 26.0, deprecated: 27.0)
    private static func mapLegacyGenerationError(_ error: Error) -> Error {
        guard let genError = error as? LanguageModelSession.GenerationError else { return error }
        switch genError {
        case .exceededContextWindowSize:
            return DictationError(.other, "Selected text is too long to rewrite at once. Try selecting a shorter passage.")
        case .assetsUnavailable:
            return VoiceRewriteFallbackEligibleError(underlying: VoiceRewriteModelResolver.unavailableError(for: .modelNotReady))
        case .unsupportedLanguageOrLocale:
            return VoiceRewriteFallbackEligibleError(
                underlying: DictationError(.other, "Apple Intelligence doesn’t support rewriting in this language. Configure a custom model in Settings › Models to rewrite in this language.")
            )
        case .guardrailViolation, .refusal:
            return VoiceRewriteFallbackEligibleError(
                underlying: DictationError(.other, "Apple Intelligence couldn’t rewrite this selection.")
            )
        case .rateLimited:
            return DictationError(.other, "Apple Intelligence is busy right now. Try again in a moment.")
        case .concurrentRequests:
            return DictationError(.busy, "Voice Rewrite is already running. Try again in a moment.")
        case .unsupportedGuide, .decodingFailure:
            return DictationError(.other, genError.localizedDescription)
        @unknown default:
            return DictationError(.other, genError.localizedDescription)
        }
    }
}
#endif

/// Builds prompts and manages token budgets for local Voice Rewrite inference.
public enum VoiceRewritePrompt {
    enum Limits {
        static let nContext: Int32 = TidyPrompt.Limits.nContext
        /// Maximum prompt tokens (system + vocabulary + instruction + selected text) in the 4096-token window.
        static let maxPromptTokens = 2048
        /// Minimum room guaranteed for the instruction and selected text after system/vocabulary overhead.
        static let minContentTokens = 512
        /// Upper bound on generated tokens so expansions ("make this a full email") fit cleanly inside `nContext`.
        static let outputReserve = 2048

        static func outputBudget(promptTokens: Int) -> Int {
            max(1, min(outputReserve, promptTokens + 512, Int(nContext) - promptTokens - 8))
        }
    }

    static let systemTemplate = """
    You edit and reformat selected text according to the user's spoken instruction.
    - Apply the instruction faithfully to the selected text only.
    - When asked to add new lines or line breaks, split the existing items or sentences onto separate lines rather than repeating or inventing text.
    - Preserve meaning and tone unless the instruction asks to change them.
    - Spell these terms exactly as written: {{VOCAB}}
    Output only the rewritten text, with no commentary, preamble, or surrounding quotes.
    """

    public static func system(dictionary: [DictionaryEntry]) -> String {
        TidyPrompt.substitutingVocabulary(in: systemTemplate, dictionary: dictionary)
    }

    public static func userMessage(selectedText: String, instruction: String) -> String {
        let trimmedInstruction = instruction.trimmingCharacters(in: .whitespacesAndNewlines)
        return "Instruction: \(trimmedInstruction)\n\nText:\n\(selectedText)"
    }

    /// Segments the rewrite prompt for a custom GGUF model so only chat template scaffolding is parsed as special tokens;
    /// selected text and spoken instructions stay plain text and cannot inject control tokens.
    static func segments(
        model: CleanupModel = .custom,
        selectedText: String,
        instruction: String,
        dictionary: [DictionaryEntry],
        template: String? = nil
    ) -> [TidyPrompt.Segment] {
        let systemText = system(dictionary: dictionary)
        let userText = userMessage(selectedText: selectedText, instruction: instruction)
        switch model {
        case .custom:
            let suffix = template?.contains("<think>") == true ? "<think>\n\n</think>\n\n" : ""
            let marker = "\u{E000}rewrite_user\u{E000}"
            let rendered = template.flatMap { TidyPrompt.applyChatTemplate($0, system: systemText, user: marker) }
                ?? TidyPrompt.chatML(system: systemText, user: marker)
            guard let range = rendered.range(of: marker) else {
                return TidyPrompt.chatMLSegments(system: systemText, user: userText, suffix: suffix)
            }
            return [
                TidyPrompt.Segment(text: String(rendered[..<range.lowerBound]), parseSpecial: true),
                TidyPrompt.Segment(text: userText, parseSpecial: false),
                TidyPrompt.Segment(text: String(rendered[range.upperBound...]) + suffix, parseSpecial: true),
            ]
        default:
            return TidyPrompt.chatMLSegments(system: systemText, user: userText)
        }
    }

    public static func formatted(
        model: CleanupModel = .custom,
        selectedText: String,
        instruction: String,
        dictionary: [DictionaryEntry],
        template: String? = nil
    ) -> String {
        TidyPrompt.joined(segments(model: model, selectedText: selectedText, instruction: instruction, dictionary: dictionary, template: template))
    }

    /// Strips any leading reasoning block, outer whitespace, and trailing spaces per line
    /// while preserving indentation and multi-paragraph structure.
    public static func cleaningOutput(_ text: String) -> String {
        TidyPrompt.strippingThinking(text)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line in
                var slice = line
                while let last = slice.last, last == " " || last == "\t" {
                    slice = slice.dropLast()
                }
                return String(slice)
            }
            .joined(separator: "\n")
    }
}

#if canImport(llama)
extension LlamaRuntime {
    func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry], cancelFlag: CancelFlag) throws -> String {
        guard cleanupModel.supportsVoiceRewrite else {
            throw VoiceRewriteModelResolver.unavailableError
        }
        guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationError(.noSelectedText, "Select some text before running Voice Rewrite.")
        }
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return selectedText
        }
        guard let model else { throw CoreError.message("Rewrite model is not prepared.") }
        let vocab = llama_model_get_vocab(model)!
        let template = llama_model_chat_template(model, nil).map { String(cString: $0) }
        let maxDictOverhead = VoiceRewritePrompt.Limits.maxPromptTokens - VoiceRewritePrompt.Limits.minContentTokens
        let activeDictionary = TidyPrompt.fittingDictionary(dictionary, maxOverhead: maxDictOverhead) { entries in
            tokenize(
                VoiceRewritePrompt.segments(model: cleanupModel, selectedText: "", instruction: "", dictionary: entries, template: template),
                vocab: vocab
            ).count
        }
        let segments = VoiceRewritePrompt.segments(
            model: cleanupModel,
            selectedText: selectedText,
            instruction: instruction,
            dictionary: activeDictionary,
            template: template
        )
        let split = TidyPrompt.splitPrefix(segments)
        let prefixTokens = tokenize(split.prefix, vocab: vocab, isStart: true)
        let suffixTokens = tokenize(split.suffix, vocab: vocab, isStart: prefixTokens.isEmpty)
        let tokens = prefixTokens + suffixTokens
        guard tokens.count <= VoiceRewritePrompt.Limits.maxPromptTokens else {
            throw DictationError(.other, "Selected text is too long to rewrite at once. Try selecting a shorter passage.")
        }
        let budget = VoiceRewritePrompt.Limits.outputBudget(promptTokens: tokens.count)
        DiagnosticLog.log(.cleanup, "voice rewrite · model \(cleanupModel.shortName) · \(tokens.count) prompt tokens · budget \(budget) · selection \(selectedText.count) chars")
        let raw = try generate(
            tokens,
            prefixCount: prefixTokens.count,
            model: model,
            vocab: vocab,
            cancelFlag: cancelFlag,
            maxOutputTokens: budget,
            stripThinking: true
        )
        let output = VoiceRewritePrompt.cleaningOutput(raw)
        guard !output.isEmpty else { throw CoreError.message("\(cleanupModel.shortName) returned empty output.") }
        return output
    }
}

extension LlamaTidier: TextRewriting {
    public func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry]) async throws -> String {
        try await runOnWorker { runtime, flag in
            try runtime.rewrite(selectedText, instruction: instruction, dictionary: dictionary, cancelFlag: flag)
        }
    }
}
#endif
