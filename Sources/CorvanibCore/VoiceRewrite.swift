import Foundation
import llama

/// Local text-rewriting engine that transforms selected text according to a spoken instruction.
public protocol TextRewriting: Sendable {
    func prepare(progress: @escaping @Sendable (Double) -> Void) async throws
    func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry]) async throws -> String
    func unload() async
}

/// Chooses which installed local GGUF language model should power Voice Rewrite.
public enum VoiceRewriteModelResolver {
    /// Fallback preference order when the active clean-up model is a Core ML sequence tagger (or not installed).
    public static let fallbackOrder: [CleanupModel] = [
        .corvanibClean1_7B,
        .corvanibClean1_7BQ4,
        .custom,
        .corvanibCleanV2,
        .corvanibClean,
    ]

    /// Returns the active clean-up model if it is an installed GGUF LLM, otherwise the highest-priority installed
    /// GGUF LLM on disk, or nil when no local language model is installed.
    public static func resolve(
        activeModel: CleanupModel,
        isInstalled: (CleanupModel) -> Bool = { $0.isInstalled }
    ) -> CleanupModel? {
        if !activeModel.isTagger, isInstalled(activeModel) {
            return activeModel
        }
        return fallbackOrder.first { !$0.isTagger && isInstalled($0) }
    }

    public static var unavailableError: DictationError {
        DictationError(
            .rewriteModelUnavailable,
            "Voice Rewrite needs a local language model. Download Corvanib Clean 1.7B or a custom model in Settings › Models."
        )
    }
}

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
    You rewrite selected text according to the user's spoken instruction.
    - Apply the instruction faithfully to the selected text.
    - Preserve meaning, formatting, and tone unless the instruction asks to change them.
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

    /// Segments the rewrite prompt so only chat template scaffolding is parsed as special tokens;
    /// selected text and spoken instructions stay plain text and cannot inject control tokens.
    static func segments(
        model: CleanupModel,
        selectedText: String,
        instruction: String,
        dictionary: [DictionaryEntry],
        template: String? = nil
    ) -> [TidyPrompt.Segment] {
        let systemText = system(dictionary: dictionary)
        let userText = userMessage(selectedText: selectedText, instruction: instruction)
        switch model {
        case .corvanibClean1_7B, .corvanibClean1_7BQ4:
            return [
                TidyPrompt.Segment(text: "<|startoftext|><|im_start|>system\n", parseSpecial: true),
                TidyPrompt.Segment(text: systemText, parseSpecial: false),
                TidyPrompt.Segment(text: "<|im_end|>\n<|im_start|>user\n", parseSpecial: true),
                TidyPrompt.Segment(text: userText, parseSpecial: false),
                TidyPrompt.Segment(text: "<|im_end|>\n<|im_start|>assistant\n", parseSpecial: true),
            ]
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
        case .corvanibCleanV2, .corvanibClean, .corvanibTagger68M, .corvanibTagger32M:
            return TidyPrompt.chatMLSegments(system: systemText, user: userText)
        }
    }

    public static func formatted(
        model: CleanupModel,
        selectedText: String,
        instruction: String,
        dictionary: [DictionaryEntry],
        template: String? = nil
    ) -> String {
        TidyPrompt.joined(segments(model: model, selectedText: selectedText, instruction: instruction, dictionary: dictionary, template: template))
    }

    /// Strips any leading reasoning block and outer whitespace while preserving multi-paragraph structure.
    public static func cleaningOutput(_ text: String) -> String {
        TidyPrompt.strippingThinking(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

extension LlamaRuntime {
    func rewrite(_ selectedText: String, instruction: String, dictionary: [DictionaryEntry], cancelFlag: CancelFlag) throws -> String {
        guard !selectedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw DictationError(.noSelectedText, "Select some text before running Voice Rewrite.")
        }
        guard !instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return selectedText
        }
        guard let model else { throw CoreError.message("Rewrite model is not prepared.") }
        let vocab = llama_model_get_vocab(model)!
        let template = cleanupModel == .custom ? llama_model_chat_template(model, nil).map { String(cString: $0) } : nil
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
