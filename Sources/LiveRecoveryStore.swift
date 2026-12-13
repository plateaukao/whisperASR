import Foundation

/// Serialize saves and removal so a slow write can never resurrect a finished session.
final class LiveRecoveryStore: @unchecked Sendable {
    struct Snapshot: Codable, Equatable {
        var offset = 0
        let segments: [TranscriptionSegment]
        let translatedSegments: [String]
        let translationLanguage: String?
    }

    private struct Entry: Codable {
        let patch: Snapshot
        let savedAt: Date
    }

    private let queue = DispatchQueue(label: "com.whisperasr.live-recovery", qos: .utility)
    private let url: URL
    private var pending: [Snapshot] = []
    private var saved: Snapshot?
    private var committedBytes: UInt64 = 0

    init(url: URL) { self.url = url }

    func save(_ snapshot: Snapshot) {
        queue.async {
            if snapshot != (self.pending.last ?? self.saved),
               !snapshot.segments.isEmpty || self.saved != nil || !self.pending.isEmpty {
                self.pending.append(snapshot)
            }
            self.flush()
        }
    }

    func retry() { queue.async { self.flush() } }

    // Each newline commits one suffix replacement. Retry from the last complete
    // record after a short write. The first checkpoint starts a new session.
    private func flush() {
        while let patch = pending.first {
            do {
                var data = try JSONEncoder().encode(Entry(patch: patch, savedAt: Date()))
                data.append(10)
                if committedBytes == 0 {
                    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
                                                            withIntermediateDirectories: true)
                    try data.write(to: url, options: .atomic)
                } else {
                    let file = try FileHandle(forWritingTo: url)
                    defer { try? file.close() }
                    try file.truncate(atOffset: committedBytes)
                    try file.seek(toOffset: committedBytes)
                    try file.write(contentsOf: data)
                }
                committedBytes += UInt64(data.count)
                saved = pending.removeFirst()
            } catch {
                print("[Recovery] Failed to save live checkpoint: \(error.localizedDescription)")
                return
            }
        }
    }

    func load() -> LiveRecoveryData? {
        queue.sync {
            guard let data = try? Data(contentsOf: url) else { return nil }
            let decoder = JSONDecoder()
            // Older releases stored a single JSON object.
            if let legacy = try? decoder.decode(LiveRecoveryData.self, from: data) { return legacy }
            var segments: [TranscriptionSegment] = []
            var translations: [String] = []
            var last: Entry?
            for line in data.split(separator: 10) {
                guard let entry = try? decoder.decode(Entry.self, from: line),
                      (0...segments.count).contains(entry.patch.offset) else { break }
                let patch = entry.patch
                segments.replaceSubrange(patch.offset..., with: patch.segments)
                translations.replaceSubrange(patch.offset..., with: patch.translatedSegments.prefix(patch.segments.count))
                if translations.count < segments.count {
                    translations += Array(repeating: "", count: segments.count - translations.count)
                }
                last = entry
            }
            guard let last else { return nil }
            while translations.last == "" { translations.removeLast() }
            return LiveRecoveryData(segments: segments, fullText: segments.map(\.text).joined(),
                translatedSegments: translations, translationLanguage: translations.isEmpty ? nil : last.patch.translationLanguage,
                savedAt: last.savedAt)
        }
    }

    func remove() {
        queue.sync {
            pending.removeAll()
            committedBytes = 0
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
