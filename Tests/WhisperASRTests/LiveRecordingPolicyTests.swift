import XCTest
@testable import WhisperASR

final class LiveRecordingPolicyTests: XCTestCase {
    private func segment(_ text: String) -> TranscriptionSegment {
        TranscriptionSegment(start: 0, end: 1, text: text)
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

    func testTranslationSuffixSkipsPausedPrefixAndRetriesMissingText() {
        let segments = ["paused", " stable ", "changed"].map(segment)
        let (texts, index) = LiveRecordingPolicy.translationSuffix(segments,
            existing: ["", "ok", "old"], existingSourceTexts: ["paused", "stable", "draft"],
            sealCounts: [3, 1, 0], threshold: 3)
        XCTAssertEqual(texts, ["paused", "stable", "changed"])
        XCTAssertEqual(index, 2)
        for (existing, expected) in [(["", "ok", "done"], 3), (["", "", "done"], 1), ([""], 1)] {
            XCTAssertEqual(LiveRecordingPolicy.translationSuffix(segments, existing: existing,
                existingSourceTexts: texts, sealCounts: [3, 1, 0], threshold: 3).1, expected)
        }
        XCTAssertEqual(LiveRecordingPolicy.translationSuffix([], existing: ["ok"],
            existingSourceTexts: ["old"], sealCounts: [3], threshold: 3).1, 0)
    }

    func testLateDraftCannotAttachToRevisedFinalText() {
        let segments = [" kept ", "revised"].map(segment)
        XCTAssertEqual(LiveRecordingPolicy.alignedTranslations(segments, sources: ["kept", "draft", "extra"],
            translations: ["ok", "incorrect", "extra"]), ["ok", ""])
        XCTAssertEqual(LiveRecordingPolicy.alignedTranslations(segments, sources: ["different"],
            translations: ["stale"]), [])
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
        updated.fastTranslation = true
        updated.ignoreNoise = true
        let data = try JSONEncoder().encode(updated)
        let restored = try JSONDecoder().decode(BackupService.BackupConfiguration.self, from: data)
        XCTAssertEqual(restored.refineLive, false)
        XCTAssertEqual(restored.fastTranslation, true)
        XCTAssertEqual(restored.ignoreNoise, true)
    }
}
