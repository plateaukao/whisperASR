import Foundation
import Observation

@Observable
class AppState {
    var items: [TranscriptionItem] = []
    var selectedItemID: UUID?

    // Live transcription state
    private(set) var transcript = LiveTranscript()
    var isLiveTranscribing = false
    var enableLiveTranscription = true

    // Inline error banners surfaced in RecordingView. Nil when no error.
    var liveError: String?
    var liveTranslationError: String?

    /// A short-lived, auto-dismissing toast for translation errors in the main
    /// window (e.g. expired/invalid API key, failed API call). Deduplicated and
    /// rate-limited so a stream of identical failures can't spam the user.
    var transientToast: String?
    private var toastDismissTask: Task<Void, Never>?
    /// Monotonic-ish marker for the last toast shown, used to suppress repeats.
    private var lastToastText: String?

    // Live translation state (per-segment)
    var enableLiveTranslation = false
    /// User-controlled pause for live translation (e.g. the speaker switched to
    /// the listener's native language). Distinct from `translationAuthPaused`,
    /// which is an error-driven stop. While paused, no API calls are made; on
    /// resume, segments spoken during the pause are skipped so only new speech
    /// is translated.
    var liveTranslationPaused = false
    private let service = TranscriptionService()
    private var isTranscribing = false
    private var liveTranscriptionTask: Task<Void, Never>?
    private var liveTranslationTask: Task<Void, Never>?
    // Store only a high-water mark. Read the latest eligible rows when the worker is ready.
    private var pendingTranslationLimit: Int?
    private var isTranslationWorkerRunning = false
    private var translationFailureCount = 0
    /// Set when translation is paused due to an auth error; cleared on next start.
    private var translationAuthPaused = false
    private var lastAutoSaveTime: Date = .distantPast

    /// Maximum chunk duration sent to whisper (30 seconds at 16kHz).
    /// Caps processing time so the loop never snowballs.
    private static let maxChunkSamples = 16000 * 30
    /// When speech runs continuously past this without a pause (12s at 16kHz), force a chunk cut at
    /// the live tail rather than waiting longer. Kept well under `maxChunkSamples` so the live tail
    /// is always transcribed and no audio is silently dropped.
    static let forceChunkSamples = 16000 * 12

    static func nextLiveBatch(after processed: Int) -> Int {
        processed == 0 ? 8000 : 16000
    }

    private let recovery = LiveRecoveryStore(url: AppState.liveRecoveryURL)

    init() {
        items = TranscriptionStore.loadAll()
        selectedItemID = items.first?.id
        // Auto-resume any pending items restored from disk
        if items.contains(where: { $0.status == .pending }) {
            startNextTranscription()
        }
        // Share the single loaded model with the OpenAI-compatible API server and
        // start it if the user left it enabled.
        Task { @MainActor [service] in
            APIServer.shared.attach(service: service)
            if UserDefaults.standard.bool(forKey: APIServer.enabledKey) {
                APIServer.shared.start()
            }
        }
    }

    var selectedItem: TranscriptionItem? {
        items.first { $0.id == selectedItemID }
    }

    func addFile(url: URL, autoDiarize: Bool = false, tinyLanguage: String? = nil) {
        guard !items.contains(where: { $0.fileURL == url }) else {
            selectedItemID = items.first { $0.fileURL == url }?.id
            return
        }

        let item = TranscriptionItem(fileURL: url)
        item.tinyLanguage = tinyLanguage
        items.insert(item, at: 0)
        selectedItemID = item.id
        if autoDiarize {
            autoDiarizeItemIDs.insert(item.id)
        }
        TranscriptionStore.save(item)
        enqueueTranscription(for: item)
    }

    func retranscribe(_ item: TranscriptionItem) {
        autoDiarizeItemIDs.remove(item.id)
        cancelDiarization(for: item)
        item.segments = []
        item.diarizationSourceSegments = nil
        item.fullText = ""
        item.progress = 0
        item.translatedSegments = []
        item.translationLanguage = nil
        enqueueTranscription(for: item)
    }

    func renameItem(_ item: TranscriptionItem, to newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Preserve the file extension
        let ext = item.fileURL.pathExtension
        let nameWithExt = trimmed.hasSuffix(".\(ext)") ? trimmed : "\(trimmed).\(ext)"

        // Rename the actual file on disk; only adopt the new URL if the move
        // succeeded (moveItem also fails when the destination already exists).
        // Items without an audio file (e.g. recovered transcripts) just get a
        // new display name.
        let newURL = item.fileURL.deletingLastPathComponent().appendingPathComponent(nameWithExt)
        if newURL != item.fileURL, FileManager.default.fileExists(atPath: item.fileURL.path) {
            do {
                try FileManager.default.moveItem(at: item.fileURL, to: newURL)
            } catch {
                Task { @MainActor in
                    self.showToast("Couldn't rename \"\(item.fileName)\": \(error.localizedDescription)")
                }
                return
            }
            item.fileURL = newURL
        }
        item.fileName = nameWithExt
        TranscriptionStore.save(item)
    }

    /// Add a file with pre-existing live transcription results (skip re-transcription).
    @discardableResult
    func addFileWithLiveResults(url: URL, segments: [TranscriptionSegment], fullText: String,
                                translatedSegments: [String] = [], translationLanguage: String? = nil,
                                tinyLanguage: String? = nil) -> TranscriptionItem {
        let item = TranscriptionItem(fileURL: url)
        item.tinyLanguage = tinyLanguage
        item.segments = segments
        item.fullText = fullText
        item.translatedSegments = translatedSegments
        item.translationLanguage = translationLanguage
        item.status = .completed
        items.insert(item, at: 0)
        selectedItemID = item.id
        TranscriptionStore.save(item)
        return item
    }

    /// Stop live transcription and the recorder, then file the finished recording.
    /// Shared by the Finish Recording button and the Zoom meeting-ended flow.
    /// If the audio file failed to save but live transcription produced a
    /// transcript, the transcript is kept as an audio-less item instead of
    /// being silently dropped with the recording.
    @MainActor
    func finishRecording(recorder: AudioRecorder) async {
        guard recorder.state == .recording else { return }
        recorder.state = .saving
        let tinyLanguage = recorder.tinyLanguage
        let url = await recorder.stopRecording()
        await liveTranscriptionTask?.value
        recorder.disableLivePCM()
        let segments = transcript.segments
        let fullText = segments.map { $0.text }.joined()
        let hadLiveResults = isLiveTranscribing && !segments.isEmpty
        let liveModelDiffers = tinyLanguage == nil && !ModelManager.shared.liveFileName.isEmpty
            && ModelManager.shared.liveFileName != ModelManager.shared.selectedFileName
        let refine = UserDefaults.standard.object(forKey: LiveRecordingPolicy.refineKey) as? Bool ?? true
        let keepLive = LiveRecordingPolicy.useLiveResult(hasResults: hadLiveResults,
            differentModel: liveModelDiffers, refine: refine)

        // A short utterance may end before the next interim translation. Give the
        // final update a bounded chance to finish when keeping this transcript.
        if (keepLive || (url == nil && hadLiveResults)), enableLiveTranslation,
           !liveTranslationPaused, !translationAuthPaused, translationFailureCount == 0,
           !(UserDefaults.standard.string(forKey: "targetLanguage") ?? "").isEmpty {
            enqueueLiveTranslation(through: transcript.count)
            if let worker = liveTranslationTask {
                let deadline = Task {
                    try await Task.sleep(for: .seconds(2))
                    worker.cancel()
                }
                await worker.value
                deadline.cancel()
            }
        }
        let translations = transcript.translations
        let lang: String? = !translations.isEmpty
            ? UserDefaults.standard.string(forKey: "targetLanguage") : nil
        stopLiveTranscription()

        if let url {
            if keepLive {
                addFileWithLiveResults(url: url, segments: segments, fullText: fullText,
                                       translatedSegments: translations, translationLanguage: lang, tinyLanguage: tinyLanguage)
            } else {
                addFile(url: url, autoDiarize: DiarizationService.isSelectedModelDownloaded(),
                        tinyLanguage: tinyLanguage)
            }
        } else if hadLiveResults {
            let item = addFileWithLiveResults(
                url: URL(fileURLWithPath: "/unsaved-recording-\(UUID().uuidString)"),
                segments: segments, fullText: fullText,
                translatedSegments: translations, translationLanguage: lang, tinyLanguage: tinyLanguage)
            item.fileName = "Recording \(DateFormatter.localizedString(from: Date(), dateStyle: .short, timeStyle: .short)) (audio not saved)"
            TranscriptionStore.save(item)
        }
        recorder.state = .idle
    }

    // MARK: - Translate Completed Transcription

    /// Show a transient, auto-dismissing toast. Repeats of the same message are
    /// ignored (the timer just restarts) so a continuously-failing translation
    /// queue surfaces the problem once rather than flickering on every retry.
    @MainActor
    func showToast(_ text: String, duration: Duration = .seconds(6)) {
        transientToast = text
        lastToastText = text
        toastDismissTask?.cancel()
        toastDismissTask = Task { [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                // Only clear if it's still the same message we scheduled.
                if self?.lastToastText == text { self?.transientToast = nil }
            }
        }
    }

    func translateItem(_ item: TranscriptionItem, targetLanguage: String) {
        guard !item.segments.isEmpty, !item.isTranslating, !item.isDiarizing else { return }
        item.isTranslating = true
        item.translatedSegments = Array(repeating: "", count: item.segments.count)
        item.translationLanguage = targetLanguage

        // @MainActor: `item` is observed by SwiftUI, so every mutation below must
        // land on the main actor; only the translation API calls suspend off it.
        Task { @MainActor in
            let texts = item.segments.map { $0.text.trimmingCharacters(in: .whitespaces) }
            let batchSize = 20
            var transientFailures = 0

            batchLoop: for batchStart in stride(from: 0, to: texts.count, by: batchSize) {
                let batchEnd = min(batchStart + batchSize, texts.count)
                let batch = Array(texts[batchStart..<batchEnd])

                let contextStart = max(0, batchStart - 2)
                let contextPairs: [(original: String, translated: String)] = (contextStart..<batchStart).compactMap { i in
                    guard !texts[i].isEmpty, !item.translatedSegments[i].isEmpty else { return nil }
                    return (original: texts[i], translated: item.translatedSegments[i])
                }

                do {
                    let translations = try await TranslationService.translateSegmentsWithOpenAI(
                        segmentTexts: batch,
                        targetLanguage: targetLanguage,
                        previousTranslations: contextPairs
                    )
                    for (offset, translation) in translations.enumerated() {
                        item.translatedSegments[batchStart + offset] = translation
                    }
                } catch let err as TranslationError {
                    print("[Translation] batch error: \(err)")
                    switch err {
                    case .authFailed, .invalidEndpoint, .unavailable:
                        // Not retriable — stop hammering the API and report it once.
                        self.showToast(err.errorDescription ?? "Translation failed")
                        break batchLoop
                    default:
                        transientFailures += 1
                    }
                } catch {
                    print("[Translation] batch error: \(error)")
                    transientFailures += 1
                }
            }

            // Some batches failed transiently (network/server/rate-limit) but we
            // kept going; let the user know the result is incomplete.
            if transientFailures > 0 {
                self.showToast("Translation incomplete — \(transientFailures) section\(transientFailures == 1 ? "" : "s") couldn't be translated. Check your network or API settings.")
            }

            item.isTranslating = false
            TranscriptionStore.save(item)
        }
    }

    func clearTranslation(_ item: TranscriptionItem) {
        item.translatedSegments = []
        item.translationLanguage = nil
        TranscriptionStore.save(item)
    }

    // MARK: - Speaker Diarization

    /// In-flight diarization passes by item id, so removing or re-transcribing an
    /// item cancels its pass instead of letting it label a transcript that no
    /// longer wants it.
    private var diarizationTasks: [UUID: Task<Void, Never>] = [:]
    /// Items created from finished recordings that should automatically run
    /// speaker diarization once their post-recording transcription completes.
    private var autoDiarizeItemIDs: Set<UUID> = []

    /// Runs diarization over a finished transcript and labels its segments with
    /// who spoke. Known voices are enrolled first so recognized speakers come back
    /// named instead of numbered; `knownSpeakerIDs` narrows that to the people the
    /// user said are in the recording — nil means the whole library, an empty
    /// array means enroll nobody ("none of these people are present").
    ///
    /// @MainActor: `item` is observed by SwiftUI, so every mutation below must
    /// land on the main actor; only the engine itself suspends off it.
    @MainActor
    func diarizeItem(_ item: TranscriptionItem, knownSpeakerIDs: [UUID]? = nil) {
        guard !item.segments.isEmpty, !item.isDiarizing, !item.isTranslating else { return }
        item.isDiarizing = true
        item.diarizationProgress = 0
        item.diarizationError = nil

        let knownSpeakers = SpeakerLibrary.knownSpeakerSamples(for: knownSpeakerIDs)
        let provider = DiarizationService.provider()

        diarizationTasks[item.id] = Task { @MainActor in
            defer {
                item.isDiarizing = false
                item.diarizationProgress = 0
                diarizationTasks[item.id] = nil
            }
            do {
                let result = try await provider.diarize(
                    audioURL: item.fileURL,
                    knownSpeakers: knownSpeakers
                ) { progress in
                    Task { @MainActor in
                        item.diarizationProgress = progress
                    }
                }
                // Extraction is the slow part of enrollment; cache what this pass
                // computed so the next one reuses it.
                try Task.checkCancellation()
                SpeakerLibrary.cacheEmbeddings(result.extractedEmbeddings)
                let original = item.diarizationSourceSegments ?? item.segments
                let aligned = DiarizationService.assignSpeakers(to: original, turns: result.turns)
                let boundariesChanged = aligned.map(\.text) != item.segments.map(\.text)
                item.diarizationSourceSegments = original
                item.segments = aligned
                if boundariesChanged && !item.translatedSegments.isEmpty {
                    item.translatedSegments = []
                    item.translationLanguage = nil
                    self.showToast("Speaker boundaries changed. Translate again to update the translation.")
                } else if original.contains(where: { $0.words == nil }) {
                    self.showToast("Re-transcribe this recording to enable word-level speaker changes.")
                }
                TranscriptionStore.save(item)
            } catch is CancellationError {
                // The item was removed or re-transcribed — nothing to report.
            } catch {
                print("[Diarization] \(provider.displayName) failed: \(error)")
                item.diarizationError = error.localizedDescription
                self.showToast("Couldn't identify speakers: \(error.localizedDescription)")
            }
        }
    }

    private func cancelDiarization(for item: TranscriptionItem) {
        diarizationTasks[item.id]?.cancel()
        diarizationTasks[item.id] = nil
    }

    func shutdown() {
        service.shutdown()
    }

    func removeItem(_ item: TranscriptionItem) {
        autoDiarizeItemIDs.remove(item.id)
        cancelDiarization(for: item)
        items.removeAll { $0.id == item.id }
        TranscriptionStore.delete(item)
        if selectedItemID == item.id {
            selectedItemID = items.first?.id
        }
    }

    /// Updates the default folder for auto-saved `.txt` transcriptions,
    /// optionally migrating existing completed transcriptions from the previous
    /// folder into the new one.
    @MainActor
    func changeExportFolder(to newDirectory: URL, migrateExisting: Bool) -> TranscriptionStore.MigrationResult {
        let oldDirectory = TranscriptionStore.exportDirectory
        TranscriptionStore.customExportFolderPath = newDirectory.path

        if migrateExisting {
            return TranscriptionStore.migrateExports(
                items: items,
                from: oldDirectory,
                to: TranscriptionStore.exportDirectory
            )
        } else {
            try? FileManager.default.createDirectory(
                at: TranscriptionStore.exportDirectory,
                withIntermediateDirectories: true
            )
            return TranscriptionStore.MigrationResult(migratedCount: 0, skippedCount: 0, failedCount: 0, firstError: nil)
        }
    }

    private func enqueueTranscription(for item: TranscriptionItem) {
        item.status = .pending
        if !isTranscribing {
            startNextTranscription()
        }
    }

    private func startNextTranscription() {
        guard let item = items.first(where: { $0.status == .pending }) else {
            isTranscribing = false
            return
        }
        isTranscribing = true
        item.status = .transcribing
        item.progress = 0
        item.transcriptionStartTime = Date()

        let tinyLanguage = item.tinyLanguage
        Task.detached { [service] in
            do {
                let result = try await service.transcribe(fileURL: item.fileURL, tinyLanguage: tinyLanguage) { progress in
                    Task { @MainActor in
                        item.progress = progress
                    }
                }
                await MainActor.run { [weak self] in
                    item.segments = result.segments
                    item.fullText = result.text
                    item.status = .completed
                    TranscriptionStore.save(item)
                    if let self,
                       self.autoDiarizeItemIDs.remove(item.id) != nil,
                       !item.segments.isEmpty,
                       DiarizationService.isSelectedModelDownloaded() {
                        self.diarizeItem(item)
                    }
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.autoDiarizeItemIDs.remove(item.id)
                    item.status = .failed(error.localizedDescription)
                    TranscriptionStore.save(item)
                }
            }
            await MainActor.run { [weak self] in
                self?.startNextTranscription()
            }
        }
    }

    // MARK: - Live Transcription During Recording

    /// Start periodic live transcription from the AudioRecorder's accumulated PCM buffer.
    func startLiveTranscription(recorder: AudioRecorder) {
        transcript = LiveTranscript()
        liveError = nil
        liveTranslationError = nil
        translationFailureCount = 0
        translationAuthPaused = false
        liveTranslationPaused = false
        lastAutoSaveTime = .distantPast
        isLiveTranscribing = true

        liveTranscriptionTask = Task { [weak self] in
            guard let self else { return }

            if let language = recorder.tinyLanguage {
                await self.runTinyASR(recorder: recorder, language: language)
                return
            }

            // Pre-load the model and wait for it — avoids model loading latency on first chunk.
            // Surface load failures so the user isn't stuck at a silent "Waiting for audio...".
            let stream: NemotronEngine?
            do {
                stream = try await self.service.preloadLiveModel()
            } catch {
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    recorder.disableLivePCM()
                    self.liveError = "Couldn't load transcription model: \(error.localizedDescription)"
                    self.isLiveTranscribing = false
                }
                return
            }
            guard !Task.isCancelled else { return }

            // Partial/final streaming model:
            //  - Whisper revises the unsealed tail. Nemotron consumes new audio only.
            //  - Segments before the last silence pause are *sealed* (final) — they stop changing
            //    and are never re-transcribed, which keeps boundaries clean and translation steady.
            var sealedSampleCount = 0
            // Whether the seal boundary fell inside a pause (clean). A clean boundary needs no
            // left-context overlap; a forced mid-speech seal does, to avoid clipping the cut word.
            var sealedClean = true
            var consecutiveSilenceCount = 0
            var lastTranscribedTotal = 0
            let gateNoise = UserDefaults.standard.bool(forKey: LiveRecordingPolicy.noiseKey)
            var lastInterimTranslation = Date.distantPast

            // Silence-scan tuning (16kHz): 100ms frames; a run of >=3 (~300ms) counts as a pause.
            let frameSamples = 1600
            let minSilenceFrames = 3
            let silenceThreshold: Float = 0.001
            let contextSamples = 16000   // 1s left-context, used only after a forced seal

            // The loop awaits each transcribeChunk before iterating, so passes never overlap.
            while !Task.isCancelled {
                let finishing = recorder.liveInputFinished
                let totalSamples = recorder.accumulatedSampleCount
                let tailCount = totalSamples - sealedSampleCount

                let fresh = totalSamples - lastTranscribedTotal
                if finishing {
                    if tailCount == 0 { break }
                } else if fresh < Self.nextLiveBatch(after: lastTranscribedTotal) {
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }

                // If the whole unsealed tail is silence, seal forward and show only sealed text.
                let activeStream = stream != nil && lastTranscribedTotal > sealedSampleCount
                let quietNoise = gateNoise && !finishing && recorder.isSteadyNoise(from: lastTranscribedTotal, to: totalSamples)
                let idleNoise = quietNoise && lastTranscribedTotal == sealedSampleCount
                guard activeStream || (!idleNoise && recorder.rmsEnergy(from: sealedSampleCount, count: tailCount) > silenceThreshold) else {
                    let afterForcedCut = !sealedClean
                    sealedSampleCount = totalSamples
                    sealedClean = true
                    lastTranscribedTotal = totalSamples
                    recorder.trimSamples(upTo: max(0, sealedSampleCount - contextSamples))
                    consecutiveSilenceCount += 1
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        self.transcript.update([], seal: true)
                        self.throttledAutoSave()
                        if afterForcedCut && !finishing && self.enableLiveTranslation {
                            self.enqueueLiveTranslation(through: self.transcript.sealedCount)
                        }
                    }
                    if finishing { break }
                    try? await Task.sleep(for: .milliseconds(consecutiveSilenceCount >= 2 ? 1000 : 500))
                    continue
                }
                consecutiveSilenceCount = 0

                // Re-transcribe the unsealed tail for live display. After a clean (silence) seal the
                // boundary needs no overlap; after a forced seal, re-transcribe 1s of context and
                // dedup so the cut word isn't dropped.
                let useOverlap = !sealedClean
                var tailStart = useOverlap ? max(0, sealedSampleCount - contextSamples) : sealedSampleCount

                // Defensive: bound the tail to whisper's 30s window. Only reachable if a pass
                // stalled badly; surface it instead of silently mis-transcribing.
                if stream == nil && totalSamples - tailStart > Self.maxChunkSamples {
                    print("[AppState] live tail \(totalSamples - tailStart) samples exceeds maxChunkSamples — transcribing only the most recent (older audio skipped)")
                    await MainActor.run {
                        self.liveError = "Transcription is falling behind — some audio may be skipped."
                    }
                    tailStart = totalSamples - Self.maxChunkSamples
                }

                // Streaming maintains its own context. Finalize only at a trailing
                // pause or stop, never rewind the manager to an earlier cut.
                let streamFinal = stream != nil && (finishing || quietNoise || (tailCount >= 4800 &&
                    recorder.rmsEnergy(from: totalSamples - 4800, count: 4800) <= silenceThreshold))
                // Advance the seal: to a trailing pause (clean), or forced once the tail has
                // grown past the cap without one. Everything before it becomes final.
                let silenceCut = stream == nil ? recorder.lastSilenceCut(
                    searchFrom: max(sealedSampleCount, tailStart), searchTo: totalSamples,
                    frameSamples: frameSamples, silenceThreshold: silenceThreshold,
                    minSilenceFrames: minSilenceFrames) : nil
                var newSeal = sealedSampleCount
                var newSealClean = sealedClean
                if stream != nil {
                    if streamFinal { newSeal = totalSamples }
                } else if finishing || quietNoise {
                    newSeal = totalSamples
                    newSealClean = true
                } else if let cut = silenceCut, cut - sealedSampleCount >= 8000 {
                    // End inside the pause so a segment cannot include speech from
                    // the following sentence. Leave that audio for the next pass.
                    newSeal = cut + minSilenceFrames * frameSamples
                    newSealClean = true
                } else if tailCount >= Self.forceChunkSamples {
                    newSeal = totalSamples
                    newSealClean = false
                }

                let sealAdvanced = newSeal > sealedSampleCount
                // Decide before decoding so a final pass never needs a second decode for timing.
                let decodeEnd = sealAdvanced ? newSeal : totalSamples
                let chunk = recorder.getSamples(from: stream == nil ? tailStart : lastTranscribedTotal,
                                                upTo: decodeEnd)
                guard !chunk.isEmpty || streamFinal else {
                    if finishing { break }
                    try? await Task.sleep(for: .milliseconds(250))
                    continue
                }
                lastTranscribedTotal = decodeEnd
                let timeOffset = Double(tailStart) / 16000.0

                // Cap the wait so a GPU/Metal hang doesn't deadlock the live loop.
                // Generous: 4× chunk duration, minimum 60s.
                let chunkSeconds = Double(chunk.count) / 16000.0
                let timeoutSeconds = max(60.0, chunkSeconds * 4.0)
                do {
                    let result = try await Self.withTimeout(seconds: timeoutSeconds) {
                        if let stream {
                            return try await stream.appendLive(samples: chunk, utteranceSamples: tailCount,
                                                               final: streamFinal)
                        }
                        return try await self.service.transcribeChunk(samples: chunk, final: sealAdvanced)
                    }
                    try Task.checkCancellation()
                    if stream != nil { recorder.trimSamples(upTo: max(0, totalSamples - 4800)) }

                    // Offset timestamps to match position in the full stream.
                    let tailSegments = result.segments.map { seg in
                        TranscriptionSegment(
                            start: seg.start + timeOffset,
                            end: seg.end.map { $0 + timeOffset },
                            text: seg.text,
                            words: seg.words?.map { .init(start: $0.start + timeOffset,
                                                         end: $0.end + timeOffset, text: $0.text) }
                        )
                    }

                    let overlapStart = useOverlap ? timeOffset : nil
                    if sealAdvanced {
                        sealedSampleCount = newSeal
                        sealedClean = newSealClean
                        // Nothing behind a clean (silence) seal is needed again; keep 1s behind a
                        // forced seal for the next pass's overlap.
                        recorder.trimSamples(upTo: max(0, newSeal - (newSealClean ? 0 : contextSamples)))
                    }

                    let clean = newSealClean
                    let elapsed = Date().timeIntervalSince(lastInterimTranslation)
                    let queued = await MainActor.run {
                        guard !Task.isCancelled else { return false }
                        let transcript = self.transcript
                        transcript.update(tailSegments, overlapStart: overlapStart, seal: sealAdvanced)
                        self.throttledAutoSave()
                        guard !finishing, self.enableLiveTranslation else { return false }
                        let defaults = UserDefaults.standard
                        let finalizedOnly = defaults.object(forKey: LiveRecordingPolicy.finalizedKey) as? Bool ?? true
                        guard !(defaults.string(forKey: "targetLanguage") ?? "").isEmpty,
                              let limit = LiveRecordingPolicy.translationLimit(
                                count: transcript.count, sealed: transcript.sealedCount,
                                advanced: sealAdvanced, clean: clean, finalizedOnly: finalizedOnly,
                                elapsed: elapsed, fast: defaults.bool(forKey: LiveRecordingPolicy.fastTranslationKey))
                        else { return false }
                        self.enqueueLiveTranslation(through: limit)
                        return true
                    }
                    if queued { lastInterimTranslation = Date() }
                } catch where stream != nil {
                    await MainActor.run {
                        guard !Task.isCancelled else { return }
                        recorder.disableLivePCM()
                        self.liveError = "Live streaming stopped: \(error.localizedDescription)"
                        self.isLiveTranscribing = false
                    }
                    break
                } catch where finishing {
                    // A provisional Whisper result has no word timings. Fall back
                    // to file transcription if final decoding failed.
                    await MainActor.run { self.isLiveTranscribing = false }
                    break
                } catch is TimeoutError {
                    print("[AppState] live transcription chunk timed out after \(timeoutSeconds)s")
                    await MainActor.run {
                        self.liveError = "Transcription is slow — the model or GPU may be stuck. Continuing with next chunk."
                    }
                } catch {
                    print("[AppState] live transcription chunk error: \(error)")
                }

                if finishing { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            await stream?.unload()
        }
    }

    /// One continuous TinyASR session, including silence. Feed each sample exactly once.
    private func runTinyASR(recorder: AudioRecorder, language: String) async {
        do {
            let engine = try TinyASREngine(language: language)
            var cursor = 0
            var lastTranslation = Date.distantPast
            while !Task.isCancelled {
                let stopped = recorder.liveInputFinished
                let total = recorder.accumulatedSampleCount
                let end = min(cursor + 16000, total)
                let final = stopped && end == total
                if !final && end - cursor < 4000 {
                    try await Task.sleep(for: .milliseconds(100))
                    continue
                }
                let samples = recorder.getSamples(from: cursor, upTo: end)
                guard samples.count == end - cursor else {
                    throw TranscriptionError.processFailed("Missing audio for TinyASR.")
                }
                let events = try engine.stream(samples, finishing: final)
                let elapsed = Date().timeIntervalSince(lastTranslation)
                let queued = await MainActor.run {
                    guard !Task.isCancelled else { return false }
                    recorder.trimSamples(upTo: end)
                    let transcript = self.transcript
                    let previous = transcript.sealedCount
                    transcript.applyTinyASR(events, finishing: final)
                    self.throttledAutoSave()
                    guard self.enableLiveTranslation && !final else { return false }
                    let defaults = UserDefaults.standard
                    guard !(defaults.string(forKey: "targetLanguage") ?? "").isEmpty,
                          let limit = LiveRecordingPolicy.translationLimit(
                            count: transcript.count, sealed: transcript.sealedCount,
                            advanced: transcript.sealedCount > previous, clean: true,
                            finalizedOnly: defaults.object(forKey: LiveRecordingPolicy.finalizedKey) as? Bool ?? true,
                            elapsed: elapsed, fast: defaults.bool(forKey: LiveRecordingPolicy.fastTranslationKey))
                    else { return false }
                    self.enqueueLiveTranslation(through: limit)
                    return true
                }
                if queued { lastTranslation = Date() }
                cursor = end
                if final { break }
            }
        } catch {
            await MainActor.run {
                guard !Task.isCancelled else { return }
                recorder.disableLivePCM()
                self.liveError = "TinyASR stopped: \(error.localizedDescription)"
                self.isLiveTranscribing = false
            }
        }
    }

    /// Stop the live transcription timer. Called when recording ends.
    func stopLiveTranscription() {
        liveTranscriptionTask?.cancel()
        liveTranscriptionTask = nil
        // Free the dedicated live model (if one was loaded) — the final file
        // transcription uses the main model.
        service.unloadLiveModel()
        liveTranslationTask?.cancel()
        liveTranslationTask = nil
        pendingTranslationLimit = nil
        isTranslationWorkerRunning = false
        translationFailureCount = 0
        translationAuthPaused = false
        isLiveTranscribing = false
        liveError = nil
        liveTranslationError = nil
        // Clear live results (the final file transcription will replace them)
        transcript = LiveTranscript()
        enableLiveTranslation = false
        liveTranslationPaused = false
        removeLiveRecoveryFile()
    }

    /// Punctuation/whitespace whisper sprinkles at chunk edges; ignored when matching an overlap.
    private static let overlapTrimChars = CharacterSet(
        charactersIn: "，。、！？；：「」『』（）()【】［］…—~,.!?;:'\" \t\n")

    /// Trim the leading portion of `current` that duplicates the trailing portion of `previous`.
    /// Produced when a forced chunk re-transcribes the 1s context overlap. The match floor is a
    /// single character (Mandarin is dense — the previous 4-char floor missed most overlaps) and
    /// boundary punctuation/whitespace is stripped so a comma/period whisper added at the cut can't
    /// block the match.
    static func trimOverlap(previous: String, current: String) -> String {
        var source = previous.trimmingCharacters(in: .whitespaces)
        while let last = source.unicodeScalars.last, overlapTrimChars.contains(last) {
            source.unicodeScalars.removeLast()
        }
        var target = Substring(current.trimmingCharacters(in: .whitespaces))
        while let first = target.unicodeScalars.first, overlapTrimChars.contains(first) {
            target = target.dropFirst()
        }
        let maxCheck = min(source.count, target.count)
        guard maxCheck >= 1 else { return current }
        for len in stride(from: maxCheck, through: 1, by: -1) {
            if target.hasPrefix(String(source.suffix(len))) {
                return String(target.dropFirst(len))
            }
        }
        return current
    }

    // MARK: - Live Transcription Auto-Save (crash recovery)

    private static var liveRecoveryURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSupport
            .appendingPathComponent("WhisperASR", isDirectory: true)
            .appendingPathComponent("live_recovery.json")
    }

    @MainActor
    private func throttledAutoSave() {
        let now = Date()
        guard now.timeIntervalSince(lastAutoSaveTime) >= 15 else { return }
        lastAutoSaveTime = now
        let language = UserDefaults.standard.string(forKey: "targetLanguage")
        if let patch = transcript.checkpoint(language: language) { recovery.save(patch) }
        else { recovery.retry() }
    }

    private func removeLiveRecoveryFile() { recovery.remove() }

    /// Check if there is a recoverable live transcription from a previous crash/hang.
    var hasLiveRecoveryData: Bool {
        FileManager.default.fileExists(atPath: Self.liveRecoveryURL.path)
    }

    /// Import recovered live transcription as a completed transcription item.
    func importRecoveredTranscription() {
        guard let recovery = recovery.load() else { return }
        let item = TranscriptionItem(
            fileURL: URL(fileURLWithPath: "/recovered-\(ISO8601DateFormatter().string(from: recovery.savedAt))"))
        item.segments = recovery.segments
        item.fullText = recovery.fullText
        item.translatedSegments = recovery.translatedSegments
        item.translationLanguage = recovery.translationLanguage
        item.status = .completed
        item.fileName = "Recovered \(DateFormatter.localizedString(from: recovery.savedAt, dateStyle: .short, timeStyle: .short))"
        items.insert(item, at: 0)
        selectedItemID = item.id
        TranscriptionStore.save(item)
        removeLiveRecoveryFile()
    }

    // MARK: - Live Translation

    /// Pause or resume live translation on demand. When resuming, everything
    /// spoken during the pause is marked as already handled (sealed) so the
    /// worker won't retroactively translate the skipped (native-language)
    /// portion — only segments transcribed from here on get translated.
    @MainActor
    func setLiveTranslationPaused(_ paused: Bool) {
        guard liveTranslationPaused != paused else { return }
        liveTranslationPaused = paused
        if paused {
            // Drop queued work. A response already in flight cannot overwrite skipped rows.
            pendingTranslationLimit = nil
        } else {
            transcript.skipThroughCurrent()
        }
    }

    @MainActor
    private func enqueueLiveTranslation(through limit: Int) {
        guard limit > 0, !translationAuthPaused, !liveTranslationPaused else { return }
        pendingTranslationLimit = limit
        guard !isTranslationWorkerRunning else { return }
        isTranslationWorkerRunning = true
        liveTranslationTask = Task { [weak self] in
            await self?.drainTranslationQueue()
        }
    }

    @MainActor
    private func drainTranslationQueue() async {
        defer {
            if !Task.isCancelled { isTranslationWorkerRunning = false }
        }
        while !Task.isCancelled, pendingTranslationLimit != nil {
            if translationFailureCount > 0 {
                let delay = min(30_000, 500 << min(6, translationFailureCount - 1))
                try? await Task.sleep(for: .milliseconds(delay))
            }
            guard !Task.isCancelled, let limit = pendingTranslationLimit else { return }
            pendingTranslationLimit = nil
            let target = UserDefaults.standard.string(forKey: "targetLanguage") ?? ""
            guard !target.isEmpty, let batch = transcript.batch(through: limit) else { continue }
            do {
                let values = try await TranslationService.translateSegmentsWithOpenAI(
                    segmentTexts: batch.texts, targetLanguage: target, previousTranslations: batch.context)
                guard !Task.isCancelled else { return }
                transcript.apply(values, to: batch)
                translationFailureCount = 0
                liveTranslationError = nil
            } catch let err as TranslationError {
                guard !Task.isCancelled else { return }
                switch err {
                case .authFailed, .invalidEndpoint:
                    // Pause translation entirely — retrying only wastes quota.
                    self.translationAuthPaused = true
                    self.liveTranslationError = err.errorDescription
                    self.pendingTranslationLimit = nil
                default:
                    self.translationFailureCount += 1
                    if self.translationFailureCount >= 3 {
                        self.liveTranslationError = err.errorDescription
                    }
                }
            } catch {
                guard !Task.isCancelled else { return }
                translationFailureCount += 1
                if translationFailureCount >= 3 { liveTranslationError = error.localizedDescription }
            }
        }
    }

    // MARK: - Timeout helper

    private struct TimeoutError: Error {}

    /// Run `operation` with a timeout. If it doesn't complete within `seconds`, throws TimeoutError.
    private static func withTimeout<T: Sendable>(
        seconds: Double,
        operation: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw TimeoutError()
            }
            let result = try await group.next()!
            group.cancelAll()
            return result
        }
    }
}
