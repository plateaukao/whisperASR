import Foundation

enum LiveRecordingPolicy {
    static let noiseKey = "liveIgnoreSteadyNoise"
    static let refineKey = "refineLiveRecording"
    static let fastTranslationKey = "liveFastTranslation"

    static func useLiveResult(hasResults: Bool, differentModel: Bool, refine: Bool) -> Bool {
        hasResults && (!differentModel || !refine)
    }

    static func translationDue(sealed: Bool, elapsed: TimeInterval, fast: Bool) -> Bool {
        sealed || elapsed >= (fast ? 2 : 5)
    }

    // A timed-out draft must not be displayed beside revised final text.
    static func alignedTranslations(_ segments: [TranscriptionSegment], sources: [String],
                                    translations: [String]) -> [String] {
        let count = min(segments.count, sources.count, translations.count)
        let aligned = (0..<count).map { i in
            sources[i] == segments[i].text.trimmingCharacters(in: .whitespaces) ? translations[i] : ""
        }
        return aligned.allSatisfy(\.isEmpty) ? [] : aligned
    }

    static func translationSuffix(_ segments: [TranscriptionSegment], existing: [String],
                                  existingSourceTexts: [String], sealCounts: [Int],
                                  threshold: Int) -> ([String], Int) {
        // Preserve the sealed prefix, including deliberately skipped speech.
        // Trim and compare only provisional text.
        let start = min(sealCounts.firstIndex { $0 < threshold } ?? sealCounts.count,
                        existing.count, existingSourceTexts.count, segments.count)
        var texts = Array(existingSourceTexts.prefix(start))
        texts.append(contentsOf: segments.dropFirst(start).map { $0.text.trimmingCharacters(in: .whitespaces) })
        var dirtyIndex = start
        while dirtyIndex < min(existing.count, existingSourceTexts.count, texts.count),
              !existing[dirtyIndex].isEmpty, texts[dirtyIndex] == existingSourceTexts[dirtyIndex] {
            dirtyIndex += 1
        }

        return (texts, dirtyIndex)
    }

    // Conservative, opt-in gate for quiet, steady fan/hiss. Compare 20 ms
    // frames against the local noise floor. Any transient keeps the whole batch.
    static func isSteadyNoise(_ samples: ArraySlice<Float>) -> Bool {
        guard samples.count >= 8000 else { return false }
        var minimum = Float.infinity
        var maximum: Float = 0
        var start = samples.startIndex
        while start < samples.endIndex {
            let end = min(start + 320, samples.endIndex)
            var sum: Float = 0
            for sample in samples[start..<end] { sum += sample * sample }
            let power = sum / Float(end - start)
            minimum = min(minimum, power)
            maximum = max(maximum, power)
            if maximum > 0.01 * 0.01 || maximum > minimum * 1.8 { return false }
            start = end
        }
        return true
    }
}

/// Serialize saves and removal so a slow write can never resurrect a finished session.
final class LiveRecoveryStore: @unchecked Sendable {
    struct Snapshot: Equatable {
        let segments: [TranscriptionSegment]
        let translatedSegments: [String]
        let translationLanguage: String?
    }

    private let queue = DispatchQueue(label: "com.whisperasr.live-recovery", qos: .utility)
    private let url: URL
    private var saved: Snapshot?

    init(url: URL) { self.url = url }

    func save(_ snapshot: Snapshot) {
        queue.async {
            guard snapshot != self.saved, !snapshot.segments.isEmpty || self.saved != nil else { return }
            let data = LiveRecoveryData(segments: snapshot.segments,
                                        fullText: snapshot.segments.map(\.text).joined(),
                                        translatedSegments: snapshot.translatedSegments,
                                        translationLanguage: snapshot.translationLanguage, savedAt: Date())
            do {
                try FileManager.default.createDirectory(at: self.url.deletingLastPathComponent(),
                                                        withIntermediateDirectories: true)
                try JSONEncoder().encode(data).write(to: self.url, options: .atomic)
                self.saved = snapshot
            } catch {
                // Leave saved unchanged to retry on the next checkpoint.
                print("[Recovery] Failed to save live checkpoint: \(error.localizedDescription)")
            }
        }
    }

    func load() -> LiveRecoveryData? {
        queue.sync {
            guard let data = try? Data(contentsOf: url) else { return nil }
            return try? JSONDecoder().decode(LiveRecoveryData.self, from: data)
        }
    }

    func remove() {
        queue.sync {
            saved = nil
            try? FileManager.default.removeItem(at: url)
        }
    }
}

struct LiveRecoveryData: Codable {
    let segments: [TranscriptionSegment]
    let fullText: String
    let translatedSegments: [String]
    let translationLanguage: String?
    let savedAt: Date
}
