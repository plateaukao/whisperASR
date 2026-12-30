import Foundation
import Observation

/// Owned by AppState on the main actor. A pass can replace only the draft
/// and (after a forced cut) the one-second overlap. Never publish the array.
@Observable
final class LiveTranscript {
    @Observable
    final class Row {
        var segment: TranscriptionSegment
        var translation = ""
        var source: String { segment.text.trimmingCharacters(in: .whitespaces) }
        init(_ segment: TranscriptionSegment) { self.segment = segment }
    }

    struct Batch {
        let start: Int
        let texts: [String]
        let context: [(original: String, translated: String)]
    }

    @ObservationIgnored private var rows: [Row] = []
    private(set) var count = 0
    private(set) var translationRevision = 0
    private(set) var sealedCount = 0
    private var translationCursor = 0
    private var skippedThrough = 0
    private var checkpointStart = 0
    private var checkpointCount = 0

    func row(_ index: Int) -> Row? { rows.indices.contains(index) ? rows[index] : nil }

    /// Flatten only for the completed item.
    var segments: [TranscriptionSegment] { rows.map(\.segment) }
    var translations: [String] {
        var result = rows.map(\.translation)
        while result.last == "" { result.removeLast() }
        return result
    }

    func update(_ tail: [TranscriptionSegment], overlapStart: Double? = nil, seal: Bool) {
        var start = sealedCount
        if let overlapStart {
            while start > 0 && rows[start - 1].segment.start >= overlapStart { start -= 1 }
        }
        var index = start
        for segment in tail {
            var text = segment.text
            if overlapStart != nil && index > 0 {
                text = AppState.trimOverlap(previous: rows[index - 1].segment.text, current: text)
            }
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            let next = text == segment.text ? segment : TranscriptionSegment(
                start: segment.start, end: segment.end, text: text,
                words: WordTiming.retainedSuffix(segment.words, text: text))
            if index == rows.count {
                rows.append(Row(next))
                checkpointStart = min(checkpointStart, index)
            } else if rows[index].segment != next {
                if rows[index].segment.text != next.text {
                    rows[index].translation = ""
                    translationCursor = min(translationCursor, index)
                }
                rows[index].segment = next
                checkpointStart = min(checkpointStart, index)
            }
            index += 1
        }
        if index < rows.count {
            rows.removeLast(rows.count - index)
            checkpointStart = min(checkpointStart, index)
            translationCursor = min(translationCursor, index)
            skippedThrough = min(skippedThrough, index)
        }
        if count != index { count = index }
        sealedCount = seal ? index : start
    }

    func skipThroughCurrent() {
        skippedThrough = count
        translationCursor = count
    }

    func batch(through limit: Int) -> Batch? {
        let end = min(limit, count)
        translationCursor = max(translationCursor, skippedThrough)
        while translationCursor < end && !rows[translationCursor].translation.isEmpty {
            translationCursor += 1
        }
        let start = translationCursor
        guard start < end else { return nil }
        let context: [(String, String)] = rows[max(0, start - 2)..<start].compactMap {
            $0.translation.isEmpty ? nil : ($0.source, $0.translation)
        }
        return Batch(start: start, texts: rows[start..<end].map(\.source), context: context)
    }

    func apply(_ values: [String], to batch: Batch) {
        for (offset, value) in values.prefix(batch.texts.count).enumerated() {
            let index = batch.start + offset
            guard index >= skippedThrough, index < count, rows[index].source == batch.texts[offset] else { continue }
            if rows[index].translation != value {
                rows[index].translation = value
                checkpointStart = min(checkpointStart, index)
                translationRevision += 1
            }
        }
    }

    func checkpoint(language: String?) -> LiveRecoveryStore.Snapshot? {
        guard checkpointStart < count || checkpointCount != count else { return nil }
        let start = checkpointStart
        checkpointStart = count
        checkpointCount = count
        return .init(offset: start, segments: rows[start...].map(\.segment),
                     translatedSegments: rows[start...].map(\.translation), translationLanguage: language)
    }
}

extension LiveTranscript {
    /// TinyASR's partial replaces only the uncommitted suffix. Paragraph rewriting is disabled.
    func applyTinyASR(_ events: [TinyASREngine.Event], finishing: Bool) {
        for event in events {
            switch event.type {
            case "commit":
                if let segment = TinyASREngine.segment(event.words ?? [], afterText: sealedCount > 0) {
                    update([segment], seal: true)
                }
            case "partial":
                let words = (event.open ?? []) + (event.tail ?? [])
                let segment = TinyASREngine.segment(words, afterText: sealedCount > 0)
                update(segment.map { [$0] } ?? [], seal: false)
            default: break
            }
        }
        if finishing { update([], seal: true) }
    }
}
