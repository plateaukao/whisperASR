import XCTest
import SpeakerKit
@testable import WhisperASR

final class SpeakerKitDiarizationTests: XCTestCase {
    func testSelectionAndBackupKeepOlderConfigurationsCompatible() throws {
        let suite = "WhisperASRTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(true, forKey: DiarizationService.useOfflineKey)
        defaults.set(true, forKey: DiarizationService.useNemotronKey)
        defaults.set(true, forKey: DiarizationService.useSpeakerKitKey)
        XCTAssertTrue(DiarizationService.provider(defaults: defaults) is SpeakerKitDiarizationProvider)
        defaults.set(true, forKey: DiarizationService.useRemoteKey)
        XCTAssertTrue(DiarizationService.provider(defaults: defaults) is OpenAIDiarizationProvider)
        defaults.set(false, forKey: DiarizationService.useRemoteKey)
        defaults.set(false, forKey: DiarizationService.useSpeakerKitKey)
        XCTAssertTrue(DiarizationService.provider(defaults: defaults) is NemotronDiarizationProvider)
        let old = try JSONDecoder().decode(BackupService.BackupConfiguration.self, from: Data("{}".utf8))
        XCTAssertNil(old.diarizationUseSpeakerKit)
        XCTAssertNil(old.defaultSpeakerID)
        let speakerID = UUID().uuidString
        let saved = BackupService.BackupConfiguration(diarizationUseSpeakerKit: true, defaultSpeakerID: speakerID)
        let decoded = try JSONDecoder().decode(BackupService.BackupConfiguration.self,
            from: JSONEncoder().encode(saved))
        XCTAssertEqual(decoded.diarizationUseSpeakerKit, true)
        XCTAssertEqual(decoded.defaultSpeakerID, speakerID)
    }

    func testMatcherAcceptsCrossSessionSimilarityAndMultipleReferences() {
        let id = UUID()
        let other = UUID()
        // Cosine similarity between [1, 0] and [0.55, 0.835] is ~0.55 (>= 0.50).
        let clusters = [(id: "0", embedding: [Float(1), 0])]
        let refs: [SpeakerEmbeddingMatcher.Reference] = [
            .init(speakerID: id, embedding: [0.2, 0.98]),      // weak sample from noisy session
            .init(speakerID: id, embedding: [0.55, 0.835]),    // better sample from another session
            .init(speakerID: other, embedding: [0.3, 0.954])
        ]
        let matched = SpeakerEmbeddingMatcher.assign(clusters: clusters, references: refs)
        XCTAssertEqual(matched["0"], id)

        // Below threshold (~0.45) must still be rejected.
        let weak = SpeakerEmbeddingMatcher.assign(
            clusters: clusters,
            references: [.init(speakerID: id, embedding: [0.45, 0.893])]
        )
        XCTAssertTrue(weak.isEmpty)
    }

    func testRawTurnsKeepOverlapAndRejectInvalidOrPaddedTimes() {
        let result = DiarizationResult(speakerCount: 5, totalFrames: 900, frameRate: 100, segments: [
            .init(speaker: .speakerId(0), startTime: -1, endTime: 2, frameRate: 100),
            .init(speaker: .multiple([1, 2]), startTime: 1, endTime: 3, frameRate: 100),
            .init(speaker: .noMatch, startTime: 0, endTime: 1, frameRate: 100),
            .init(speaker: .speakerId(3), startTime: 4, endTime: 9, frameRate: 100),
            .init(speaker: .speakerId(4), startTime: .nan, endTime: 2, frameRate: 100)
        ])
        let turns = SpeakerKitDiarizationProvider.rawTurns(in: result, duration: 5)
        XCTAssertEqual(turns.count, 4)
        XCTAssertEqual(Set(turns.map(\.label)), ["0", "1", "2", "3"])
        XCTAssertEqual(turns.first?.start, 0)
        XCTAssertEqual(turns.last?.end, 5)
        let clean = DiarizationService.cleanRanges(start: 0, end: 5, speaker: turns[0], turns: turns)
        XCTAssertEqual(clean, [.init(start: 0, end: 1)])
    }

    /// Downloads the actual Core ML models and checks known-voice compatibility.
    func testActualInferenceAndReferenceRecognition() async throws {
        guard let path = ProcessInfo.processInfo.environment["SPEAKERKIT_TEST_AUDIO"] else {
            throw XCTSkip("Set SPEAKERKIT_TEST_AUDIO to a clean single-speaker clip for actual inference.")
        }
        let url = URL(fileURLWithPath: path)
        let provider = SpeakerKitDiarizationProvider()
        let result = try await provider.diarize(audioURL: url, knownSpeakers: [], progress: { _ in })
        XCTAssertFalse(result.turns.isEmpty)
        XCTAssertTrue(result.turns.allSatisfy { $0.start >= 0 && $0.end > $0.start })
        let id = UUID()
        let refURL = ProcessInfo.processInfo.environment["SPEAKERKIT_TEST_REF"].map { URL(fileURLWithPath: $0) } ?? url
        let recognized = try await provider.diarize(audioURL: url,
            knownSpeakers: [.init(speakerID: id, sampleID: UUID(), name: "Test Voice",
                                 fileURL: refURL, embedding: [1])], progress: { _ in })
        XCTAssertTrue(recognized.turns.contains { $0.speakerID == id },
                      "SpeakerKit must extract its own reference, ignoring the incompatible legacy embedding.")
        XCTAssertTrue(recognized.extractedEmbeddings.isEmpty)
    }
}
