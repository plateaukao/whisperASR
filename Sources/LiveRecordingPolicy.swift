import Foundation

enum LiveRecordingPolicy {
    static let noiseKey = "liveIgnoreSteadyNoise"
    static let refineKey = "refineLiveRecording"
    static let finalizedKey = "liveFinalizedTranslationOnly"
    static let fastTranslationKey = "liveFastTranslation"

    static func useLiveResult(hasResults: Bool, differentModel: Bool, refine: Bool) -> Bool {
        hasResults && (!differentModel || !refine)
    }

    static func translationLimit(count: Int, sealed: Int, advanced: Bool, clean: Bool,
                                 finalizedOnly: Bool, elapsed: TimeInterval, fast: Bool) -> Int? {
        if finalizedOnly { return advanced && clean && sealed > 0 ? sealed : nil }
        return translationDue(sealed: advanced, elapsed: elapsed, fast: fast) ? count : nil
    }

    static func translationDue(sealed: Bool, elapsed: TimeInterval, fast: Bool) -> Bool {
        sealed || elapsed >= (fast ? 2 : 5)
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
