import Foundation
import FluidAudio

/// How Cohere Transcribe 2.0 models format speech during transcription.
public enum SpeechTranscriptMode: String, CaseIterable, Identifiable, Sendable {
    /// Keeps filler words, false starts and repetitions as spoken.
    case verbatim
    /// Drops filler words and repetitions directly during transcription.
    case clean
    public var id: String { rawValue }
    var cohereMode: CohereAsrConfig.TranscriptMode {
        switch self {
        case .verbatim: .verbatim
        case .clean: .clean
        }
    }
}

/// Language selection for speech models that support a language hint; `.auto` lets the model detect it.
public enum SpeechLanguage: String, CaseIterable, Identifiable, Sendable {
    case auto
    case english = "en"
    case french = "fr"
    case german = "de"
    case spanish = "es"
    case italian = "it"
    case portuguese = "pt"
    case dutch = "nl"
    case polish = "pl"
    case greek = "el"
    case arabic = "ar"
    case japanese = "ja"
    case chinese = "zh"
    case korean = "ko"
    case vietnamese = "vi"
    public var id: String { rawValue }
    var cohereLanguage: CohereAsrConfig.Language? {
        self == .auto ? nil : CohereAsrConfig.Language(rawValue: rawValue)
    }
    /// English fallback name; the UI localises non-auto codes through Foundation's `Locale`.
    public var englishName: String {
        switch self {
        case .auto: "Automatic"
        default: cohereLanguage?.englishName ?? rawValue
        }
    }
}

/// Speech-recognition models Corvanib can run through FluidAudio (Parakeet TDT and Cohere Transcribe 2.0).
public enum SpeechModel: String, CaseIterable, Identifiable, Sendable {
    case parakeetV3, parakeetV2
    /// moondream's post-training of v3: same architecture and languages, more accurate.
    case parakeetUltra
    /// Cohere Transcribe 2.0 Nano (450M, INT8 encoder + FP16 decoder): 14 languages, auto-detect, clean/verbatim modes.
    case cohereTranscribe2Nano
    /// Cohere Transcribe 2.0 (2B, FP16): 14 languages, auto-detect, clean/verbatim modes.
    case cohereTranscribe2
    public var id: String { rawValue }
    var asrVersion: AsrModelVersion? {
        switch self {
        case .parakeetV3: .v3
        case .parakeetV2: .v2
        case .parakeetUltra: .ultra
        case .cohereTranscribe2Nano, .cohereTranscribe2: nil
        }
    }
    var cohereModel: CohereAsrConfig.Model? {
        switch self {
        case .cohereTranscribe2Nano: .transcribe2Nano
        case .cohereTranscribe2: .transcribe2
        case .parakeetV3, .parakeetV2, .parakeetUltra: nil
        }
    }
    /// True for Cohere Transcribe 2.0 checkpoints, which support clean/verbatim transcript modes and language selection.
    public var isCohere: Bool { cohereModel != nil }
    public var supportsTranscriptModes: Bool { cohereModel?.supportsTranscriptModes ?? false }
    public var supportsLanguageSelection: Bool { cohereModel != nil }
    public var shortName: String {
        switch self {
        case .parakeetV3: "Parakeet v3"
        case .parakeetV2: "Parakeet v2"
        case .parakeetUltra: "Parakeet Ultra"
        case .cohereTranscribe2Nano: "Cohere 2.0 Nano"
        case .cohereTranscribe2: "Cohere 2.0"
        }
    }
    public var displayName: String {
        switch self {
        case .parakeetV3: "Parakeet TDT 0.6B v3"
        case .parakeetV2: "Parakeet TDT 0.6B v2"
        case .parakeetUltra: "Parakeet Ultra"
        case .cohereTranscribe2Nano: "Cohere Transcribe 2.0 Nano"
        case .cohereTranscribe2: "Cohere Transcribe 2.0"
        }
    }
    public var detail: String {
        switch self {
        case .parakeetV3: "NVIDIA · 25 European languages"
        case .parakeetV2: "NVIDIA · English only"
        case .parakeetUltra: "moondream · post-trained v3 · 25 languages"
        case .cohereTranscribe2Nano: "Cohere · 450M · 14 languages · fast · clean or verbatim"
        case .cohereTranscribe2: "Cohere · 2B · 14 languages · FP16 · clean or verbatim"
        }
    }
    public var approximateBytes: Int64 {
        switch self {
        case .parakeetV3, .parakeetV2: 461_000_000
        case .parakeetUltra: 630_000_000
        case .cohereTranscribe2Nano: 505_000_000
        case .cohereTranscribe2: 3_990_000_000
        }
    }
    public var directory: URL {
        if let asrVersion { return AsrModels.defaultCacheDirectory(for: asrVersion) }
        if let cohereModel { return MLModelConfigurationUtils.defaultModelsDirectory(for: cohereModel.repo) }
        return ModelStorage.speechFolder
    }
    public var isInstalled: Bool {
        if let asrVersion { return AsrModels.modelsExist(at: directory, version: asrVersion) }
        guard cohereModel != nil else { return false }
        let fm = FileManager.default
        return ModelNames.CohereTranscribe.requiredModels.allSatisfy { name in
            fm.fileExists(atPath: directory.appendingPathComponent(name).path)
        }
    }
    public var installedBytes: Int64 { ModelStorage.bytes(at: directory) }
    /// Whether this speech model is supported on the current OS (4 GB FP16 Cohere Transcribe 2.0 is macOS-only).
    public var isSupportedOnCurrentPlatform: Bool {
        #if os(macOS)
        return true
        #else
        switch self {
        case .parakeetV3, .parakeetV2, .parakeetUltra, .cohereTranscribe2Nano:
            return true
        case .cohereTranscribe2:
            return false
        }
        #endif
    }
}

/// Size options for Corvanib Clean Tagger (Core ML encoder sequence tagger).
public enum CleanupTaggerSize: String, CaseIterable, Identifiable, Sendable {
    /// 68M encoder (INT8 Core ML, ~64 MB): highest tagger accuracy, ~8–11 ms on CPU.
    case m68
    /// 32M encoder (INT8 Core ML, ~31 MB): smallest and fastest, ~3–6 ms on CPU.
    case m32
    public var id: String { rawValue }
    public var model: CleanupModel { self == .m68 ? .corvanibTagger68M : .corvanibTagger32M }
    public var label: String { self == .m68 ? "68M" : "32M" }
}

/// Quantisation options for Corvanib Clean 1.7B.
public enum CleanupQuantization: String, CaseIterable, Identifiable, Sendable {
    /// 8-bit quantisation (Q8_0): highest accuracy, matching full-precision quality.
    case q8
    /// 4-bit quantisation (Q4_K_M): smaller download and lower memory use for memory-constrained Macs.
    case q4
    public var id: String { rawValue }
    public var model: CleanupModel { self == .q8 ? .corvanibClean1_7B : .corvanibClean1_7BQ4 }
    public var label: String { self == .q8 ? "Q8" : "Q4" }
}

/// Clean-up models Corvanib can run: Core ML sequence taggers (68M / 32M) and GGUF LLMs through llama.cpp.
public enum CleanupModel: String, CaseIterable, Identifiable, Sendable {
    /// Corvanib's 68M INT8 Core ML sequence tagger (Ettin-68M / ModernBERT + Action CRF + ITN + safety vetoes).
    case corvanibTagger68M
    /// Corvanib's 32M INT8 Core ML sequence tagger (Ettin-32M / ModernBERT + Action CRF + ITN + safety vetoes).
    case corvanibTagger32M
    /// Corvanib's 1.7B LoRA fine-tune of LFM3-1.7B-Base in Q8_0 (highest accuracy).
    case corvanibClean1_7B
    /// Compact Q4_K_M quantisation of Corvanib Clean 1.7B for memory-constrained Macs.
    case corvanibClean1_7BQ4
    /// Archived: Corvanib's v2 LoRA fine-tune of LFM2.5-350M-Base, trained on one fixed prompt.
    case corvanibCleanV2
    /// Archived: Corvanib's original LoRA fine-tune of LFM2.5-350M, trained on one fixed prompt.
    case corvanibClean
    /// A GGUF the user picked from Hugging Face, run with their own system prompt (see `CustomCleanupModel`).
    case custom
    public var id: String { rawValue }

    /// Decodes both current `corvanib*` raw values and pre-rename `murmurClean*` values saved in UserDefaults.
    public init?(storedRawValue: String) {
        if let direct = CleanupModel(rawValue: storedRawValue) {
            self = direct
            return
        }
        switch storedRawValue {
        case "murmurCleanV2": self = .corvanibCleanV2
        case "murmurClean1_7B": self = .corvanibClean1_7B
        case "murmurClean1_7BQ4": self = .corvanibClean1_7BQ4
        case "murmurClean": self = .corvanibClean
        default: return nil
        }
    }

    /// The models Corvanib ships a download for; `custom` is configured by the user.
    public static var builtIn: [CleanupModel] { [.corvanibTagger68M, .corvanibTagger32M, .corvanibClean1_7B, .corvanibClean1_7BQ4, .corvanibCleanV2, .corvanibClean] }
    /// Earlier built-in models kept available under Settings › Models › Archived models.
    public static var archived: [CleanupModel] { [.corvanibCleanV2, .corvanibClean] }
    private var customModel: CustomCleanupModel? { CustomCleanupModel.stored }
    /// True for earlier 350M models shown under Archived models.
    public var isArchived: Bool { self == .corvanibCleanV2 || self == .corvanibClean }
    /// True for either size of the Core ML sequence tagger.
    public var isTagger: Bool { self == .corvanibTagger68M || self == .corvanibTagger32M }
    /// True only for general instruction-following GGUF models. Built-in Corvanib Clean models
    /// (both Core ML taggers and fine-tuned base LLMs) are single-task dictation cleaners and cannot follow rewrite instructions.
    public var supportsVoiceRewrite: Bool {
        #if canImport(llama)
        return self == .custom
        #else
        return false
        #endif
    }
    /// Whether this clean-up model can run on the current OS (GGUF models via llama.cpp are macOS-only; Core ML taggers run on macOS and iOS).
    public var isSupportedOnCurrentPlatform: Bool {
        #if canImport(llama)
        return true
        #else
        return isTagger
        #endif
    }
    /// The tagger size variant if this is a tagger model, else nil.
    public var taggerSize: CleanupTaggerSize? {
        switch self {
        case .corvanibTagger68M: .m68
        case .corvanibTagger32M: .m32
        default: nil
        }
    }
    /// True for either quantisation of Corvanib Clean 1.7B.
    public var is1_7B: Bool { self == .corvanibClean1_7B || self == .corvanibClean1_7BQ4 }
    /// The quantisation variant if this is a 1.7B model, else nil.
    public var quantization: CleanupQuantization? {
        switch self {
        case .corvanibClean1_7B: .q8
        case .corvanibClean1_7BQ4: .q4
        default: nil
        }
    }
    /// Creates the runtime tidier matching this model (Core ML `TaggerTidier` or `LlamaTidier`).
    public func makeTidier() -> any TextTidying {
        if isTagger {
            return TaggerTidier(model: self)
        }
        #if canImport(llama)
        return LlamaTidier(model: self)
        #else
        return UnavailableTidier(model: self)
        #endif
    }
    public var displayName: String {
        switch self {
        case .corvanibTagger68M: "Corvanib Clean Tagger (68M)"
        case .corvanibTagger32M: "Corvanib Clean Tagger (32M)"
        case .corvanibClean1_7B: "Corvanib Clean 1.7B (Q8)"
        case .corvanibClean1_7BQ4: "Corvanib Clean 1.7B (Q4)"
        case .corvanibCleanV2: "Corvanib Clean 350M v2"
        case .corvanibClean: "Corvanib Clean 350M v1"
        case .custom: customModel?.displayName ?? "Custom model"
        }
    }
    public var shortName: String {
        switch self {
        case .corvanibTagger68M: "Clean Tagger (68M)"
        case .corvanibTagger32M: "Clean Tagger (32M)"
        case .corvanibClean1_7B: "Corvanib Clean 1.7B (Q8)"
        case .corvanibClean1_7BQ4: "Corvanib Clean 1.7B (Q4)"
        case .corvanibCleanV2: "Corvanib Clean v2"
        case .corvanibClean: "Corvanib Clean v1"
        case .custom: "Custom"
        }
    }
    public var detail: String {
        switch self {
        case .corvanibTagger68M: "Bonus Objective · fast, cannot hallucinate · English"
        case .corvanibTagger32M: "Bonus Objective · smallest and fastest, cannot hallucinate · English"
        case .corvanibClean1_7B: "Bonus Objective · highest accuracy, best on longer passages · English"
        case .corvanibClean1_7BQ4: "Bonus Objective · higher accuracy on longer passages, lighter on memory · English"
        case .corvanibCleanV2: "Bonus Objective · earlier model (v2) · English"
        case .corvanibClean: "Bonus Objective · earlier model (v1) · English"
        case .custom: customModel.map { "\($0.repo) · \($0.fileName)" } ?? "Any GGUF model from Hugging Face"
        }
    }
    public var summary: String {
        switch self {
        case .corvanibTagger68M: "Fast, lightweight clean-up that strips fillers and self-corrections without making up words. English only."
        case .corvanibTagger32M: "Smallest, fastest clean-up that strips fillers and self-corrections without making up words. English only."
        case .corvanibClean1_7B: "Higher accuracy on longer passages, though larger and slightly slower. English only."
        case .corvanibClean1_7BQ4: "Higher accuracy on longer passages, with lower memory use than Q8. English only."
        case .corvanibCleanV2: "Earlier 350M clean-up model. English only."
        case .corvanibClean: "Original 350M clean-up model. English only."
        case .custom: "Your own model and prompt. Quality and languages depend on the model you choose."
        }
    }
    /// True for Bonus Objective's English-only built-in clean-up models.
    public var isEnglishOnly: Bool { self != .custom }
    /// None of the current models use `CleanupLevel`: built-in models run their trained behaviour
    /// and a custom model runs the prompt the user wrote.
    public var supportsLevels: Bool { false }
    public var fileName: String {
        switch self {
        case .corvanibTagger68M: "corvanib-clean-tagger-68m"
        case .corvanibTagger32M: "corvanib-clean-tagger-32m"
        case .corvanibClean1_7B: "corvanib-clean-1.7b-q8_0.gguf"
        case .corvanibClean1_7BQ4: "corvanib-clean-1.7b-q4_k_m.gguf"
        case .corvanibCleanV2: "corvanib-clean-v2-q8_0.gguf"
        case .corvanibClean: "corvanib-clean-q8_0.gguf"
        case .custom: customModel?.fileName ?? "custom.gguf"
        }
    }
    /// Pre-rename local filename, checked as a fallback if a model file could not be renamed during migration.
    public var legacyFileName: String? {
        switch self {
        case .corvanibTagger68M, .corvanibTagger32M: nil
        case .corvanibClean1_7B: "murmur-clean-1.7b-q8_0.gguf"
        case .corvanibClean1_7BQ4: "murmur-clean-1.7b-q4_k_m.gguf"
        case .corvanibCleanV2: "murmur-clean-v2-q8_0.gguf"
        case .corvanibClean: "murmur-clean-q8_0.gguf"
        case .custom: nil
        }
    }
    /// The Hugging Face commit the built-in file is pinned to, so a repo update cannot silently change what Corvanib
    /// downloads. A custom model follows `main`, because the user picked the file themselves.
    public var revision: String? {
        switch self {
        case .corvanibTagger68M, .corvanibTagger32M: "90ac93374c2396e9c62ca12958cb3479f3000963"
        case .corvanibClean1_7B, .corvanibClean1_7BQ4: "9ba8b79b0877646bd3a63167e0b08f35c29f18b6"
        case .corvanibCleanV2: "22196afad0b28f3dd102b321bd3a039c0a0b5bd1"
        case .corvanibClean: "bad305e9d2373f706e048e250b75f7fb471692fb"
        case .custom: nil
        }
    }
    /// SHA-256 of the pinned file, checked after download. nil for a custom model, whose file Corvanib cannot vouch for.
    public var sha256: String? {
        switch self {
        case .corvanibTagger68M: "51bac6fcbd042d2994b2cfdf23548ad7a603db1931c9ab7471eb3d4bf4a6e811"
        case .corvanibTagger32M: "a8d8a6bcc6a816fae744103c1dbbd09deb82e3bcc4fb636a48764c294c76a0d6"
        case .corvanibClean1_7B: "ff82fdc1e79cc7bc301a6feb549a4c3e4e3a42f11ea31ce198727fc8ecda7ea8"
        case .corvanibClean1_7BQ4: "8e024194658b26ac194f170096de3b0a96571d386f30593388629b5e9ec024f7"
        case .corvanibCleanV2: "5ff84f9a633f84c867026f0e50161cccb96166a0dabcf125f236692ad4609a06"
        case .corvanibClean: "5254afa6842453930b7e9be384399d3ffc85d289b77b8b08a8ab2ed8d3943fd9"
        case .custom: nil
        }
    }
    public var downloadURL: URL {
        switch self {
        case .corvanibTagger68M: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-tagger/resolve/\(revision ?? "main")/corvanib-clean-tagger-68m-int8.zip")!
        case .corvanibTagger32M: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-tagger/resolve/\(revision ?? "main")/corvanib-clean-tagger-32m-int8.zip")!
        case .corvanibClean1_7B: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-1.7b/resolve/\(revision ?? "main")/murmur-clean-1.7b-q8_0.gguf")!
        case .corvanibClean1_7BQ4: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-1.7b/resolve/\(revision ?? "main")/murmur-clean-1.7b-q4_k_m.gguf")!
        case .corvanibCleanV2: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-350m-v2/resolve/\(revision ?? "main")/murmur-clean-q8_0.gguf")!
        case .corvanibClean: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-350m/resolve/\(revision ?? "main")/murmur-clean-q8_0.gguf")!
        case .custom: customModel?.downloadURL ?? URL(string: "https://huggingface.co")!
        }
    }
    /// The exact size of the pinned archive/file, used for download progress before the server answers.
    public var approximateBytes: Int64 {
        switch self {
        case .corvanibTagger68M: 63_558_056
        case .corvanibTagger32M: 30_518_300
        case .corvanibClean1_7B: 1_846_225_792
        case .corvanibClean1_7BQ4: 1_099_615_104
        case .corvanibCleanV2: 379_214_912
        case .corvanibClean: 379_220_000
        case .custom: customModel?.sizeBytes ?? 0
        }
    }
    public var url: URL {
        if self == .custom {
            return customModel?.localURL ?? ModelStorage.tidyFolder.appendingPathComponent("custom/none.gguf")
        }
        let primary = ModelStorage.tidyFolder.appendingPathComponent(fileName)
        if !FileManager.default.fileExists(atPath: primary.path), let legacyFileName {
            let legacy = ModelStorage.tidyFolder.appendingPathComponent(legacyFileName)
            if FileManager.default.fileExists(atPath: legacy.path) { return legacy }
        }
        return primary
    }
    public var isInstalled: Bool {
        let fm = FileManager.default
        if isTagger {
            return fm.fileExists(atPath: url.appendingPathComponent("runtime.json").path)
                && fm.fileExists(atPath: url.appendingPathComponent("tokenizer.json").path)
        }
        return fm.fileExists(atPath: url.path)
    }
    public var installedBytes: Int64 { ModelStorage.bytes(at: url) }
    public var licenceURL: URL {
        switch self {
        case .corvanibTagger68M, .corvanibTagger32M: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-tagger/blob/main/LICENSE")!
        case .corvanibClean1_7B, .corvanibClean1_7BQ4: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-1.7b/blob/main/LICENSE")!
        case .corvanibCleanV2: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-350m-v2/blob/main/LICENSE")!
        case .corvanibClean: URL(string: "https://huggingface.co/bonusobjective/corvanib-clean-350m/blob/main/LICENSE")!
        case .custom: customModel?.repoURL ?? URL(string: "https://huggingface.co")!
        }
    }
}

/// How much the LFM3 clean-up pass is allowed to change (Corvanib Clean ignores it).
public enum CleanupLevel: String, CaseIterable, Identifiable, Sendable {
    case light, balanced, strict
    public var id: String { rawValue }
    public var displayName: String { rawValue.capitalized }
    public var summary: String {
        switch self {
        case .light: "Light fixes punctuation and capitals only. Every word you said stays."
        case .balanced: "Balanced fixes punctuation and fillers, but never rewords."
        case .strict: "Strict also drops repeats and resolves corrections, and tightens run-ons."
        }
    }
}

/// Speaker diarization models Corvanib runs through FluidAudio (NVIDIA Nemotron 3 Diarization).
public enum DiarizationModel: String, CaseIterable, Identifiable, Sendable {
    /// 2.88 s latency streaming preset: recommended default for live Murder Mode speaker attribution.
    case nemotron3Fast32
    /// 10.56 s latency streaming preset: highest speaker counting accuracy among monolithic presets.
    case nemotron3Fast128
    /// Compact INT8 split-graph preset (~95 MB, 100% ANE, 10.56 s latency).
    case nemotron3Compact128

    public static let `default`: DiarizationModel = .nemotron3Fast32
    public var id: String { rawValue }

    public var nemotronConfig: Nemotron3Config {
        switch self {
        case .nemotron3Fast32: .fast32
        case .nemotron3Fast128: .fast128
        case .nemotron3Compact128:
            Nemotron3Config.preset(named: "c128-split-w8a8")
                ?? Nemotron3Config(
                    chunkLen: 128, chunkRightContext: 4, fifoLen: 40, spkcacheUpdatePeriod: 40,
                    modelFileName: "Nemotron3Diarizer_c128_split_w8a8.mlmodelc", splitGraph: true)
        }
    }

    public var displayName: String {
        switch self {
        case .nemotron3Fast32: "Nemotron 3 Diarization (fast32)"
        case .nemotron3Fast128: "Nemotron 3 Diarization (fast128)"
        case .nemotron3Compact128: "Nemotron 3 Diarization Compact (c128)"
        }
    }

    public var shortName: String {
        switch self {
        case .nemotron3Fast32: "Nemotron 3 (fast32)"
        case .nemotron3Fast128: "Nemotron 3 (fast128)"
        case .nemotron3Compact128: "Nemotron 3 (c128-w8a8)"
        }
    }

    public var detail: String {
        switch self {
        case .nemotron3Fast32: "NVIDIA · ~3 s latency · live speaker attribution"
        case .nemotron3Fast128: "NVIDIA · ~10.6 s latency · highest speaker accuracy"
        case .nemotron3Compact128: "NVIDIA · ~10.6 s latency · INT8 compact · ANE"
        }
    }

    public var approximateBytes: Int64 {
        switch self {
        case .nemotron3Fast32: 190_000_000
        case .nemotron3Fast128: 190_000_000
        case .nemotron3Compact128: 95_000_000
        }
    }

    public var licenceURL: URL {
        URL(string: "https://huggingface.co/FluidInference/nemotron-3-diarization-coreml")!
    }

    /// Root FluidAudio repository directory containing shared `.bin` assets and preset bundles.
    public var directory: URL { ModelStorage.diarizationFolder }

    /// Path to this preset's compiled `.mlmodelc` bundle inside `directory`.
    public var bundleURL: URL { bundleURL(in: directory) }

    public func bundleURL(in root: URL) -> URL {
        let config = nemotronConfig
        return root
            .appendingPathComponent(config.hubSubdirectory, isDirectory: true)
            .appendingPathComponent(config.modelFileName, isDirectory: true)
    }

    public var isInstalled: Bool { isInstalled(in: directory) }

    /// Matches FluidAudio's `Nemotron3Models.loadFromHuggingFace` completeness and version checks.
    public func isInstalled(in root: URL) -> Bool {
        let fm = FileManager.default
        let config = nemotronConfig
        let bundle = bundleURL(in: root)
        guard fm.fileExists(atPath: bundle.appendingPathComponent("coremldata.bin").path) else { return false }
        guard fm.fileExists(atPath: root.appendingPathComponent(ModelNames.Nemotron3.silenceEmbeddingFile).path) else { return false }
        if config.splitGraph {
            guard fm.fileExists(atPath: root.appendingPathComponent(ModelNames.Nemotron3.preEncodeProjectionFile).path) else { return false }
        }
        let versionURL = root.appendingPathComponent(ModelNames.Nemotron3.weightsVersionFile)
        guard let cached = try? String(contentsOf: versionURL, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines),
            cached == ModelNames.Nemotron3.weightsVersion else { return false }
        return true
    }

    public var installedBytes: Int64 { installedBytes(in: directory) }

    public func installedBytes(in root: URL) -> Int64 {
        ModelStorage.bytes(at: bundleURL(in: root))
    }
}

public enum ModelStorage {
    public static var tidyFolder: URL { AppStorage.shared.modelsDirectory }
    /// Parent folder FluidAudio keeps its speech models in.
    public static var speechFolder: URL { MLModelConfigurationUtils.defaultModelsDirectory() }
    /// FluidAudio cache folder holding Nemotron 3 diarization bundles and shared root assets.
    public static var diarizationFolder: URL { MLModelConfigurationUtils.defaultModelsDirectory(for: .nemotron3Diarization) }

    public static func bytes(at url: URL) -> Int64 {
        let keys: [URLResourceKey] = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let enumerator = FileManager.default.enumerator(at: url, includingPropertiesForKeys: keys) else {
            return (try? url.resourceValues(forKeys: Set(keys)).totalFileAllocatedSize).flatMap { Int64($0) } ?? 0
        }
        var total: Int64 = 0
        for case let file as URL in enumerator {
            let values = try? file.resourceValues(forKeys: Set(keys))
            if values?.isRegularFile == true { total += Int64(values?.totalFileAllocatedSize ?? 0) }
        }
        return total
    }

    public static var totalBytesUsed: Int64 {
        SpeechModel.allCases.reduce(0) { $0 + $1.installedBytes } + bytes(at: diarizationFolder) + bytes(at: tidyFolder)
    }

    public static func remove(_ model: DiarizationModel, in root: URL = diarizationFolder) throws {
        let fm = FileManager.default
        let bundle = model.bundleURL(in: root)
        if fm.fileExists(atPath: bundle.path) { try fm.removeItem(at: bundle) }
        // Prune empty subdirectory levels (`monolithic/v2` -> `monolithic`, or `split`) up to `root`.
        var parent = bundle.deletingLastPathComponent()
        let rootPath = root.standardizedFileURL.path
        while parent.standardizedFileURL.path != rootPath,
              parent.standardizedFileURL.path.hasPrefix(rootPath + "/"),
              let contents = try? fm.contentsOfDirectory(atPath: parent.path), contents.isEmpty {
            try? fm.removeItem(at: parent)
            parent = parent.deletingLastPathComponent()
        }
        // Drop split-only projection asset if no split preset remains, and drop shared root assets if all presets are gone.
        let remaining = DiarizationModel.allCases.filter { fm.fileExists(atPath: $0.bundleURL(in: root).path) }
        if !remaining.contains(where: \.nemotronConfig.splitGraph) {
            let proj = root.appendingPathComponent(ModelNames.Nemotron3.preEncodeProjectionFile)
            if fm.fileExists(atPath: proj.path) { try? fm.removeItem(at: proj) }
        }
        if remaining.isEmpty {
            for asset in [ModelNames.Nemotron3.silenceEmbeddingFile, ModelNames.Nemotron3.weightsVersionFile] {
                let path = root.appendingPathComponent(asset)
                if fm.fileExists(atPath: path.path) { try? fm.removeItem(at: path) }
            }
            if let contents = try? fm.contentsOfDirectory(atPath: root.path), contents.isEmpty {
                try? fm.removeItem(at: root)
            }
        }
    }

    public static func remove(_ model: SpeechModel) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: model.directory.path) { try fm.removeItem(at: model.directory) }
        // Cohere checkpoints live one level deeper (e.g. `cohere-transcribe-2.0-nano/q8`); prune the parent if now empty.
        let parent = model.directory.deletingLastPathComponent()
        if parent.standardizedFileURL != speechFolder.standardizedFileURL,
           let contents = try? fm.contentsOfDirectory(atPath: parent.path), contents.isEmpty {
            try? fm.removeItem(at: parent)
        }
    }

    public static func remove(_ model: CleanupModel) throws {
        var candidates = [model.url]
        if model != .custom {
            candidates.append(tidyFolder.appendingPathComponent(model.fileName))
            if model.isTagger {
                candidates.append(tidyFolder.appendingPathComponent(model.fileName + ".zip"))
            }
            if let legacy = model.legacyFileName { candidates.append(tidyFolder.appendingPathComponent(legacy)) }
        }
        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate.path).inserted {
            if FileManager.default.fileExists(atPath: candidate.path) { try FileManager.default.removeItem(at: candidate) }
            let part = ModelDownloader.partURL(for: candidate)
            if FileManager.default.fileExists(atPath: part.path) { try FileManager.default.removeItem(at: part) }
            let etag = ModelDownloader.etagURL(for: part)
            if FileManager.default.fileExists(atPath: etag.path) { try FileManager.default.removeItem(at: etag) }
        }
        removeStalePartials()
    }

    /// Deletes `.part` files left by downloads that were abandoned more than `age` ago, so a cancelled download does
    /// not sit in Application Support forever. A recent one is kept, because it is what the next attempt resumes from.
    @discardableResult
    public static func removeStalePartials(olderThan age: TimeInterval = 7 * 24 * 60 * 60, in folder: URL = tidyFolder) -> Int {
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return 0 }
        let cutoff = Date().addingTimeInterval(-age)
        var removed = 0
        for case let file as URL in files where file.pathExtension == "part" {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let modified = values.contentModificationDate, modified < cutoff else { continue }
            if (try? FileManager.default.removeItem(at: file)) != nil { removed += 1 }
        }
        return removed
    }
}
