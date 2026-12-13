import Foundation

/// Exports and restores app configuration as a single portable JSON file, so a
/// user moving to a new Mac can carry over their settings.
///
/// Configuration is the only thing that lives outside the Recordings,
/// Transcriptions and Speakers folders. The user copies those folders manually
/// (Speakers carries the voice library and its enrollment clips); the
/// transcripts themselves come straight from the copied Transcriptions folder
/// (read by `TranscriptionStore.loadAll()`), and each recording's audio link is
/// auto-repaired on load by `TranscriptionStore.resolveRecordingURL` — which
/// re-links by filename when the stored absolute path (with the old username)
/// no longer resolves. So the backup deliberately does *not* duplicate
/// transcription metadata; it only carries the settings.
enum BackupService {

    /// Bumped only if the on-disk schema changes incompatibly.
    static let formatVersion = 1

    // MARK: - DTOs

    struct BackupFile: Codable {
        var version: Int
        var createdAt: Date
        var appVersion: String?
        var configuration: BackupConfiguration
    }

    /// Every persisted UserDefaults setting. All optional so a future/older
    /// backup that omits a key simply leaves the current value untouched.
    struct BackupConfiguration: Codable {
        var transcriptFontSize: String?
        var selectedModelFile: String?
        var modelPath: String?
        var targetLanguage: String?
        var translationEndpoint: String?
        var translationModel: String?
        var translationAPIKey: String?
        var ignoreNoise: Bool?
        var refineLive: Bool?
        var finalizedOnly: Bool?
        var fastTranslation: Bool?
        var liveTranslationPref: Bool?
        var recentRecordingApps: [String]?
        var recordingSource: String?
        var recordingAppBundleID: String?
        var recordingAppBundleIDs: [String]?
        var recordingIncludeMicrophone: Bool?
        /// Meeting-minutes prompts as their raw JSON (the UserDefaults blob).
        var minutesPromptsJSON: String?
        var selectedMinutesPromptID: String?
        var minutesContextTokens: Int?
        var diarizationUseRemote: Bool?
        var diarizationUseOffline: Bool?
        var diarizationUseNemotron: Bool?
        var diarizationUseSpeakerKit: Bool?
        var defaultSpeakerID: String?
        var transcriptionExportFolderPath: String?
    }

    // MARK: - Export

    static func makeBackup() -> BackupFile {
        let d = UserDefaults.standard
        let config = BackupConfiguration(
            transcriptFontSize: d.string(forKey: "transcriptFontSize"),
            selectedModelFile: d.string(forKey: "selectedModelFile"),
            modelPath: d.string(forKey: "modelPath"),
            targetLanguage: d.string(forKey: "targetLanguage"),
            translationEndpoint: d.string(forKey: "translationEndpoint"),
            translationModel: d.string(forKey: "translationModel"),
            translationAPIKey: d.string(forKey: "translationAPIKey"),
            ignoreNoise: d.object(forKey: LiveRecordingPolicy.noiseKey) as? Bool,
            refineLive: d.object(forKey: LiveRecordingPolicy.refineKey) as? Bool,
            finalizedOnly: d.object(forKey: LiveRecordingPolicy.finalizedKey) as? Bool,
            fastTranslation: d.object(forKey: LiveRecordingPolicy.fastTranslationKey) as? Bool,
            liveTranslationPref: d.object(forKey: "liveTranslationPref") == nil
                ? nil : d.bool(forKey: "liveTranslationPref"),
            recentRecordingApps: d.stringArray(forKey: "recentRecordingApps"),
            recordingSource: d.string(forKey: "recordingSource"),
            recordingAppBundleID: d.string(forKey: "recordingAppBundleID"),
            recordingAppBundleIDs: d.stringArray(forKey: "recordingAppBundleIDs"),
            recordingIncludeMicrophone: d.object(forKey: "recordingIncludeMicrophone") as? Bool,
            minutesPromptsJSON: d.data(forKey: MinutesPromptStore.promptsKey)
                .flatMap { String(data: $0, encoding: .utf8) },
            selectedMinutesPromptID: d.string(forKey: MinutesPromptStore.selectedKey),
            minutesContextTokens: d.object(forKey: MinutesPromptStore.contextTokensKey) == nil
                ? nil : d.integer(forKey: MinutesPromptStore.contextTokensKey),
            diarizationUseRemote: d.object(forKey: DiarizationService.useRemoteKey) == nil
                ? nil : d.bool(forKey: DiarizationService.useRemoteKey),
            diarizationUseOffline: d.object(forKey: DiarizationService.useOfflineKey) == nil
                ? nil : d.bool(forKey: DiarizationService.useOfflineKey),
            diarizationUseNemotron: d.object(forKey: DiarizationService.useNemotronKey) == nil
                ? nil : d.bool(forKey: DiarizationService.useNemotronKey),
            diarizationUseSpeakerKit: d.object(forKey: DiarizationService.useSpeakerKitKey) == nil
                ? nil : d.bool(forKey: DiarizationService.useSpeakerKitKey),
            defaultSpeakerID: d.string(forKey: SpeakerLibrary.defaultSpeakerIDKey),
            transcriptionExportFolderPath: d.string(forKey: TranscriptionStore.exportFolderPathKey)
        )

        return BackupFile(
            version: formatVersion,
            createdAt: Date(),
            appVersion: Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String,
            configuration: config
        )
    }

    static func encode(_ backup: BackupFile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return try encoder.encode(backup)
    }

    static func decode(_ data: Data) throws -> BackupFile {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(BackupFile.self, from: data)
    }

    // MARK: - Restore

    /// Writes the backed-up configuration back to UserDefaults. Touches
    /// ModelManager and UserDefaults, so it runs on the main actor. Only keys
    /// present in the backup are written, so missing keys leave the current
    /// value intact.
    @MainActor
    static func restore(_ backup: BackupFile) {
        let c = backup.configuration
        let d = UserDefaults.standard
        func set(_ value: String?, _ key: String) {
            if let value { d.set(value, forKey: key) }
        }
        set(c.transcriptFontSize, "transcriptFontSize")
        set(c.selectedModelFile, "selectedModelFile")
        set(c.modelPath, "modelPath")
        set(c.targetLanguage, "targetLanguage")
        set(c.translationEndpoint, "translationEndpoint")
        set(c.translationModel, "translationModel")
        set(c.translationAPIKey, "translationAPIKey")
        if let value = c.ignoreNoise { d.set(value, forKey: LiveRecordingPolicy.noiseKey) }
        if let value = c.refineLive { d.set(value, forKey: LiveRecordingPolicy.refineKey) }
        if let value = c.finalizedOnly { d.set(value, forKey: LiveRecordingPolicy.finalizedKey) }
        if let value = c.fastTranslation { d.set(value, forKey: LiveRecordingPolicy.fastTranslationKey) }
        if let pref = c.liveTranslationPref { d.set(pref, forKey: "liveTranslationPref") }
        if let apps = c.recentRecordingApps { d.set(apps, forKey: "recentRecordingApps") }
        set(c.recordingSource, "recordingSource")
        set(c.recordingAppBundleID, "recordingAppBundleID")
        if let ids = c.recordingAppBundleIDs { d.set(ids, forKey: "recordingAppBundleIDs") }
        if let mic = c.recordingIncludeMicrophone { d.set(mic, forKey: "recordingIncludeMicrophone") }
        if let prompts = c.minutesPromptsJSON?.data(using: .utf8) {
            d.set(prompts, forKey: MinutesPromptStore.promptsKey)
        }
        set(c.selectedMinutesPromptID, MinutesPromptStore.selectedKey)
        if let tokens = c.minutesContextTokens { d.set(tokens, forKey: MinutesPromptStore.contextTokensKey) }
        if let remote = c.diarizationUseRemote { d.set(remote, forKey: DiarizationService.useRemoteKey) }
        if let speakerKit = c.diarizationUseSpeakerKit { d.set(speakerKit, forKey: DiarizationService.useSpeakerKitKey) }
        if let nemotron = c.diarizationUseNemotron { d.set(nemotron, forKey: DiarizationService.useNemotronKey) }
        if let offline = c.diarizationUseOffline { d.set(offline, forKey: DiarizationService.useOfflineKey) }
        set(c.defaultSpeakerID, SpeakerLibrary.defaultSpeakerIDKey)
        set(c.transcriptionExportFolderPath, TranscriptionStore.exportFolderPathKey)
        MinutesPromptStore.shared.reloadFromDefaults()

        // ModelManager caches the selection in a stored property; nudge it so the
        // toolbar/Settings reflect the restored choice. refresh() will clear it
        // again if that model isn't downloaded on this Mac yet — which is correct,
        // and it re-selects automatically once the model is downloaded.
        if let sel = c.selectedModelFile {
            ModelManager.shared.selectedFileName = sel
        }
        ModelManager.shared.refresh()
    }
}
