import XCTest
@testable import WhisperASR

final class LiveReplayTests: XCTestCase {
    func testRecordingOnlyAndFailedConsumerSkipResampling() throws {
        let recorder = AudioRecorder()
        let buffer = try XCTUnwrap(AudioRecorder.makeAudioBuffer(Array(repeating: 0.25, count: 960), frame: 0))
        for enabled in [false, true] {
            recorder.prepareLivePCM(enabled: enabled)
            for _ in 0..<500 { recorder.accumulatePCMSamples(from: buffer) }
            XCTAssertEqual(recorder.accumulatedSampleCount > 0, enabled)
            print("PCM enabled=\(enabled) retained=\(recorder.accumulatedSampleCount)")
            recorder.disableLivePCM()
            recorder.accumulatePCMSamples(from: buffer)
            XCTAssertEqual(recorder.accumulatedSampleCount, 0)
        }
    }

    // Optional local benchmark. Provide a short, continuous speech fixture via ASR_REPLAY.
    func testReplay() async throws {
        guard let path = ProcessInfo.processInfo.environment["ASR_REPLAY"] else {
            throw XCTSkip("Set ASR_REPLAY to a local speech fixture")
        }
        let pcm = try await AudioLoader.loadSamples(url: URL(fileURLWithPath: path))
        let models = ModelCatalog.modelDirectory
        let whisper = TranscriptionService(modelPathOverride: models.appendingPathComponent("ggml-small.bin").path)
        let nemotron = NemotronEngine()
        try await nemotron.ensureLoaded(directory: models.appendingPathComponent("nemotron-3.5-multilingual-2240ms"))
        _ = try await whisper.transcribeChunk(samples: Array(pcm.prefix(16000)))
        _ = try await nemotron.appendLive(samples: Array(pcm.prefix(16000)), utteranceSamples: 16000, final: true)
        for streaming in [false, true] {
            var baseline = ""
            for optimized in [false, true] {
                var sent = 0, calls = 0, previous = 0, seal = 0
                var finalText = ""
                let start = Date()
                while previous < pcm.count {
                    let end = min(pcm.count, previous + (optimized ? AppState.nextLiveBatch(after: previous) : 8000))
                    let lower = streaming && optimized ? previous : max(0, seal - 16000)
                    let samples = Array(pcm[lower..<end])
                    let result: TranscriptionResult
                    if streaming {
                        result = try await nemotron.appendLive(samples: samples, utteranceSamples: end,
                                                              final: !optimized || end == pcm.count)
                    } else {
                        let final = !optimized || end == pcm.count || end - seal >= AppState.forceChunkSamples
                        result = try await whisper.transcribeChunk(samples: samples, final: final)
                        if !final {
                            XCTAssertTrue(result.segments.allSatisfy { $0.words == nil })
                        } else if end == pcm.count {
                            XCTAssertFalse(result.segments.flatMap { $0.words ?? [] }.isEmpty)
                        }
                    }
                    calls += 1
                    sent += samples.count
                    if end == pcm.count || (!streaming && end - seal >= (optimized ? AppState.forceChunkSamples : 192000)) {
                        finalText += AppState.trimOverlap(previous: finalText, current: result.text)
                        seal = end
                    }
                    previous = end
                }
                print("Replay nemotron=\(streaming) optimized=\(optimized) calls=\(calls) secondsFed=\(Double(sent)/16000) elapsed=\(Date().timeIntervalSince(start))")
                XCTAssertFalse(finalText.isEmpty)
                if !optimized { baseline = finalText }
                if optimized {
                    print("Matches baseline: \(baseline == finalText)")
                    if streaming {
                        XCTAssertEqual(sent, pcm.count)
                        XCTAssertTrue(baseline == finalText, "Incremental final text differs from single-pass decode")
                    }
                }
            }
        }
        await nemotron.unload()

        // Alternate order to compare timestamp settings at identical cadence.
        var timed: TimeInterval = 0
        var draft: TimeInterval = 0
        for round in 0..<3 {
            var previous = 0
            while previous < pcm.count {
                let end = min(pcm.count, previous + AppState.nextLiveBatch(after: previous))
                let samples = Array(pcm.prefix(end))
                var reference: [TranscriptionSegment]?
                for baseline in (round.isMultiple(of: 2) ? [true, false] : [false, true]) {
                    let start = Date()
                    let result = try await whisper.transcribeChunk(samples: samples, final: baseline || end == pcm.count)
                    let elapsed = Date().timeIntervalSince(start)
                    if baseline { timed += elapsed } else { draft += elapsed }
                    if end == pcm.count {
                        if let reference { XCTAssertTrue(reference == result.segments, "Final word timings changed") }
                        reference = result.segments
                    }
                }
                previous = end
            }
        }
        print("Matched cadence: always timed=\(timed), final timing only=\(draft)")

        // Quit with a loaded model and an outstanding decode. A late queued
        // request must fail without recreating the Metal context.
        let running = Task { try await whisper.transcribeChunk(samples: pcm) }
        try await Task.sleep(for: .milliseconds(30))
        whisper.shutdown()
        _ = await running.result
        do {
            _ = try await whisper.transcribeChunk(samples: pcm)
            XCTFail("Unexpected model reload after shutdown")
        } catch is CancellationError {}
        whisper.shutdown()
    }
}
