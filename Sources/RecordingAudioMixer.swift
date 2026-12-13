import Foundation
import Accelerate

/// A bounded, timestamped 48 kHz timeline. Owned by the recorder's serial audio queue.
/// Missing input is silence; late input is trimmed instead of shifting subsequent speech.
struct RecordingAudioMixer {
    static let sampleRate = 48_000
    static let blockSize = 960
    private static let capacity = sampleRate * 5

    enum Source { case system, microphone }

    private struct Segment {
        let start: Int
        let samples: [Float]
        var end: Int { start + samples.count }
    }

    private var system: [Segment] = []
    private var microphone: [Segment] = []
    private var scratch = [Float](repeating: 0, count: blockSize)
    private var gain: Float = 1
    private(set) var nextFrame = 0

    mutating func append(_ samples: [Float], at time: TimeInterval, source: Source) {
        guard time.isFinite, !samples.isEmpty else { return }
        let position = (time * Double(Self.sampleRate)).rounded()
        guard position > Double(nextFrame - Self.capacity),
              position < Double(nextFrame + Self.capacity) else { return }
        let start = Int(position)
        let lower = max(start, nextFrame)
        let upper = min(start + samples.count, nextFrame + Self.capacity)
        guard upper > lower else { return }
        let clipped = lower == start && upper == start + samples.count
            ? samples : Array(samples[(lower - start)..<(upper - start)])
        let segment = Segment(start: lower, samples: clipped)
        switch source {
        case .system: system.append(segment)
        case .microphone: microphone.append(segment)
        }
    }

    private static func copy(_ track: [Segment], from start: Int, to end: Int, into output: inout [Float]) {
        for segment in track {
            let lower = max(start, segment.start)
            let upper = min(end, segment.end)
            guard upper > lower else { continue }
            for frame in lower..<upper {
                let sample = segment.samples[frame - segment.start]
                output[frame - start] = sample.isFinite ? sample : 0
            }
        }
    }

    mutating func render(frameCount: Int) -> [Float] {
        precondition(frameCount > 0 && frameCount <= Self.blockSize)
        let end = nextFrame + frameCount
        var result = [Float](repeating: 0, count: frameCount)
        // Last callback wins within a track. Only a second source needs scratch storage.
        Self.copy(system.isEmpty ? microphone : system, from: nextFrame, to: end, into: &result)
        if !system.isEmpty && !microphone.isEmpty {
            vDSP_vclr(&scratch, 1, vDSP_Length(frameCount))
            Self.copy(microphone, from: nextFrame, to: end, into: &scratch)
            result.withUnsafeMutableBufferPointer { buffer in
                vDSP_vadd(buffer.baseAddress!, 1, scratch, 1, buffer.baseAddress!, 1, vDSP_Length(frameCount))
            }
        }
        // Block lookahead prevents clipping without flattening the waveform.
        // Recover gain over roughly half a second to avoid abrupt level jumps.
        let peak = vDSP.maximumMagnitude(result)
        let requiredGain: Float = peak > 0.98 ? 0.98 / peak : 1
        gain = min(requiredGain, gain + Float(frameCount) / Float(Self.sampleRate / 2))
        if gain != 1 { vDSP.multiply(gain, result, result: &result) }
        nextFrame = end
        system.removeAll { $0.end <= end }
        microphone.removeAll { $0.end <= end }
        return result
    }
}
