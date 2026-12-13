import XCTest
@testable import WhisperASR

final class LiveRecordingPolicyTests: XCTestCase {
    private func segment(_ text: String) -> TranscriptionSegment {
        TranscriptionSegment(start: 0, end: 1, text: text)
    }

    func testFinalOnlyNeverSendsDraftOrForcedCut() {
        func input(_ advanced: Bool, _ clean: Bool, only: Bool = true) -> Int? {
            LiveRecordingPolicy.translationLimit(count: 2, sealed: 1,
                advanced: advanced, clean: clean, finalizedOnly: only, elapsed: 60, fast: true)
        }
        XCTAssertNil(input(false, true))
        XCTAssertNil(input(true, false))
        XCTAssertEqual(input(true, true), 1)
        XCTAssertEqual(input(false, true, only: false), 2)
    }

    func testOverlapRetainsFinalWordTimes() {
        let words = [TranscriptionWord(start: 0, end: 1, text: "hello "),
                     TranscriptionWord(start: 1, end: 2, text: "world ")]
        let text = AppState.trimOverlap(previous: "hello", current: "hello world ")
        let timed = WordTiming.retainedSuffix(words, text: text)
        XCTAssertEqual(timed?.map(\.text).joined(), text)
        XCTAssertEqual(timed?.first?.start, 1)
        XCTAssertEqual(timed?.last?.end, 2)
    }

    func testTranslationCadenceAndSeals() {
        for fast in [true, false] {
            var last = 0
            var requests = 0
            for second in 1...60 {
                if LiveRecordingPolicy.translationDue(sealed: false, elapsed: Double(second - last), fast: fast) {
                    requests += 1
                    last = second
                }
            }
            XCTAssertEqual(requests, fast ? 30 : 12)
            XCTAssertTrue(LiveRecordingPolicy.translationDue(sealed: true, elapsed: 0, fast: fast))
        }
    }

    func testTranslationSuffixSkipsPausedPrefixAndRetriesMissingText() throws {
        let transcript = LiveTranscript()
        transcript.update([segment("paused")], seal: true)
        transcript.skipThroughCurrent()
        transcript.update([segment(" stable "), segment("changed")], seal: true)
        let batch = try XCTUnwrap(transcript.batch(through: 3))
        XCTAssertEqual(batch.texts, ["stable", "changed"])
        transcript.apply(["ok", ""], to: batch)
        let retry = try XCTUnwrap(transcript.batch(through: 3))
        XCTAssertEqual(retry.start, 2)
        XCTAssertEqual(retry.context.first?.translated, "ok")
        transcript.apply(["done"], to: retry)
        XCTAssertNil(transcript.batch(through: 3))
        XCTAssertEqual(transcript.translations, ["", "ok", "done"])
    }

    func testLateDraftCannotAttachToRevisedFinalText() throws {
        let transcript = LiveTranscript()
        transcript.update(["kept", "draft", "extra"].map(segment), seal: false)
        let batch = try XCTUnwrap(transcript.batch(through: 3))
        transcript.update(["kept", "revised"].map(segment), seal: true)
        transcript.apply(["ok", "wrong", "extra"], to: batch)
        XCTAssertEqual(transcript.translations, ["ok"])
        XCTAssertEqual(transcript.batch(through: 2)?.texts, ["revised"])
    }

    func testLongMeetingUpdatesOnlyTail() throws {
        let transcript = LiveTranscript()
        for i in 0..<10000 {
            transcript.update([segment("sentence \(i)")], seal: true)
            let batch = try XCTUnwrap(transcript.batch(through: transcript.count))
            XCTAssertEqual(batch.texts.count, 1)
            transcript.apply(["done"], to: batch)
        }
        let first = try XCTUnwrap(transcript.row(0))
        XCTAssertEqual(transcript.checkpoint(language: "es")?.segments.count, 10000)
        for i in 0..<1000 {
            transcript.update([segment("draft \(i)")], seal: false)
            XCTAssertNil(transcript.batch(through: transcript.sealedCount))
            let patch = try XCTUnwrap(transcript.checkpoint(language: "es"))
            XCTAssertEqual(patch.offset, 10000)
            XCTAssertEqual(patch.segments.count, 1)
        }
        XCTAssertTrue(first === transcript.row(0))
        XCTAssertEqual(transcript.count, 10001)
        XCTAssertNil(transcript.checkpoint(language: "es"))
    }

    func testRecoveryReplaysPatchesAndIgnoresTruncatedWrite() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = LiveRecoveryStore(url: url)
        defer { store.remove() }
        let legacy = LiveRecoveryData(segments: [segment("old")], fullText: "old", translatedSegments: [],
                                      translationLanguage: nil, savedAt: Date())
        try JSONEncoder().encode(legacy).write(to: url)
        XCTAssertEqual(store.load()?.fullText, "old")
        store.save(.init(segments: [segment("A"), segment("draft")], translatedSegments: ["Uno"], translationLanguage: "es"))
        store.save(.init(offset: 1, segments: [segment("B")], translatedSegments: ["Dos"], translationLanguage: "es"))
        XCTAssertEqual(store.load()?.fullText, "AB")
        let handle = try FileHandle(forWritingTo: url)
        try handle.seekToEnd()
        try handle.write(contentsOf: Data("{".utf8))
        try handle.close()
        XCTAssertEqual(LiveRecoveryStore(url: url).load()?.translatedSegments, ["Uno", "Dos"])
    }

    func testRefinementRequiresUsableLiveResultToSkipMainPass() {
        for different in [true, false] {
            for refine in [true, false] {
                XCTAssertFalse(LiveRecordingPolicy.useLiveResult(hasResults: false, differentModel: different, refine: refine))
                XCTAssertEqual(LiveRecordingPolicy.useLiveResult(hasResults: true, differentModel: different,
                                                                  refine: refine), !(different && refine))
            }
        }
    }

    func testNoiseGatePreservesBurstsAndLouderAudio() {
        var noise = (0..<16000).map { Float(sin(Double($0) * 0.1)) * 0.005 }
        XCTAssertTrue(LiveRecordingPolicy.isSteadyNoise(noise[320...]))
        XCTAssertFalse(LiveRecordingPolicy.isSteadyNoise(noise.prefix(7999)))
        XCTAssertFalse(LiveRecordingPolicy.isSteadyNoise(noise.map { $0 * 10 }[...]))
        for i in 4000..<4400 { noise[i] *= 2 }
        XCTAssertFalse(LiveRecordingPolicy.isSteadyNoise(noise[...]))
    }

    func testRecoveryDeduplicationTranslationAndRemoval() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = LiveRecoveryStore(url: url)
        defer { store.remove() }
        store.save(.init(segments: [], translatedSegments: [], translationLanguage: nil))
        XCTAssertNil(store.load())
        var source = segment("Hello")
        source.words = [.init(start: 0, end: 1, text: "Hello")]
        let snapshot = LiveRecoveryStore.Snapshot(segments: [source], translatedSegments: [], translationLanguage: nil)
        store.save(snapshot)
        let first = try XCTUnwrap(store.load())
        XCTAssertEqual(first.fullText, source.text)
        XCTAssertEqual(first.segments, [source])
        for _ in 0..<20 { store.save(snapshot) }
        XCTAssertEqual(store.load()?.savedAt, first.savedAt)
        store.save(.init(segments: [source], translatedSegments: ["Hola"], translationLanguage: "es"))
        XCTAssertEqual(store.load()?.translatedSegments, ["Hola"])
        store.save(snapshot)
        store.remove()
        XCTAssertNil(store.load())
    }

    func testBackupCompatibility() throws {
        let old = try JSONDecoder().decode(BackupService.BackupConfiguration.self, from: Data("{}".utf8))
        XCTAssertNil(old.refineLive)
        var updated = old
        updated.refineLive = false
        updated.finalizedOnly = false
        updated.fastTranslation = true
        updated.ignoreNoise = true
        let data = try JSONEncoder().encode(updated)
        let restored = try JSONDecoder().decode(BackupService.BackupConfiguration.self, from: data)
        XCTAssertEqual(restored.refineLive, false)
        XCTAssertEqual(restored.finalizedOnly, false)
        XCTAssertEqual(restored.fastTranslation, true)
        XCTAssertEqual(restored.ignoreNoise, true)
    }
}
