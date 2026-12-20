import Foundation
import NaturalLanguage

/// A language inferred from a transcript or supplied explicitly via `SpeechLanguage`.
public struct DetectedLanguage: Equatable, Sendable {
    /// BCP-47 / ISO 639 language code (for example `"en"`, `"fr"`, `"ja"`, `"zh-Hans"`).
    public let code: String
    /// Detection confidence in `0...1` (`1.0` when supplied explicitly via `SpeechLanguage`).
    public let confidence: Double
    /// True when the language came from an explicit `SpeechLanguage` preference rather than text detection.
    public let isExplicit: Bool

    public init(code: String, confidence: Double, isExplicit: Bool = false) {
        self.code = code
        self.confidence = min(1, max(0, confidence))
        self.isExplicit = isExplicit
    }

    public var isEnglish: Bool {
        let lower = code.lowercased()
        return lower == "en" || lower.hasPrefix("en-") || lower.hasPrefix("en_")
    }

    /// English display name (for example `"French"`); UI layers can localize using `Locale.current`.
    public var englishName: String {
        if code == "und" { return "Non-English" }
        if let name = Locale(identifier: "en").localizedString(forLanguageCode: code), !name.isEmpty {
            return name.prefix(1).uppercased() + name.dropFirst()
        }
        return code.uppercased()
    }
}

/// The clean-up routing decision made for a single dictation when clean-up is enabled.
public enum LanguageRoutingOutcome: Equatable, Sendable {
    /// Run the active clean-up model as normal.
    case usePrimary(CleanupModel)
    /// Route a non-English dictation to the user's installed custom multilingual GGUF fallback.
    case routeToCustomFallback(detectedLanguage: DetectedLanguage)
    /// Skip the English-only clean-up model so non-English text is not mangled; raw + dictionary was kept.
    case skippedNonEnglish(detectedLanguage: DetectedLanguage, activeModel: CleanupModel)
    /// Cohere Transcribe 2.0's built-in clean mode handled clean-up for this non-English dictation.
    case handledByCohereCleanMode(detectedLanguage: DetectedLanguage, speechModel: SpeechModel)

    public var isCohereHandled: Bool {
        if case .handledByCohereCleanMode = self { return true }
        return false
    }

    /// The detected non-English language when routing diverted away from the English-only primary model.
    public var detectedNonEnglishLanguage: DetectedLanguage? {
        switch self {
        case .usePrimary: nil
        case .routeToCustomFallback(let lang): lang
        case .skippedNonEnglish(let lang, _): lang
        case .handledByCohereCleanMode(let lang, _): lang
        }
    }

    /// Clean, non-error reason shown when the primary English-only tidier was skipped.
    public var skippedReason: String? {
        switch self {
        case .usePrimary, .routeToCustomFallback:
            return nil
        case .skippedNonEnglish(let lang, let model):
            return "\(lang.englishName) detected — skipped English-only \(model.shortName) (dictionary applied)"
        case .handledByCohereCleanMode(let lang, let speech):
            return "\(lang.englishName) detected — cleaned by \(speech.shortName)"
        }
    }
}

/// Pure, on-device language detection and clean-up routing using Apple's `NaturalLanguage` framework.
public enum LanguageRouter {
    public typealias Detector = @Sendable (String) -> [(code: String, confidence: Double)]

    /// Thresholds tuned to avoid misclassifying short English phrases while reliably catching non-English dictations.
    public struct Configuration: Equatable, Sendable {
        /// Minimum alphabetic letters required before trusting Latin-script language detection.
        public var minimumLatinLetters: Int
        /// Minimum alphabetic words required before trusting Latin-script language detection.
        public var minimumLatinWords: Int
        /// Minimum non-Latin letters (CJK, Arabic, Cyrillic, Greek, Hangul, etc.) required to classify as non-English.
        public var minimumNonLatinLetters: Int
        /// Fraction of alphabetic letters that must be non-Latin for script-based short-text detection.
        public var minimumNonLatinRatio: Double
        /// Minimum top-language probability from `NLLanguageRecognizer` for Latin-script non-English detection.
        public var minimumConfidence: Double
        /// Maximum English hypothesis probability allowed when classifying Latin-script text as non-English.
        public var maximumEnglishConfidence: Double

        public static let `default` = Configuration(
            minimumLatinLetters: 18,
            minimumLatinWords: 3,
            minimumNonLatinLetters: 3,
            minimumNonLatinRatio: 0.5,
            minimumConfidence: 0.72,
            maximumEnglishConfidence: 0.25
        )

        public init(
            minimumLatinLetters: Int = 18,
            minimumLatinWords: Int = 3,
            minimumNonLatinLetters: Int = 3,
            minimumNonLatinRatio: Double = 0.5,
            minimumConfidence: Double = 0.72,
            maximumEnglishConfidence: Double = 0.25
        ) {
            self.minimumLatinLetters = minimumLatinLetters
            self.minimumLatinWords = minimumLatinWords
            self.minimumNonLatinLetters = minimumNonLatinLetters
            self.minimumNonLatinRatio = minimumNonLatinRatio
            self.minimumConfidence = minimumConfidence
            self.maximumEnglishConfidence = maximumEnglishConfidence
        }
    }

    private static let recognizerLock = NSLock()
    private static let sharedRecognizer = NLLanguageRecognizer()

    /// Runs Apple's on-device `NLLanguageRecognizer` and returns hypotheses sorted by descending confidence.
    public static func naturalLanguageDetect(_ text: String) -> [(code: String, confidence: Double)] {
        let hypotheses: [NLLanguage: Double] = recognizerLock.withLock {
            sharedRecognizer.reset()
            sharedRecognizer.processString(text)
            return sharedRecognizer.languageHypotheses(withMaximum: 5)
        }
        return hypotheses
            .filter { $0.key != .undetermined }
            .map { (code: $0.key.rawValue, confidence: $0.value) }
            .sorted { lhs, rhs in
                if lhs.confidence != rhs.confidence { return lhs.confidence > rhs.confidence }
                return lhs.code < rhs.code
            }
    }

    /// `@Sendable` detector closure backed by `naturalLanguageDetect(_:)`.
    public static let defaultDetector: Detector = { text in
        naturalLanguageDetect(text)
    }

    /// Detects the transcript's language, honoring an explicit `SpeechLanguage` when set.
    /// Returns `nil` when the transcript is too short or ambiguous to classify confidently.
    public static func detectLanguage(
        in text: String,
        explicitLanguage: SpeechLanguage = .auto,
        configuration: Configuration = .default,
        detect: Detector = LanguageRouter.defaultDetector
    ) -> DetectedLanguage? {
        if explicitLanguage != .auto {
            return DetectedLanguage(code: explicitLanguage.rawValue, confidence: 1.0, isExplicit: true)
        }

        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let stats = scriptStats(for: trimmed)
        guard stats.totalLetters > 0 else { return nil }

        // Non-Latin scripts (Japanese, Chinese, Korean, Arabic, Greek, Cyrillic, etc.) are unambiguously non-English
        // even for short utterances.
        let nonLatinRatio = Double(stats.nonLatinLetters) / Double(stats.totalLetters)
        if stats.nonLatinLetters >= configuration.minimumNonLatinLetters && nonLatinRatio >= configuration.minimumNonLatinRatio {
            let hypotheses = detect(trimmed)
            if let bestNonEnglish = hypotheses.first(where: { !isEnglishCode($0.code) }) {
                return DetectedLanguage(code: bestNonEnglish.code, confidence: max(bestNonEnglish.confidence, 0.85), isExplicit: false)
            }
            return DetectedLanguage(code: stats.inferredScriptCode ?? "und", confidence: 0.90, isExplicit: false)
        }

        // For Latin-script text, require enough letters and words so short English phrases aren't misclassified.
        guard stats.totalLetters >= configuration.minimumLatinLetters,
              stats.wordCount >= configuration.minimumLatinWords else {
            return nil
        }

        let hypotheses = detect(trimmed)
        guard let top = hypotheses.first else { return nil }
        if isEnglishCode(top.code) {
            return DetectedLanguage(code: top.code, confidence: top.confidence, isExplicit: false)
        }

        let englishConfidence = hypotheses.first(where: { isEnglishCode($0.code) })?.confidence ?? 0
        guard top.confidence >= configuration.minimumConfidence,
              englishConfidence < configuration.maximumEnglishConfidence else {
            return nil
        }
        return DetectedLanguage(code: top.code, confidence: top.confidence, isExplicit: false)
    }

    /// Chooses the effective Cohere transcript mode for a dictation. When the user explicitly picked a non-English
    /// language on Cohere with language routing enabled and an English-only clean-up model (and no custom fallback),
    /// Cohere's built-in clean mode handles clean-up natively during transcription.
    public static func effectiveCohereTranscriptMode(
        configured: SpeechTranscriptMode,
        speechModel: SpeechModel,
        speechLanguage: SpeechLanguage,
        cleanupEnabled: Bool,
        cleanupModel: CleanupModel,
        autoRouteByLanguage: Bool,
        customFallbackAvailable: Bool
    ) -> SpeechTranscriptMode {
        guard speechModel.supportsTranscriptModes,
              autoRouteByLanguage,
              cleanupEnabled,
              cleanupModel.isEnglishOnly,
              !customFallbackAvailable,
              speechLanguage != .auto,
              speechLanguage != .english else {
            return configured
        }
        return .clean
    }

    /// Decides how clean-up should handle `text` given the active clean-up model, speech configuration, and fallback availability.
    public static func route(
        text: String,
        activeModel: CleanupModel,
        speechModel: SpeechModel = .parakeetV3,
        speechLanguage: SpeechLanguage = .auto,
        cohereTranscriptMode: SpeechTranscriptMode = .verbatim,
        autoRouteByLanguage: Bool = true,
        customFallbackAvailable: Bool = false,
        configuration: Configuration = .default,
        detect: Detector = LanguageRouter.defaultDetector
    ) -> LanguageRoutingOutcome {
        guard autoRouteByLanguage, activeModel.isEnglishOnly else {
            return .usePrimary(activeModel)
        }

        // Only honor `speechLanguage` when the active speech model actually exposes language selection.
        let effectiveExplicit: SpeechLanguage = speechModel.supportsLanguageSelection ? speechLanguage : .auto
        if effectiveExplicit == .english {
            return .usePrimary(activeModel)
        }

        guard let detected = detectLanguage(
            in: text,
            explicitLanguage: effectiveExplicit,
            configuration: configuration,
            detect: detect
        ), !detected.isEnglish else {
            return .usePrimary(activeModel)
        }

        if customFallbackAvailable {
            return .routeToCustomFallback(detectedLanguage: detected)
        }
        if speechModel.supportsTranscriptModes && cohereTranscriptMode == .clean {
            return .handledByCohereCleanMode(detectedLanguage: detected, speechModel: speechModel)
        }
        return .skippedNonEnglish(detectedLanguage: detected, activeModel: activeModel)
    }

    // MARK: - Script analysis

    private struct ScriptStats {
        var totalLetters = 0
        var nonLatinLetters = 0
        var wordCount = 0
        var inferredScriptCode: String?
    }

    private static func isEnglishCode(_ code: String) -> Bool {
        let lower = code.lowercased()
        return lower == "en" || lower.hasPrefix("en-") || lower.hasPrefix("en_")
    }

    private static func isLatinLetter(_ scalar: UnicodeScalar) -> Bool {
        let v = scalar.value
        return (0x0041...0x005A).contains(v)
            || (0x0061...0x007A).contains(v)
            || (0x00C0...0x024F).contains(v)
            || (0x1E00...0x1EFF).contains(v)
    }

    private static func scriptStats(for text: String) -> ScriptStats {
        var stats = ScriptStats()
        var inWord = false
        var kana = 0, hangul = 0, han = 0, arabic = 0, cyrillic = 0, greek = 0

        for scalar in text.unicodeScalars {
            if scalar.properties.isAlphabetic {
                stats.totalLetters += 1
                if !inWord {
                    stats.wordCount += 1
                    inWord = true
                }
                if !isLatinLetter(scalar) {
                    stats.nonLatinLetters += 1
                    let v = scalar.value
                    if (0x3040...0x30FF).contains(v) { kana += 1 }
                    else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) { hangul += 1 }
                    else if (0x4E00...0x9FFF).contains(v) { han += 1 }
                    else if (0x0600...0x06FF).contains(v) { arabic += 1 }
                    else if (0x0400...0x04FF).contains(v) { cyrillic += 1 }
                    else if (0x0370...0x03FF).contains(v) { greek += 1 }
                }
            } else if scalar == "'" || scalar == "\u{2019}" || scalar == "-" || scalar.properties.generalCategory == .nonspacingMark {
                // Keep contractions, hyphenated words and NFD combining marks (e.g. e + U+0301) inside one word.
            } else {
                inWord = false
            }
        }

        if kana > 0 { stats.inferredScriptCode = "ja" }
        else if hangul > 0 { stats.inferredScriptCode = "ko" }
        else if han > 0 { stats.inferredScriptCode = "zh" }
        else if arabic > 0 { stats.inferredScriptCode = "ar" }
        else if cyrillic > 0 { stats.inferredScriptCode = "ru" }
        else if greek > 0 { stats.inferredScriptCode = "el" }

        return stats
    }
}

public extension CleanupModel {
    /// Installed clean-up models available as one-action re-clean targets for a dictation produced by `current`
    /// (`nil` when raw/uncleaned). Ordered so the most useful alternative comes first (for example, 1.7B when
    /// currently using a Core ML Tagger, or Tagger when currently using 1.7B).
    static func installedAlternatives(
        excluding current: CleanupModel?,
        preferredPrimary: CleanupModel? = nil,
        isInstalled: (CleanupModel) -> Bool = { $0.isInstalled },
        hasCustom: () -> Bool = { CustomCleanupModel.stored != nil }
    ) -> [CleanupModel] {
        let baseOrder: [CleanupModel]
        switch current {
        case .corvanibTagger68M, .corvanibTagger32M:
            // When the dictation used the fast tagger, promote the higher-accuracy 1.7B LLM and Custom GGUF first.
            baseOrder = [.corvanibClean1_7B, .corvanibClean1_7BQ4, .custom, .corvanibTagger68M, .corvanibTagger32M, .corvanibCleanV2, .corvanibClean]
        case .corvanibClean1_7B, .corvanibClean1_7BQ4:
            // When the dictation used 1.7B, promote the instant tagger and Custom GGUF first.
            baseOrder = [.corvanibTagger68M, .corvanibTagger32M, .custom, .corvanibClean1_7B, .corvanibClean1_7BQ4, .corvanibCleanV2, .corvanibClean]
        case .custom:
            baseOrder = [.corvanibClean1_7B, .corvanibClean1_7BQ4, .corvanibTagger68M, .corvanibTagger32M, .corvanibCleanV2, .corvanibClean]
        case .corvanibCleanV2, .corvanibClean, nil:
            // For raw/uncleaned or archived entries, put the user's preferred active model first if provided.
            var order: [CleanupModel] = [.corvanibTagger68M, .corvanibClean1_7B, .corvanibClean1_7BQ4, .corvanibTagger32M, .custom, .corvanibCleanV2, .corvanibClean]
            if let preferredPrimary, let index = order.firstIndex(of: preferredPrimary) {
                order.remove(at: index)
                order.insert(preferredPrimary, at: 0)
            }
            baseOrder = order
        }

        return baseOrder.filter { model in
            guard model != current else { return false }
            if model == .custom && !hasCustom() { return false }
            return isInstalled(model)
        }
    }
}
