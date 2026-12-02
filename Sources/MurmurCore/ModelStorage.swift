import Foundation
import FluidAudio

/// Speech-recognition models Murmur can run, all Parakeet TDT 0.6B variants managed by FluidAudio.
public enum SpeechModel: String, CaseIterable, Identifiable, Sendable {
    case parakeetV3, parakeetV2
    /// moondream's post-training of v3: same architecture and languages, more accurate.
    case parakeetUltra
    public var id: String { rawValue }
    var asrVersion: AsrModelVersion {
        switch self {
        case .parakeetV3: .v3
        case .parakeetV2: .v2
        case .parakeetUltra: .ultra
        }
    }
    public var shortName: String {
        switch self {
        case .parakeetV3: "Parakeet v3"
        case .parakeetV2: "Parakeet v2"
        case .parakeetUltra: "Parakeet Ultra"
        }
    }
    public var displayName: String {
        switch self {
        case .parakeetV3: "Parakeet TDT 0.6B v3"
        case .parakeetV2: "Parakeet TDT 0.6B v2"
        case .parakeetUltra: "Parakeet Ultra"
        }
    }
    public var detail: String {
        switch self {
        case .parakeetV3: "NVIDIA · 25 European languages"
        case .parakeetV2: "NVIDIA · English only"
        case .parakeetUltra: "moondream · post-trained v3 · 25 languages"
        }
    }
    public var approximateBytes: Int64 { self == .parakeetUltra ? 630_000_000 : 461_000_000 }
    public var directory: URL { AsrModels.defaultCacheDirectory(for: asrVersion) }
    public var isInstalled: Bool { AsrModels.modelsExist(at: directory, version: asrVersion) }
    public var installedBytes: Int64 { ModelStorage.bytes(at: directory) }
}

/// Quantisation options for Murmur Clean 1.7B.
public enum CleanupQuantization: String, CaseIterable, Identifiable, Sendable {
    /// 8-bit quantisation (Q8_0): highest accuracy, matching full-precision quality.
    case q8
    /// 4-bit quantisation (Q4_K_M): smaller download and lower memory use for memory-constrained Macs.
    case q4
    public var id: String { rawValue }
    public var model: CleanupModel { self == .q8 ? .murmurClean1_7B : .murmurClean1_7BQ4 }
    public var label: String { self == .q8 ? "Q8" : "Q4" }
}

/// Clean-up models Murmur can run, all as GGUF files through llama.cpp.
public enum CleanupModel: String, CaseIterable, Identifiable, Sendable {
    /// Murmur's v2 LoRA fine-tune of LFM2.5-350M-Base, trained on one fixed prompt.
    case murmurCleanV2
    /// Murmur's 1.7B LoRA fine-tune of LFM3-1.7B-Base in Q8_0 (highest accuracy).
    case murmurClean1_7B
    /// Compact Q4_K_M quantisation of Murmur Clean 1.7B for memory-constrained Macs.
    case murmurClean1_7BQ4
    /// Murmur's original LoRA fine-tune of LFM2.5-350M, trained on one fixed prompt.
    case murmurClean
    /// A GGUF the user picked from Hugging Face, run with their own system prompt (see `CustomCleanupModel`).
    case custom
    public var id: String { rawValue }
    /// The models Murmur ships a download for; `custom` is configured by the user.
    public static var builtIn: [CleanupModel] { [.murmurCleanV2, .murmurClean1_7B, .murmurClean1_7BQ4, .murmurClean] }
    private var customModel: CustomCleanupModel? { CustomCleanupModel.stored }
    /// True for either quantisation of Murmur Clean 1.7B.
    public var is1_7B: Bool { self == .murmurClean1_7B || self == .murmurClean1_7BQ4 }
    /// The quantisation variant if this is a 1.7B model, else nil.
    public var quantization: CleanupQuantization? {
        switch self {
        case .murmurClean1_7B: .q8
        case .murmurClean1_7BQ4: .q4
        default: nil
        }
    }
    public var displayName: String {
        switch self {
        case .murmurCleanV2: "Murmur Clean 350M v2"
        case .murmurClean1_7B: "Murmur Clean 1.7B (Q8)"
        case .murmurClean1_7BQ4: "Murmur Clean 1.7B (Q4)"
        case .murmurClean: "Murmur Clean 350M v1"
        case .custom: customModel?.displayName ?? "Custom model"
        }
    }
    public var shortName: String {
        switch self {
        case .murmurCleanV2: "Murmur Clean v2"
        case .murmurClean1_7B: "Murmur Clean 1.7B (Q8)"
        case .murmurClean1_7BQ4: "Murmur Clean 1.7B (Q4)"
        case .murmurClean: "Murmur Clean v1"
        case .custom: "Custom"
        }
    }
    public var detail: String {
        switch self {
        case .murmurCleanV2: "Bonus Objective · fast, trained for dictation · English"
        case .murmurClean1_7B: "Bonus Objective · highest accuracy, best on longer passages, slightly slower · English"
        case .murmurClean1_7BQ4: "Bonus Objective · more accurate on longer passages, lighter on memory · English"
        case .murmurClean: "Bonus Objective · earlier version · English"
        case .custom: customModel.map { "\($0.repo) · \($0.fileName)" } ?? "Any GGUF model from Hugging Face"
        }
    }
    public var summary: String {
        switch self {
        case .murmurCleanV2: "Small, fast and trained for dictation; great for everyday use. English only."
        case .murmurClean1_7B: "Considerably more accurate, especially over longer dictations, though larger and slightly slower. Q8 gives full precision and the best accuracy. English only."
        case .murmurClean1_7BQ4: "Considerably more accurate, especially over longer dictations, though larger and slightly slower. Q4 uses less memory for constrained Macs. English only."
        case .murmurClean: "Previous Murmur Clean model. Small, fast and English only."
        case .custom: "Your own model and prompt. Quality and languages depend on the model you choose."
        }
    }
    /// True for Bonus Objective's English-only Murmur Clean fine-tunes.
    public var isEnglishOnly: Bool { self != .custom }
    /// None of the current models use `CleanupLevel`: Murmur Clean always runs the prompt it was trained on
    /// and a custom model runs the prompt the user wrote.
    public var supportsLevels: Bool { false }
    public var fileName: String {
        switch self {
        case .murmurCleanV2: "murmur-clean-v2-q8_0.gguf"
        case .murmurClean1_7B: "murmur-clean-1.7b-q8_0.gguf"
        case .murmurClean1_7BQ4: "murmur-clean-1.7b-q4_k_m.gguf"
        case .murmurClean: "murmur-clean-q8_0.gguf"
        case .custom: customModel?.fileName ?? "custom.gguf"
        }
    }
    /// The Hugging Face commit the built-in file is pinned to, so a repo update cannot silently change what Murmur
    /// downloads. A custom model follows `main`, because the user picked the file themselves.
    public var revision: String? {
        switch self {
        case .murmurCleanV2: "22196afad0b28f3dd102b321bd3a039c0a0b5bd1"
        case .murmurClean1_7B, .murmurClean1_7BQ4: "9ba8b79b0877646bd3a63167e0b08f35c29f18b6"
        case .murmurClean: "bad305e9d2373f706e048e250b75f7fb471692fb"
        case .custom: nil
        }
    }
    /// SHA-256 of the pinned file, checked after download. nil for a custom model, whose file Murmur cannot vouch for.
    public var sha256: String? {
        switch self {
        case .murmurCleanV2: "5ff84f9a633f84c867026f0e50161cccb96166a0dabcf125f236692ad4609a06"
        case .murmurClean1_7B: "ff82fdc1e79cc7bc301a6feb549a4c3e4e3a42f11ea31ce198727fc8ecda7ea8"
        case .murmurClean1_7BQ4: "8e024194658b26ac194f170096de3b0a96571d386f30593388629b5e9ec024f7"
        case .murmurClean: "5254afa6842453930b7e9be384399d3ffc85d289b77b8b08a8ab2ed8d3943fd9"
        case .custom: nil
        }
    }
    public var downloadURL: URL {
        switch self {
        case .murmurCleanV2: URL(string: "https://huggingface.co/bonusobjective/murmur-clean-350m-v2/resolve/\(revision ?? "main")/murmur-clean-q8_0.gguf")!
        case .murmurClean1_7B: URL(string: "https://huggingface.co/bonusobjective/murmur-clean-1.7b/resolve/\(revision ?? "main")/murmur-clean-1.7b-q8_0.gguf")!
        case .murmurClean1_7BQ4: URL(string: "https://huggingface.co/bonusobjective/murmur-clean-1.7b/resolve/\(revision ?? "main")/murmur-clean-1.7b-q4_k_m.gguf")!
        case .murmurClean: URL(string: "https://huggingface.co/bonusobjective/murmur-clean-350m/resolve/\(revision ?? "main")/murmur-clean-q8_0.gguf")!
        case .custom: customModel?.downloadURL ?? URL(string: "https://huggingface.co")!
        }
    }
    /// The exact size of the pinned file, used for download progress before the server answers.
    public var approximateBytes: Int64 {
        switch self {
        case .murmurCleanV2: 379_214_912
        case .murmurClean1_7B: 1_846_225_792
        case .murmurClean1_7BQ4: 1_099_615_104
        case .murmurClean: 379_220_000
        case .custom: customModel?.sizeBytes ?? 0
        }
    }
    public var url: URL { self == .custom ? (customModel?.localURL ?? ModelStorage.tidyFolder.appendingPathComponent("custom/none.gguf")) : ModelStorage.tidyFolder.appendingPathComponent(fileName) }
    public var isInstalled: Bool { FileManager.default.fileExists(atPath: url.path) }
    public var installedBytes: Int64 { ModelStorage.bytes(at: url) }
    public var licenceURL: URL {
        switch self {
        case .murmurCleanV2: URL(string: "https://huggingface.co/bonusobjective/murmur-clean-350m-v2/blob/main/LICENSE")!
        case .murmurClean1_7B, .murmurClean1_7BQ4: URL(string: "https://huggingface.co/bonusobjective/murmur-clean-1.7b/blob/main/LICENSE")!
        case .murmurClean: URL(string: "https://huggingface.co/bonusobjective/murmur-clean-350m/blob/main/LICENSE")!
        case .custom: customModel?.repoURL ?? URL(string: "https://huggingface.co")!
        }
    }
}

/// How much the LFM3 clean-up pass is allowed to change (Murmur Clean ignores it).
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

public enum ModelStorage {
    public static var tidyFolder: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Murmur/models")
    }
    /// Parent folder FluidAudio keeps the Parakeet models in.
    public static var speechFolder: URL { SpeechModel.parakeetV3.directory.deletingLastPathComponent() }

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
        SpeechModel.allCases.reduce(0) { $0 + $1.installedBytes } + bytes(at: tidyFolder)
    }

    public static func remove(_ model: SpeechModel) throws {
        if FileManager.default.fileExists(atPath: model.directory.path) { try FileManager.default.removeItem(at: model.directory) }
    }

    public static func remove(_ model: CleanupModel) throws {
        if model.isInstalled { try FileManager.default.removeItem(at: model.url) }
        let part = ModelDownloader.partURL(for: model.url)
        if FileManager.default.fileExists(atPath: part.path) { try FileManager.default.removeItem(at: part) }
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
