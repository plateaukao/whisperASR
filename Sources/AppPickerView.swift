import SwiftUI
import ScreenCaptureKit

struct AppPickerView: View {
    @Environment(AppState.self) var appState
    @Environment(AudioRecorder.self) var recorder
    @Environment(\.dismiss) var dismiss
    @Environment(\.openWindow) var openWindow
    @State private var showRetry = false
    @State private var searchText = ""
    @State private var isMultiSelectMode = false
    @State private var suppressNextTap = false
    @State private var modelManager = ModelManager.shared
    @AppStorage("liveTranslationPref") private var liveTranslationPref = false

    @AppStorage("useTinyASRForMeetings") private var useTinyASR = false
    @AppStorage("tinyASRMeetingLanguage") private var spokenLanguage = TinyASRModels.initialCode
    @State private var readyLanguage: String?
    @State private var checkingLanguage = false
    @State private var preparationError: String?
    @State private var downloadRequest: String?
    @State private var attempt = 0

    private var meetingOptions: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Transcription", selection: $useTinyASR) {
                Text("Use app settings").tag(false)
                Text("TinyASR").tag(true)
            }
            .pickerStyle(.segmented)
            if useTinyASR {
                Picker("Spoken language", selection: $spokenLanguage) {
                    ForEach(TinyASRModels.languages, id: \.self) { code in
                        Text(TinyASRModels.name(code)).tag(code)
                    }
                }
                if checkingLanguage {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text(downloadRequest == nil ? "Checking model…" : "Preparing model…")
                    }
                } else if readyLanguage == spokenLanguage {
                    Label("Ready offline", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.secondary)
                } else if let pack = try? TinyASRModels.pack(for: spokenLanguage) {
                    let bytes = pack.bytes + (TinyASRModels.vad.installed ? 0 : TinyASRModels.vad.bytes)
                    Button(preparationError == nil ? "Download model (\(bytes / 1_000_000) MB)" : "Retry download") {
                        downloadRequest = spokenLanguage
                        attempt += 1
                    }
                    if let preparationError {
                        Text(preparationError).foregroundStyle(.red).fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
        .font(.callout)
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .onDisappear { downloadRequest = nil }
        .onChange(of: spokenLanguage) { _, _ in downloadRequest = nil }
        .onChange(of: useTinyASR) { _, _ in downloadRequest = nil }
        .task(id: [useTinyASR ? spokenLanguage : "", downloadRequest ?? "", String(attempt)]) {
            let code = spokenLanguage
            readyLanguage = nil
            checkingLanguage = false
            preparationError = nil
            guard useTinyASR else { return }
            guard let pack = try? TinyASRModels.pack(for: code) else {
                spokenLanguage = TinyASRModels.initialCode
                return
            }
            let requested = downloadRequest == code
            guard requested || (pack.installed && TinyASRModels.vad.installed) else { return }
            checkingLanguage = true
            do {
                try await TinyASRModels.prepare(code, repair: requested && pack.installed && TinyASRModels.vad.installed)
                try Task.checkCancellation()
                readyLanguage = code
            } catch {
                guard !Task.isCancelled else { return }
                preparationError = error.localizedDescription
            }
            checkingLanguage = false
        }
    }

    var body: some View {
        @Bindable var appState = appState
        @Bindable var recorder = recorder
        return VStack(spacing: 0) {
            switch recorder.state {
            case .idle, .loading:
                loadingContent
            case .ready:
                pickerContent
            case .starting:
                ProgressView("Starting recording…")
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .permissionDenied:
                permissionDeniedContent
            default:
                Color.clear.onAppear { dismiss() }
            }
        }
        .frame(
            minWidth: 360, idealWidth: 420, maxWidth: .infinity,
            minHeight: 480, idealHeight: 520, maxHeight: .infinity
        )
        .background(WindowPositioner())
        .onChange(of: appState.enableLiveTranscription) { _, newValue in
            if !newValue { appState.enableLiveTranslation = false }
        }
        .onChange(of: recorder.state) { _, state in
            if state == .ready && recorder.selectedApps.count > 1 {
                isMultiSelectMode = true
            } else if state == .recording {
                openWindow(id: "recording")
                dismiss()
            }
        }
        .onAppear {
            recorder.prepareAppPicker()
            if recorder.selectedApps.count > 1 {
                isMultiSelectMode = true
            }
            appState.enableLiveTranslation = liveTranslationPref
            modelManager.refresh()
        }
    }

    // MARK: - Loading

    private var loadingContent: some View {
        VStack(spacing: 12) {
            ProgressView()
                .scaleEffect(1.2)
            Text("Loading applications...")
                .foregroundStyle(.secondary)
            HStack {
                Button("Cancel") {
                    recorder.cancelAppPicker()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                if showRetry {
                    Button("Try Again") {
                        recorder.prepareAppPicker(retry: true)
                    }
                }
            }
        }
        .task {
            showRetry = false
            do {
                try await Task.sleep(for: .seconds(5))
                showRetry = true
            } catch { return }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Picker

    private var pickerContent: some View {
        @Bindable var appState = appState
        @Bindable var recorder = recorder
        return VStack(spacing: 0) {
            if let error = recorder.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal)
                    .padding(.bottom, 4)
            }

            Picker("Audio source", selection: $recorder.recordingSource) {
                Text("All System Audio").tag(RecordingSource.system)
                Text("Specific Apps").tag(RecordingSource.application)
            }
            .pickerStyle(.segmented)
            .padding(12)

            if recorder.recordingSource == .application {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("Search apps...", text: $searchText)
                        .textFieldStyle(.plain)
                    if !searchText.isEmpty {
                        Button {
                            searchText = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(6)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 12)
                .padding(.top, 12)
                .padding(.bottom, 4)

                if isMultiSelectMode {
                    HStack {
                        Text("\(recorder.selectedApps.count) selected")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Button("Single Select") {
                            isMultiSelectMode = false
                            if let first = recorder.selectedApps.first {
                                recorder.selectedApps = [first]
                            }
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
                } else {
                    HStack {
                        Text("Long-click or ⌘-click to select multiple")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                        Spacer()
                        Button("Multi-Select") {
                            isMultiSelectMode = true
                        }
                        .buttonStyle(.link)
                        .font(.caption)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 4)
                }

                ScrollView {
                    LazyVStack(spacing: 2) {
                        ForEach(filteredApps, id: \.bundleIdentifier) { app in
                            appRow(for: app)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                }
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "speaker.wave.2.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.secondary)
                    Text("Record audio from all apps")
                        .font(.headline)
                    Text("Includes sounds from other apps and notifications. WhisperASR’s own playback is excluded.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            Divider()

            HStack(spacing: 12) {
                Toggle(isOn: $recorder.includeMicrophone) {
                    Label("Microphone", systemImage: "mic")
                }
                Toggle(isOn: $appState.enableLiveTranscription) {
                    Label("Live", systemImage: "text.word.spacing")
                }
                Toggle(isOn: Binding(
                    get: { appState.enableLiveTranslation },
                    set: { appState.enableLiveTranslation = $0; liveTranslationPref = $0 }
                )) {
                    Image(systemName: "character.bubble")
                }
                .disabled(!appState.enableLiveTranscription)
            }
            .toggleStyle(.checkbox)
            .padding(.horizontal, 12)
            .padding(.top, 8)

            meetingOptions

            if appState.enableLiveTranscription && !useTinyASR {
                HStack(spacing: 6) {
                    Text("Live model:")
                        .foregroundStyle(.secondary)
                    Picker("Live transcription model", selection: Binding(
                        get: { modelManager.liveFileName },
                        set: { modelManager.liveFileName = $0 }
                    )) {
                        Text("Same as transcription model").tag("")
                        ForEach(modelManager.downloadedModels) { model in
                            Text(model.displayName).tag(model.fileName)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                    Spacer()
                }
                .font(.caption)
                .controlSize(.small)
                .padding(.horizontal, 12)
                .padding(.top, 6)
                .help("Choose a faster model for live audio. Configure reprocessing in Settings → Live Recording.")
            }

            HStack {
                Button("Cancel") {
                    recorder.cancelAppPicker()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Spacer()

                Button("Start Recording") {
                    recorder.startRecording(live: appState.enableLiveTranscription,
                                            tinyLanguage: useTinyASR ? spokenLanguage : nil)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!recorder.canStartRecording || (useTinyASR && readyLanguage != spokenLanguage))
            }
            .padding(12)
        }
    }

    // MARK: - Permission Denied

    private var permissionDeniedContent: some View {
        VStack(spacing: 16) {
            Spacer()

            Image(systemName: "lock.shield")
                .font(.system(size: 44))
                .foregroundStyle(.secondary)

            Text("Screen Recording Permission Required")
                .font(.headline)

            Text("WhisperASR needs Screen Recording permission to capture audio from other applications.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 24)

            HStack(spacing: 12) {
                Button("Open System Settings") {
                    recorder.openSystemPreferences()
                }
                .buttonStyle(.borderedProminent)

                Button("Try Again") {
                    recorder.prepareAppPicker(retry: true)
                }
            }

            Spacer()

            Button("Cancel") {
                recorder.cancelAppPicker()
                dismiss()
            }
            .padding(.bottom, 16)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Helpers

    @ViewBuilder
    private func appRow(for app: SCRunningApplication) -> some View {
        let isSelected = recorder.selectedApps.contains { $0.bundleIdentifier == app.bundleIdentifier }
        let selectionBlue = Color(nsColor: .systemBlue)
        Button {
            if suppressNextTap {
                suppressNextTap = false
                return
            }
            handleTap(app)
        } label: {
            HStack(spacing: 10) {
                if isMultiSelectMode {
                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(isSelected ? selectionBlue : .secondary)
                        .font(.body)
                }
                appIcon(for: app)
                    .frame(width: 24, height: 24)
                Text(app.applicationName)
                    .lineLimit(1)
                    .foregroundStyle(!isMultiSelectMode && isSelected ? .white : .primary)
                Spacer()
                if !isMultiSelectMode && isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(
                        isSelected
                            ? (isMultiSelectMode ? selectionBlue.opacity(0.18) : selectionBlue)
                            : Color.clear
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .simultaneousGesture(
            LongPressGesture(minimumDuration: 0.4)
                .onEnded { _ in
                    suppressNextTap = true
                    handleLongPress(app)
                }
        )
        .onHover { hovering in
            if !hovering { suppressNextTap = false }
        }
    }

    private func handleLongPress(_ app: SCRunningApplication) {
        if !isMultiSelectMode {
            isMultiSelectMode = true
            if !recorder.selectedApps.contains(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
                recorder.selectedApps.append(app)
            }
        } else {
            toggleSelection(app)
        }
    }

    private func handleTap(_ app: SCRunningApplication) {
        if isMultiSelectMode || NSEvent.modifierFlags.contains(.command) {
            isMultiSelectMode = true
            toggleSelection(app)
        } else {
            recorder.selectedApps = [app]
        }
    }

    private func toggleSelection(_ app: SCRunningApplication) {
        if let idx = recorder.selectedApps.firstIndex(where: { $0.bundleIdentifier == app.bundleIdentifier }) {
            recorder.selectedApps.remove(at: idx)
        } else {
            recorder.selectedApps.append(app)
        }
    }

    private var filteredApps: [SCRunningApplication] {
        guard !searchText.isEmpty else { return sortedApps }
        return sortedApps.filter {
            $0.applicationName.localizedCaseInsensitiveContains(searchText)
        }
    }

    private var sortedApps: [SCRunningApplication] {
        let recent = recorder.recentAppBundleIDs
        return recorder.availableApps.sorted { a, b in
            let aIdx = recent.firstIndex(of: a.bundleIdentifier)
            let bIdx = recent.firstIndex(of: b.bundleIdentifier)
            switch (aIdx, bIdx) {
            case let (.some(ai), .some(bi)): return ai < bi
            case (.some, .none): return true
            case (.none, .some): return false
            case (.none, .none): return a.applicationName < b.applicationName
            }
        }
    }

    private func appIcon(for app: SCRunningApplication) -> some View {
        Group {
            if let nsApp = NSRunningApplication(processIdentifier: app.processID),
               let icon = nsApp.icon {
                Image(nsImage: icon)
                    .resizable()
            } else {
                Image(systemName: "app.dashed")
                    .resizable()
                    .foregroundStyle(.secondary)
            }
        }
        .aspectRatio(contentMode: .fit)
    }
}

// MARK: - Window Positioner

/// Centers this window on the main WhisperASR window each time it becomes key,
/// synchronously (before any drawing) so there is no visible jump.
private struct WindowPositioner: NSViewRepresentable {
    func makeCoordinator() -> Coordinator { Coordinator() }
    func makeNSView(context: Context) -> NSView { PositionView(coordinator: context.coordinator) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    class PositionView: NSView {
        let coordinator: Coordinator
        init(coordinator: Coordinator) {
            self.coordinator = coordinator
            super.init(frame: .zero)
        }
        required init?(coder: NSCoder) { fatalError() }
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window, coordinator.window == nil {
                coordinator.observe(window)
            }
        }
    }

    class Coordinator: NSObject {
        weak var window: NSWindow?

        func observe(_ window: NSWindow) {
            self.window = window
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(windowDidBecomeKey(_:)),
                name: NSWindow.didBecomeKeyNotification,
                object: window
            )
        }

        @objc func windowDidBecomeKey(_ notification: Notification) {
            guard let window = notification.object as? NSWindow,
                  let mainWindow = NSApplication.shared.windows.first(where: {
                      $0 !== window && $0.isVisible && $0.title != "Recording"
                  }) else { return }
            let mf = mainWindow.frame
            let wf = window.frame
            window.setFrameOrigin(NSPoint(x: mf.midX - wf.width / 2, y: mf.midY - wf.height / 2))
        }

        deinit { NotificationCenter.default.removeObserver(self) }
    }
}
