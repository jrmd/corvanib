import CoreML
import Foundation

/// Exclusive owner of the compiled Core ML model, tokenizer, and runtime config.
/// Every method runs on `TaggerTidier.worker` so `unload()` never races with inference.
private final class TaggerCoreMLRuntime: @unchecked Sendable {
    private let cleanupModel: CleanupModel
    private let bundleURL: URL
    private var mlModel: MLModel?
    private var tokenizer: TaggerTokenizer?
    private var config: TaggerSchema.RuntimeConfig?

    init(model: CleanupModel, bundleURL: URL) {
        self.cleanupModel = model
        self.bundleURL = bundleURL
    }

    var isLoaded: Bool { mlModel != nil && tokenizer != nil && config != nil }

    func load() throws {
        if isLoaded { return }
        let fm = FileManager.default
        let runtimeURL = bundleURL.appendingPathComponent("runtime.json")
        let tokenizerURL = bundleURL.appendingPathComponent("tokenizer.json")
        guard fm.fileExists(atPath: runtimeURL.path), fm.fileExists(atPath: tokenizerURL.path) else {
            throw CoreError.message("\(cleanupModel.displayName) files are missing at \(bundleURL.path).")
        }

        let cfgData = try Data(contentsOf: runtimeURL)
        let cfg = try JSONDecoder().decode(TaggerSchema.RuntimeConfig.self, from: cfgData)
        let tok = try TaggerTokenizer(tokenizerJSONURL: tokenizerURL)

        let compiledURL = try ensureCompiledModelURL()
        DiagnosticLog.log(.cleanup, "loading \(cleanupModel.shortName) (Core ML CPU-only) · \(DiagnosticLog.memory())")
        let mlConfig = MLModelConfiguration()
        mlConfig.computeUnits = .cpuOnly
        let loaded = try MLModel(contentsOf: compiledURL, configuration: mlConfig)

        self.config = cfg
        self.tokenizer = tok
        self.mlModel = loaded
        DiagnosticLog.log(.cleanup, "\(cleanupModel.shortName) loaded · \(DiagnosticLog.memory())")
    }

    func unload() {
        DiagnosticLog.log(.cleanup, "unloading \(cleanupModel.shortName)")
        mlModel = nil
        tokenizer = nil
        config = nil
    }

    /// Compiles the `.mlpackage` once into a sibling `.mlmodelc` directory inside the bundle so subsequent launches skip compilation.
    private func ensureCompiledModelURL() throws -> URL {
        let fm = FileManager.default
        let compiledURL = bundleURL.appendingPathComponent("CorvanibTaggerV1.mlmodelc")
        if fm.fileExists(atPath: compiledURL.path) { return compiledURL }

        let contents = (try? fm.contentsOfDirectory(at: bundleURL, includingPropertiesForKeys: nil)) ?? []
        guard let pkgURL = contents.first(where: { $0.pathExtension == "mlpackage" }) else {
            throw CoreError.message("Could not find Core ML package in \(bundleURL.path).")
        }
        let tempCompiled = try MLModel.compileModel(at: pkgURL)
        defer { try? fm.removeItem(at: tempCompiled) }
        try? fm.removeItem(at: compiledURL)
        try fm.copyItem(at: tempCompiled, to: compiledURL)
        return compiledURL
    }

    func tidy(_ text: String, dictionary: [DictionaryEntry], chunkSeamUTF16Offsets: [Int] = [], fuzzyDictionaryMatching: Bool = true) throws -> String {
        guard let mlModel, let tokenizer, let cfg = config else {
            throw CoreError.message("Tagger model is not prepared.")
        }
        // Pre-pass vocabulary injection (canonical/compound/phonetic; explicit DictionaryReplacer already ran in pipeline,
        // but running it here too keeps direct `tidier.tidy(...)` callers consistent).
        let (prepped, protected, mappedSeamOffsets) = TaggerVocab.applyMappingOffsets(
            text,
            dictionary: dictionary,
            applyExplicitReplacements: true,
            useFuzzy: fuzzyDictionaryMatching,
            utf16Offsets: chunkSeamUTF16Offsets
        )
        let (atoms, chunkSeamAtoms) = TaggerSchema.atomizeMappingSeams(prepped, seamUTF16Offsets: mappedSeamOffsets)
        guard !atoms.isEmpty else { return prepped }

        let (actE, leftP, rightP, caseE, spanE) = try inferAtoms(atoms, model: mlModel, tokenizer: tokenizer, maxSeqLen: cfg.max_seq_len)

        let actPath = TaggerSchema.decodeActionCRF(
            emissions: actE,
            start: cfg.action_crf.start,
            end: cfg.action_crf.end,
            trans: cfg.action_crf.trans
        )
        var spanPath = TaggerSchema.decodeSpanBIO(emissions: spanE)
        var keep = actPath.map { $0 == TaggerSchema.actKeep }

        keep = TaggerSchema.applyActionSafety(atoms: atoms, keep: keep, protected: protected)
        spanPath = TaggerSchema.applyITNSafety(atoms: atoms, keep: keep, spanIDs: spanPath)
        guard keep.contains(true) else { return prepped }

        let n = atoms.count
        var survSpans: [(first: Int, last: Int)] = []
        var i = 0
        while i < n {
            if !keep[i] { i += 1; continue }
            let sp = spanPath[i]
            if sp > 0 && sp % 2 == 1 {
                let kind = String(TaggerSchema.spanNames[sp].dropFirst(2))
                let iState = sp + 1
                var j = i + 1
                while j < n && keep[j] && spanPath[j] == iState { j += 1 }
                let bareToks = (i..<j).map { TaggerSchema.splitCorePunct(atoms[$0].core).bare }
                if TaggerITN.format(kind: kind, rawTokens: bareToks) != nil {
                    survSpans.append((i, j - 1))
                    i = j
                    continue
                } else {
                    // Clear unparseable ITN span so render() and survSpans stay in exact 1-to-1 sync
                    for k in i..<j { spanPath[k] = 0 }
                }
            }
            survSpans.append((i, i))
            i += 1
        }

        let pw = cfg.punct_pair.weight
        let pb = cfg.punct_pair.bias
        let projDim = TaggerSchema.punctProjDim
        let zeroRight = [Double](repeating: 0.0, count: projDim)

        var punctLogitsList: [[Double]] = []
        punctLogitsList.reserveCapacity(survSpans.count)
        for (si, span) in survSpans.enumerated() {
            let nextS = si + 1 < survSpans.count ? survSpans[si + 1] : nil
            let lo = span.last + 1
            let hi = nextS?.first ?? n
            let delBetween = lo < hi ? 1.0 : 0.0
            let rawTr = TaggerSchema.splitCorePunct(atoms[span.last].core).trail
            let sep = atoms[span.last].sep
            let rawHasPunct = (!rawTr.isEmpty || sep.contains("\u{2014}") || sep.contains("\u{2013}") || sep.contains("--")) ? 1.0 : 0.0
            let delHadTerm = (lo..<hi).contains(where: { TaggerSchema.hasTerminalPunct(atoms[$0].core) }) ? 1.0 : 0.0
            let lVec = leftP[span.last]
            let rVec = nextS.map { rightP[$0.first] } ?? zeroRight

            var logits = [Double](repeating: 0.0, count: TaggerSchema.numPuncts)
            for c in 0..<TaggerSchema.numPuncts {
                let row = pw[c]
                var acc = pb[c]
                for d in 0..<projDim { acc += row[d] * lVec[d] }
                for d in 0..<projDim { acc += row[projDim + d] * rVec[d] }
                acc += row[projDim * 2] * delBetween
                acc += row[projDim * 2 + 1] * rawHasPunct
                acc += row[projDim * 2 + 2] * delHadTerm
                logits[c] = acc
            }
            punctLogitsList.append(logits)
        }

        let (punctIDs, caseIDs) = TaggerSchema.applyPunctCaseSafety(
            atoms: atoms,
            keep: keep,
            survSpans: survSpans,
            punctLogitsList: punctLogitsList,
            caseLogits: caseE,
            protected: protected,
            chunkSeamAtoms: chunkSeamAtoms
        )

        var rendered = TaggerSchema.render(
            atoms: atoms,
            keep: keep,
            spanIDs: spanPath,
            caseIDs: caseIDs,
            punctIDs: punctIDs,
            protected: protected
        )
        // Post-pass vocabulary restoration for filler-interrupted compound terms (e.g. "buddy & [um] lola")
        rendered = TaggerVocab.apply(rendered, dictionary: dictionary, applyExplicitReplacements: true, useFuzzy: fuzzyDictionaryMatching).text
        return rendered.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func inferAtoms(
        _ atoms: [TaggerSchema.Atom],
        model: MLModel,
        tokenizer: TaggerTokenizer,
        maxSeqLen: Int
    ) throws -> ([[Double]], [[Double]], [[Double]], [[Double]], [[Double]]) {
        let N = atoms.count
        var atomToks: [[Int32]] = []
        atomToks.reserveCapacity(N)
        for (idx, a) in atoms.enumerated() {
            let trimmedSep = String(a.sep.reversed().drop(while: \.isWhitespace).reversed())
            let prefix = idx > 0 ? " " : ""
            atomToks.append(tokenizer.encodeAtom(prefix + a.core + trimmedSep))
        }

        let budget = max(1, maxSeqLen - 2)
        var actE = Array(repeating: [Double](repeating: 0, count: TaggerSchema.numActions), count: N)
        var leftP = Array(repeating: [Double](repeating: 0, count: TaggerSchema.punctProjDim), count: N)
        var rightP = Array(repeating: [Double](repeating: 0, count: TaggerSchema.punctProjDim), count: N)
        var caseE = Array(repeating: [Double](repeating: 0, count: TaggerSchema.numCases), count: N)
        var spanE = Array(repeating: [Double](repeating: 0, count: TaggerSchema.numSpans), count: N)
        var bestMargin = [Int](repeating: -1, count: N)

        var start = 0
        while start < N {
            var ids: [Int32] = [tokenizer.clsID]
            var firstPos: [(atomIdx: Int, tokPos: Int)] = []
            var i = start
            while i < N {
                var sub = atomToks[i]
                if (ids.count - 1) + sub.count > budget {
                    if firstPos.isEmpty {
                        sub = Array(sub.prefix(budget))
                    } else {
                        break
                    }
                }
                firstPos.append((i, ids.count))
                ids.append(contentsOf: sub)
                i += 1
            }
            ids.append(tokenizer.sepID)

            let out = try runWindow(ids, model: model)
            let actReader = RowReader(out.action)
            let leftReader = RowReader(out.leftProj)
            let rightReader = RowReader(out.rightProj)
            let caseReader = RowReader(out.caseLogits)
            let spanReader = RowReader(out.spanLogits)
            let wEnd = i - 1
            for (atomIdx, tokPos) in firstPos {
                let margin = min(atomIdx - start, wEnd - atomIdx)
                if margin > bestMargin[atomIdx] {
                    bestMargin[atomIdx] = margin
                    actE[atomIdx] = actReader.readRow(tokPos: tokPos, width: TaggerSchema.numActions)
                    leftP[atomIdx] = leftReader.readRow(tokPos: tokPos, width: TaggerSchema.punctProjDim)
                    rightP[atomIdx] = rightReader.readRow(tokPos: tokPos, width: TaggerSchema.punctProjDim)
                    caseE[atomIdx] = caseReader.readRow(tokPos: tokPos, width: TaggerSchema.numCases)
                    spanE[atomIdx] = spanReader.readRow(tokPos: tokPos, width: TaggerSchema.numSpans)
                }
            }
            if i >= N { break }
            start = max(start + 1, i - 16)
        }
        return (actE, leftP, rightP, caseE, spanE)
    }

    private struct WindowOutputs {
        let action: MLMultiArray
        let leftProj: MLMultiArray
        let rightProj: MLMultiArray
        let caseLogits: MLMultiArray
        let spanLogits: MLMultiArray
    }

    private func runWindow(_ ids: [Int32], model: MLModel) throws -> WindowOutputs {
        let T = ids.count
        let shape: [NSNumber] = [1, NSNumber(value: T)]
        let inputIDs = try MLMultiArray(shape: shape, dataType: .int32)
        let attnMask = try MLMultiArray(shape: shape, dataType: .int32)
        let idPtr = inputIDs.dataPointer.bindMemory(to: Int32.self, capacity: T)
        let maskPtr = attnMask.dataPointer.bindMemory(to: Int32.self, capacity: T)
        for t in 0..<T {
            idPtr[t] = ids[t]
            maskPtr[t] = 1
        }
        let provider = try MLDictionaryFeatureProvider(dictionary: [
            "input_ids": MLFeatureValue(multiArray: inputIDs),
            "attention_mask": MLFeatureValue(multiArray: attnMask),
        ])
        let pred = try model.prediction(from: provider)
        guard let action = pred.featureValue(for: "action_logits")?.multiArrayValue,
              let left = pred.featureValue(for: "left_punct_proj")?.multiArrayValue,
              let right = pred.featureValue(for: "right_punct_proj")?.multiArrayValue,
              let cases = pred.featureValue(for: "case_logits")?.multiArrayValue,
              let spans = pred.featureValue(for: "span_logits")?.multiArrayValue else {
            throw CoreError.message("\(cleanupModel.shortName) returned unexpected Core ML outputs.")
        }
        return WindowOutputs(action: action, leftProj: left, rightProj: right, caseLogits: cases, spanLogits: spans)
    }

    private struct RowReader {
        let array: MLMultiArray
        let tokStride: Int
        let elemStride: Int

        init(_ array: MLMultiArray) {
            self.array = array
            let strides = array.strides
            self.tokStride = strides[1].intValue
            self.elemStride = strides[2].intValue
        }

        func readRow(tokPos: Int, width: Int) -> [Double] {
            var row = [Double](repeating: 0.0, count: width)
            let baseOffset = tokPos * tokStride
            switch array.dataType {
            case .float32:
                let ptr = array.dataPointer.bindMemory(to: Float.self, capacity: array.count)
                for c in 0..<width { row[c] = Double(ptr[baseOffset + c * elemStride]) }
            #if arch(arm64)
            case .float16:
                let ptr = array.dataPointer.bindMemory(to: Float16.self, capacity: array.count)
                for c in 0..<width { row[c] = Double(ptr[baseOffset + c * elemStride]) }
            #endif
            case .double:
                let ptr = array.dataPointer.bindMemory(to: Double.self, capacity: array.count)
                for c in 0..<width { row[c] = ptr[baseOffset + c * elemStride] }
            default:
                for c in 0..<width { row[c] = array[[0, NSNumber(value: tokPos), NSNumber(value: c)]].doubleValue }
            }
            return row
        }
    }
}

/// Runs a Core ML sequence-tagging clean-up model entirely in-process on CPU (no Python, no LLM, zero hallucination).
public actor TaggerTidier: TextTidying {
    private let cleanupModel: CleanupModel
    private let bundleURL: URL
    private let worker = DispatchQueue(label: "corvanib.tagger", qos: .userInitiated)
    private let runtime: TaggerCoreMLRuntime

    public init(model: CleanupModel = .corvanibTagger68M, bundleURL: URL? = nil) {
        self.cleanupModel = model
        let resolvedURL = bundleURL ?? model.url
        self.bundleURL = resolvedURL
        self.runtime = TaggerCoreMLRuntime(model: model, bundleURL: resolvedURL)
    }

    private func runOnWorker<T: Sendable>(_ body: @escaping @Sendable (TaggerCoreMLRuntime) throws -> T) async throws -> T {
        let runtime = self.runtime
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            worker.async {
                do { continuation.resume(returning: try body(runtime)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    public func download(progress: @escaping @Sendable (Double) -> Void) async throws {
        let fm = FileManager.default
        let runtimeFile = bundleURL.appendingPathComponent("runtime.json")
        let tokenizerFile = bundleURL.appendingPathComponent("tokenizer.json")
        if fm.fileExists(atPath: runtimeFile.path), fm.fileExists(atPath: tokenizerFile.path) {
            return
        }
        let expected = cleanupModel.approximateBytes
        let downloader = ModelDownloader(expectedBytes: expected > 0 ? expected : nil)
        try await downloader.downloadZipBundle(
            from: cleanupModel.downloadURL,
            to: bundleURL,
            expectedSHA256: cleanupModel.sha256,
            progress: progress
        )
    }

    public func prepare(progress: @escaping @Sendable (Double) -> Void) async throws {
        let alreadyLoaded = try await runOnWorker { $0.isLoaded }
        if alreadyLoaded { return }
        try await download(progress: progress)
        try Task.checkCancellation()
        try await runOnWorker { try $0.load() }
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
        try await runOnWorker { try $0.tidy(text, dictionary: dictionary) }
    }

    public func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, chunkSeamUTF16Offsets: [Int]) async throws -> String {
        try await runOnWorker { try $0.tidy(text, dictionary: dictionary, chunkSeamUTF16Offsets: chunkSeamUTF16Offsets) }
    }

    public func tidy(_ text: String, dictionary: [DictionaryEntry], level: CleanupLevel, chunkSeamUTF16Offsets: [Int], fuzzyDictionaryMatching: Bool) async throws -> String {
        try await runOnWorker { try $0.tidy(text, dictionary: dictionary, chunkSeamUTF16Offsets: chunkSeamUTF16Offsets, fuzzyDictionaryMatching: fuzzyDictionaryMatching) }
    }
}
