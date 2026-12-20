import Foundation

extension DictationPipeline {
    struct CleanupPassOutcome: Sendable {
        let final: String
        let failure: String?
        let duration: TimeInterval?
        let skippedReason: String?
        let routingOutcome: LanguageRoutingOutcome?
        let modelUsed: CleanupModel?
    }

    /// Toggles automatic language-aware routing for English-only clean-up models.
    public func setAutoRouteCleanupByLanguage(_ enabled: Bool) {
        autoRouteCleanupByLanguage = enabled
    }

    /// Toggles routing non-English dictations to the user's installed custom GGUF when the primary model is English-only.
    public func setUseCustomCleanupFallback(_ enabled: Bool) async {
        guard enabled != useCustomCleanupFallback else { return }
        useCustomCleanupFallback = enabled
        if !enabled {
            await unloadAuxiliaryCleanup(.custom)
        }
    }

    /// Unloads the cached auxiliary clean-up model (used for multilingual fallback or one-off re-clean) if it matches `model`,
    /// or unconditionally when `model` is `nil`.
    public func unloadAuxiliaryCleanup(_ model: CleanupModel? = nil) async {
        guard let current = auxiliaryTidier else { return }
        if let model, current.model != model { return }
        auxiliaryGeneration &+= 1
        auxiliaryTidier = nil
        await current.tidier.unload()
    }

    var isCustomFallbackAvailable: Bool {
        guard useCustomCleanupFallback else { return false }
        if let override = customFallbackInstalledOverride { return override }
        return CustomCleanupModel.stored != nil && CleanupModel.custom.isInstalled
    }

    /// Executes the clean-up stage for a dictation after personal dictionary replacements have been applied.
    func runCleanupPass(
        corrected: String,
        chunks: [TranscribedChunk] = [],
        entries: [DictionaryEntry],
        effectiveCohereMode: SpeechTranscriptMode,
        preserveLeadingCase: Bool = false
    ) async throws -> CleanupPassOutcome {
        guard cleanupEnabled, !corrected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return CleanupPassOutcome(final: corrected, failure: nil, duration: nil, skippedReason: nil, routingOutcome: nil, modelUsed: nil)
        }

        let outcome = LanguageRouter.route(
            text: corrected,
            activeModel: cleanupModel,
            speechModel: speechModel,
            speechLanguage: speechLanguage,
            cohereTranscriptMode: effectiveCohereMode,
            autoRouteByLanguage: autoRouteCleanupByLanguage,
            customFallbackAvailable: isCustomFallbackAvailable,
            detect: languageDetector
        )

        func prepareCleanupInput(preserveLeadingCase overridePreserve: Bool) -> (text: String, seamOffsets: [Int]) {
            guard chunks.count > 1 else { return (corrected, []) }
            let stitched = TranscriptStitcher.stitchForCleanup(
                chunks,
                dictionary: entries,
                preserveLeadingCase: overridePreserve
            )
            let mapped = DictionaryReplacer.applyMappingOffsets(
                stitched.text,
                entries: entries,
                fuzzyMatching: fuzzyDictionaryMatching,
                utf16Offsets: stitched.softenedSeamUTF16Offsets
            )
            return (mapped.text, mapped.utf16Offsets)
        }

        switch outcome {
        case .usePrimary(let model):
            setState(.tidying)
            let input = prepareCleanupInput(preserveLeadingCase: preserveLeadingCase)
            let tidied = try await tidyPrepared(
                input.text,
                dictionary: entries,
                level: cleanupLevel,
                chunkSeamUTF16Offsets: input.seamOffsets,
                fuzzyDictionaryMatching: fuzzyDictionaryMatching
            )
            return CleanupPassOutcome(
                final: tidied.failure == nil ? tidied.text : corrected,
                failure: tidied.failure,
                duration: tidied.duration,
                skippedReason: nil,
                routingOutcome: outcome,
                modelUsed: tidied.failure == nil ? model : nil
            )

        case .routeToCustomFallback(let detected):
            DiagnosticLog.log(.cleanup, "language route: \(detected.code) (explicit: \(detected.isExplicit)) · routing to custom fallback")
            setState(.tidying)
            let lowerCode = detected.code.lowercased()
            let detectedGerman = lowerCode == "de" || lowerCode.hasPrefix("de-") || lowerCode.hasPrefix("de_")
            let input = prepareCleanupInput(preserveLeadingCase: preserveLeadingCase || detectedGerman)
            let tidied = try await tidyWithAuxiliary(
                input.text,
                using: .custom,
                dictionary: entries,
                level: cleanupLevel,
                chunkSeamUTF16Offsets: input.seamOffsets,
                fuzzyDictionaryMatching: fuzzyDictionaryMatching
            )
            return CleanupPassOutcome(
                final: tidied.failure == nil ? tidied.text : corrected,
                failure: tidied.failure,
                duration: tidied.duration,
                skippedReason: nil,
                routingOutcome: outcome,
                modelUsed: tidied.failure == nil ? .custom : nil
            )

        case .skippedNonEnglish(let detected, let activeModel):
            DiagnosticLog.log(.cleanup, "language route: \(detected.code) (explicit: \(detected.isExplicit)) · skipped English-only \(activeModel.shortName)")
            return CleanupPassOutcome(
                final: corrected,
                failure: nil,
                duration: nil,
                skippedReason: outcome.skippedReason,
                routingOutcome: outcome,
                modelUsed: nil
            )

        case .handledByCohereCleanMode(let detected, let speech):
            DiagnosticLog.log(.cleanup, "language route: \(detected.code) (explicit: \(detected.isExplicit)) · handled by \(speech.shortName) clean mode")
            return CleanupPassOutcome(
                final: corrected,
                failure: nil,
                duration: nil,
                skippedReason: outcome.skippedReason,
                routingOutcome: outcome,
                modelUsed: nil
            )
        }
    }

    /// Re-cleans a raw transcript on demand using `model` (applying the personal dictionary first).
    /// Leaves the user's selected default clean-up model unchanged.
    public func reclean(rawText: String, using model: CleanupModel) async throws -> DictationResult {
        guard currentState == .idle || isError else {
            throw DictationError(.busy, "Dictation is busy.")
        }
        guard !rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return DictationResult(raw: rawText, final: rawText)
        }

        let usingInjectedPrimary = !swappableTidier && model == cleanupModel
        if !usingInjectedPrimary && tidierFactory == nil {
            let installed = model == .custom ? (CustomCleanupModel.stored != nil && model.isInstalled) : model.isInstalled
            guard installed else {
                throw DictationError(.modelsNotReady, "\(model.shortName) is not installed.")
            }
        }

        setState(.tidying)
        do {
            let selectedStore = dictionary
            let entries = await MainActor.run { (selectedStore ?? DictionaryStore(watchFile: false)).entries }
            let corrected = DictionaryReplacer.apply(rawText, entries: entries, fuzzyMatching: fuzzyDictionaryMatching)
            DiagnosticLog.log(.cleanup, "reclean begin · model \(model.shortName) · \(corrected.count) characters · dictionary \(entries.count) entries (fuzzy \(fuzzyDictionaryMatching ? "on" : "off"))")

            let tidied: (text: String, failure: String?, duration: TimeInterval)
            if model == cleanupModel && (cleanupEnabled || !swappableTidier) {
                tidied = try await tidyPrepared(corrected, dictionary: entries, level: cleanupLevel, fuzzyDictionaryMatching: fuzzyDictionaryMatching)
            } else {
                tidied = try await tidyWithAuxiliary(corrected, using: model, dictionary: entries, level: cleanupLevel, fuzzyDictionaryMatching: fuzzyDictionaryMatching)
            }

            let summary = tidied.failure.map { "failed: \($0)" } ?? String(format: "finished in %.2f s", tidied.duration)
            DiagnosticLog.log(.cleanup, "reclean done · model \(model.shortName) · \(tidied.text.count) characters · \(summary)")
            setState(.idle)
            return DictationResult(
                raw: rawText,
                final: tidied.text,
                cleanupFailure: tidied.failure,
                cleanupDuration: tidied.duration,
                cleanupSkippedReason: nil,
                routingOutcome: .usePrimary(model),
                cleanupModelUsed: tidied.failure == nil ? model : nil
            )
        } catch let error as CancellationError {
            DiagnosticLog.log(.cleanup, "reclean cancelled")
            if currentState == .tidying { setState(.idle) }
            throw error
        } catch {
            DiagnosticLog.log(.cleanup, "reclean failed: \(DiagnosticLog.describe(error))")
            if currentState == .tidying { setState(.idle) }
            throw error
        }
    }

    /// Loads (at most one) auxiliary clean-up model on demand and tidies `text` with it, falling back to `text` on error.
    func tidyWithAuxiliary(
        _ text: String,
        using model: CleanupModel,
        dictionary: [DictionaryEntry],
        level: CleanupLevel,
        chunkSeamUTF16Offsets: [Int] = [],
        fuzzyDictionaryMatching: Bool = true
    ) async throws -> (text: String, failure: String?, duration: TimeInterval) {
        let started = Date()
        if let existing = auxiliaryTidier, existing.model != model {
            auxiliaryGeneration &+= 1
            auxiliaryTidier = nil
            await existing.tidier.unload()
        }

        let target: any TextTidying
        let alreadyPrepared: Bool
        if let existing = auxiliaryTidier, existing.model == model {
            target = existing.tidier
            alreadyPrepared = existing.prepared
        } else {
            let created = tidierFactory?(model) ?? model.makeTidier()
            auxiliaryGeneration &+= 1
            auxiliaryTidier = (model: model, tidier: created, prepared: false)
            target = created
            alreadyPrepared = false
        }

        let generation = auxiliaryGeneration
        if !alreadyPrepared {
            let modelName = model.shortName
            let events = progressEvents
            do {
                try await target.prepare(progress: { events.send(.init(phase: "Loading \(modelName)", fractionCompleted: $0, target: .cleanup(model), stage: .loading)) })
                if generation == auxiliaryGeneration, let current = auxiliaryTidier, current.model == model {
                    auxiliaryTidier = (model: model, tidier: target, prepared: true)
                } else {
                    await target.unload()
                    return (text, "Model changed while loading.", Date().timeIntervalSince(started))
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                return (text, error.localizedDescription, Date().timeIntervalSince(started))
            }
        }

        return try await Self.tidy(
            text,
            using: target,
            dictionary: dictionary,
            level: level,
            chunkSeamUTF16Offsets: chunkSeamUTF16Offsets,
            fuzzyDictionaryMatching: fuzzyDictionaryMatching
        )
    }
}
