import Foundation

/// Keep the engine, language codes and model files on the same upstream revision.
enum TinyASRModels {
    static let revision = "c2e03f26442ab2e4b9e14c3919a85eede2f86d84"
    static let directory = ModelCatalog.modelDirectory.appendingPathComponent("TinyASR/" + revision)
    static let vad = Pack(file: "silero_vad.onnx", bytes: 1936861, codes: [])

    struct Pack {
        let file: String
        let bytes: Int
        let codes: [String]
        var url: URL { directory.appendingPathComponent(file) }
        var installed: Bool { FileManager.default.fileExists(atPath: url.path) }

        func install() async throws {
            let remote = URL(string: "https://raw.githubusercontent.com/dkaraush/tinyasr/\(revision)/models/\(file).gz")!
            let (archive, response) = try await URLSession.shared.download(from: remote)
            defer { try? FileManager.default.removeItem(at: archive) }
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == bytes else {
                throw TranscriptionError.modelNotFound("Incomplete download for \(file). Please retry.")
            }
            try Task.checkCancellation()
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            let stage = directory.appendingPathComponent(UUID().uuidString)
            defer { try? fm.removeItem(at: stage) }
            try Data().write(to: stage)
            let output = try FileHandle(forWritingTo: stage)
            defer { try? output.close() }
            let gzip = Process()
            gzip.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
            gzip.arguments = ["-dc", archive.path]
            gzip.standardOutput = output
            try gzip.run()
            gzip.waitUntilExit()
            guard gzip.terminationStatus == 0 else {
                throw TranscriptionError.modelNotFound("Could not unpack \(file). Please retry.")
            }
            try Task.checkCancellation()
            if fm.fileExists(atPath: url.path) {
                _ = try fm.replaceItemAt(url, withItemAt: stage)
            } else {
                try fm.moveItem(at: stage, to: url)
            }
        }
    }

    // From tinyasr/web/index.html. Prefer the dedicated Bengali model.
    static let packs = [
        Pack(file: "en-ru-uk.tzf", bytes: 33400935, codes: ["en", "ru", "uk"]),
        Pack(file: "en-es-it-pt.tzf", bytes: 32201841, codes: ["es", "it", "pt"]),
        Pack(file: "uz.tzf", bytes: 34192850, codes: ["uz-Latn", "uz-Latin-Russian", "uz-Cyrl"]),
        Pack(file: "fa.tzf", bytes: 35815700, codes: ["fa"]),
        Pack(file: "en-km.tzf", bytes: 30127841, codes: ["km"]),
        Pack(file: "ar.tzf", bytes: 31288207, codes: ["ar", "ar-EG", "ar-Levantine", "ar-Gulf", "ar-IQ", "ar-MA", "ar-DZ", "ar-TN", "ar-LY", "ar-SD", "ar-YE", "ar-MR"]),
        Pack(file: "id-ms.tzf", bytes: 31307751, codes: ["id", "ms"]),
        Pack(file: "fr-de.tzf", bytes: 32274593, codes: ["fr", "de"]),
        Pack(file: "zh.tzf", bytes: 37248441, codes: ["zh-Hans", "zh-Hant"]),
        Pack(file: "tr-az.tzf", bytes: 31313514, codes: ["tr", "az"]),
        Pack(file: "hi-mr-ur.tzf", bytes: 31845599, codes: ["hi", "hi-Deva", "mr", "mr-Deva", "ur"]),
        Pack(file: "pl-cs-sk.tzf", bytes: 31813790, codes: ["pl", "cs", "sk"]),
        Pack(file: "bg-sr-hr-bs-sl-mk.tzf", bytes: 36792926, codes: ["bg", "sr", "sr_latn", "hr", "bs", "sl", "mk"]),
        Pack(file: "ko.tzf", bytes: 37771646, codes: ["ko"]),
        Pack(file: "vi.tzf", bytes: 36794081, codes: ["vi"]),
        Pack(file: "nl-sv-no-da-is-af.tzf", bytes: 38278216, codes: ["nl", "sv", "no-Bokmål", "no-Nynorsk", "da", "is", "af"]),
        Pack(file: "ja.tzf", bytes: 38764152, codes: ["ja", "ja-Hira", "ja-Kana"]),
        Pack(file: "he.tzf", bytes: 37799563, codes: ["he"]),
        Pack(file: "kk-ky.tzf", bytes: 37766871, codes: ["kk", "ky"]),
        Pack(file: "th-lo.tzf", bytes: 36804890, codes: ["th", "lo"]),
        Pack(file: "my.tzf", bytes: 35838550, codes: ["my"]),
        Pack(file: "gu-bn-pa-si-or-as.tzf", bytes: 38290793, codes: ["gu", "pa", "si", "or", "as"]),
        Pack(file: "ta-te-kn-ml.tzf", bytes: 38749394, codes: ["ta", "te", "kn", "ml"]),
        Pack(file: "hu-fi-et.tzf", bytes: 37774766, codes: ["hu", "fi", "et"]),
        Pack(file: "ro-sq.tzf", bytes: 36809390, codes: ["ro", "sq"]),
        Pack(file: "el.tzf", bytes: 35845004, codes: ["el"]),
        Pack(file: "ka-hy.tzf", bytes: 36813389, codes: ["ka", "hy"]),
        Pack(file: "yue.tzf", bytes: 39728127, codes: ["yue"]),
        Pack(file: "lt-lv.tzf", bytes: 36807639, codes: ["lt", "lv"]),
        Pack(file: "ku.tzf", bytes: 36787172, codes: ["ku-Kurmanji", "ku-Sorani"]),
        Pack(file: "tt-ba.tzf", bytes: 37754690, codes: ["tt", "ba"]),
        Pack(file: "mn.tzf", bytes: 36715471, codes: ["mn"]),
        Pack(file: "tg.tzf", bytes: 36742404, codes: ["tg"]),
        Pack(file: "tk.tzf", bytes: 36778359, codes: ["tk"]),
        Pack(file: "am.tzf", bytes: 36730123, codes: ["am"]),
        Pack(file: "be.tzf", bytes: 36771925, codes: ["be"]),
        Pack(file: "bn.tzf", bytes: 35834382, codes: ["bn"]),
    ]

    static func pack(for code: String) throws -> Pack {
        guard let pack = packs.first(where: { $0.codes.contains(code) }) else {
            throw TranscriptionError.modelNotFound("Choose a supported TinyASR language.")
        }
        return pack
    }

    static let languages = packs.flatMap(\.codes).sorted { name($0).localizedStandardCompare(name($1)) == .orderedAscending }
    static let initialCode = (Locale.current.language.languageCode?.identifier)
        .flatMap { languages.contains($0) ? $0 : nil } ?? "en"

    static func name(_ code: String) -> String {
        switch code {
        case "zh-Hans": return "Chinese (Simplified)"
        case "zh-Hant": return "Chinese (Traditional)"
        case "yue": return "Cantonese"
        case "sr_latn": return "Serbian (Latin)"
        case "sr": return "Serbian (Cyrillic)"
        case "uz-Latin-Russian": return "Uzbek (Latin with Russian)"
        default:
            let base = String(code.prefix(while: { $0 != "-" }))
            let name = Locale.current.localizedString(forLanguageCode: base) ?? base
            return code == base ? name : "\(name) (\(code.dropFirst(base.count + 1)))"
        }
    }

    static func prepare(_ code: String, repair: Bool = false) async throws {
        let model = try pack(for: code)
        for file in [vad, model] where repair || !file.installed {
            try await file.install()
        }
        try Task.checkCancellation()
        _ = try TinyASREngine(language: code)
    }
}
