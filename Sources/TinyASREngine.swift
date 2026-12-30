import CTinyASR
import Foundation

/// Confined to one background task. Every recording owns its model and decoder.
final class TinyASREngine {
    private let model: OpaquePointer
    private let language: String
    private var session: OpaquePointer?

    init(language: String) throws {
        let pack = try TinyASRModels.pack(for: language)
        var error = [CChar](repeating: 0, count: 512)
        guard let loaded = tinyasr_load_file(pack.url.path, TinyASRModels.vad.url.path, &error, 512) else {
            throw TranscriptionError.modelNotFound("TinyASR: " + String(cString: error))
        }
        guard (0..<tinyasr_lang_count(loaded)).contains(where: { i in
            tinyasr_lang(loaded, i).map { String(cString: $0).caseInsensitiveCompare(language) == .orderedSame } ?? false
        }) else {
            tinyasr_free(loaded)
            throw TranscriptionError.modelNotFound("This TinyASR pack does not support \(language).")
        }
        self.model = loaded
        self.language = language
    }

    deinit {
        if let session { tinyasr_session_free(session) }
        tinyasr_free(model)
    }

    struct Word: Decodable {
        let text: String
        let start: Double
        let end: Double
        let join: Bool?
    }

    struct Event: Decodable {
        let type: String
        let words: [Word]?
        let open: [Word]?
        let tail: [Word]?
    }

    /// Keep a space on the following word, unless the model explicitly joins it.
    static func segment(_ words: [Word], afterText: Bool) -> TranscriptionSegment? {
        guard let first = words.first, let last = words.last else { return nil }
        let timed = words.enumerated().map { index, word in
            let space = (index > 0 || afterText) && word.join != true
            return TranscriptionWord(start: word.start, end: word.end, text: (space ? " " : "") + word.text)
        }
        return TranscriptionSegment(start: first.start, end: last.end,
                                    text: timed.map(\.text).joined(), words: timed)
    }

    func stream(_ samples: [Float], finishing: Bool) throws -> [Event] {
        if session == nil {
            var error = [CChar](repeating: 0, count: 512)
            session = tinyasr_session_new(model, language, nil, 0, 0, &error, 512)
            if session == nil { throw TranscriptionError.processFailed(String(cString: error)) }
        }
        func read(_ value: UnsafePointer<CChar>?) throws -> [Event] {
            guard let value else { throw TranscriptionError.processFailed("Missing TinyASR output.") }
            return try JSONDecoder().decode([Event].self, from: Data(bytes: value, count: strlen(value)))
        }
        var events = [Event]()
        if !samples.isEmpty {
            events = try samples.withUnsafeBufferPointer {
                try read(tinyasr_session_push(session, $0.baseAddress, $0.count))
            }
        }
        if finishing { events += try read(tinyasr_session_finish(session)) }
        return events
    }

    func transcribe(_ samples: [Float], progress: @Sendable (Double) -> Void) throws -> TranscriptionResult {
        var error = [CChar](repeating: 0, count: 512)
        guard let file = tinyasr_file_new(model, language, 0, &error, 512) else {
            throw TranscriptionError.processFailed(String(cString: error))
        }
        defer { tinyasr_file_free(file) }
        var segments = [TranscriptionSegment]()
        func drain() throws {
            while let raw = tinyasr_file_next(file) {
                try Task.checkCancellation()
                let words = try JSONDecoder().decode([Word].self, from: Data(bytes: raw, count: strlen(raw)))
                if let segment = Self.segment(words, afterText: !segments.isEmpty) { segments.append(segment) }
            }
        }
        try samples.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            for start in stride(from: 0, to: buffer.count, by: 80000) {
                try Task.checkCancellation()
                let count = min(80000, buffer.count - start)
                tinyasr_file_push(file, base + start, count)
                try drain()
                progress(min(0.99, Double(start + count) / Double(buffer.count)))
            }
        }
        tinyasr_file_finish(file)
        try drain()
        progress(1)
        return TranscriptionResult(text: segments.map(\.text).joined(), segments: segments, detectedLanguage: language)
    }
}
