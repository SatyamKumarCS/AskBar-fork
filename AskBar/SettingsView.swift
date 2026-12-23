//
//  SettingsView.swift
//  AskBar
//

import SwiftUI
import AVFoundation
import Speech
import CoreGraphics

struct SettingsView: View {
    @AppStorage(AIProvider.selectedProviderDefaultsKey) private var selectedProviderRaw: String = AIProvider.claude.rawValue
    @AppStorage("micAutoStop") private var micAutoStop: Bool = true
    @AppStorage("micAutoSendOnStop") private var micAutoSendOnStop: Bool = true
    @AppStorage("voiceSessionShortcutEnabled") private var voiceSessionShortcutEnabled: Bool = true
    @AppStorage(DoubleTapCommandMonitor.enabledKey) private var doubleTapCommandEnabled: Bool = true
    @State private var inputMonitoringGranted: Bool = DoubleTapCommandMonitor.hasPermission
    @AppStorage("meetingBufferDuration") private var meetingBufferDuration: Double = 60.0
    @AppStorage("meetingAutoTriggerEnabled") private var meetingAutoTriggerEnabled: Bool = false
    @AppStorage("meetingAutoTriggerInterval") private var meetingAutoTriggerInterval: Double = 30.0
    @AppStorage("meetingAutoTriggerPrompt") private var meetingAutoTriggerPrompt: String = "Based on the meeting so far, what should I say next? Be brief and direct."
    @AppStorage("meetingAutoOnSilence") private var meetingAutoOnSilence: Bool = true
    @AppStorage(MeetingLanguageMode.defaultsKey) private var meetingLanguageRaw: String = MeetingLanguageMode.english.rawValue
    @StateObject private var meetingCapture = MeetingAudioCapture.shared
    @ObservedObject private var hotkeyStore = HotkeyStore.shared
    @ObservedObject private var resumeStore = ResumeStore.shared
    @State private var screenPermissionGranted: Bool?

    private var selectedProvider: Binding<AIProvider> {
        Binding(
            get: { AIProvider(rawValue: selectedProviderRaw) ?? .claude },
            set: { selectedProviderRaw = $0.rawValue }
        )
    }

    private var meetingLanguageMode: Binding<MeetingLanguageMode> {
        Binding(
            get: { MeetingLanguageMode(rawValue: meetingLanguageRaw) ?? .english },
            set: { meetingLanguageRaw = $0.rawValue }
        )
    }

    var body: some View {
        TabView {
            generalTab
                .tabItem { Label("General", systemImage: "gearshape") }
            meetingTab
                .tabItem { Label("Meeting", systemImage: "person.wave.2") }
            resumeTab
                .tabItem { Label("Resume", systemImage: "doc.text") }
            ProjectsSettingsTab()
                .tabItem { Label("Projects", systemImage: "folder") }
            keysTab
                .tabItem { Label("API Keys", systemImage: "key.fill") }
            aboutTab
                .tabItem { Label("About", systemImage: "info.circle") }
        }
        .frame(width: 560, height: 580)
        .padding(20)
        .onAppear {
            screenPermissionGranted = CGPreflightScreenCaptureAccess()
        }
        .onDisappear {
            HotkeyManager.shared.setSuggestionHotKeysSuspended(false)
        }
    }

    // MARK: - Permission status

    private var screenPermissionTitle: String {
        if meetingCapture.permissionDenied {
            return "Screen & System Audio Recording permission denied"
        }
        if meetingCapture.isCapturing || meetingCapture.isStarting || screenPermissionGranted == true {
            return "Screen & System Audio Recording permission granted"
        }
        return "Screen & System Audio Recording permission not granted yet"
    }

    private var screenPermissionIcon: String {
        if meetingCapture.permissionDenied { return "exclamationmark.triangle.fill" }
        if meetingCapture.isCapturing || meetingCapture.isStarting || screenPermissionGranted == true {
            return "checkmark.shield.fill"
        }
        return "questionmark.circle.fill"
    }

    private var screenPermissionColor: Color {
        if meetingCapture.permissionDenied { return .orange }
        if meetingCapture.isCapturing || meetingCapture.isStarting || screenPermissionGranted == true {
            return .green
        }
        return .secondary
    }

    private var microphonePermissionStatus: String {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return "Granted"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        case .notDetermined: return "Not requested"
        @unknown default: return "Unknown"
        }
    }

    private var speechPermissionStatus: String {
        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: return "Granted"
        case .denied: return "Denied"
        case .restricted: return "Restricted"
        case .notDetermined: return "Not requested"
        @unknown default: return "Unknown"
        }
    }

    private var generalTab: some View {
        Form {
            Section("Default Provider") {
                Picker("Provider", selection: selectedProvider) {
                    ForEach(AIProvider.allCases) { p in
                        Label(p.displayName, systemImage: p.iconName).tag(p)
                    }
                }
                .pickerStyle(.menu)
            }
            Section("Hotkey") {
                HStack {
                    Text("Toggle AskBar")
                    Spacer()
                    Text("⌘⇧Space")
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
                Toggle(isOn: $voiceSessionShortcutEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Enable voice session shortcut")
                        Text("Use ⌘⇧V to open AskBar, clear session, and start recording")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                ScreenSolveHotkeyRow(store: hotkeyStore)
                Toggle(isOn: $doubleTapCommandEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Double-tap ⌘ to hide / show")
                        Text("Press ⌘ twice quickly to hide AskBar; again to bring it back exactly as it was (answers and Meeting Mode keep running).")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: doubleTapCommandEnabled) { _, _ in
                    DoubleTapCommandMonitor.shared.restart()
                    inputMonitoringGranted = DoubleTapCommandMonitor.hasPermission
                }
                if doubleTapCommandEnabled && !inputMonitoringGranted {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Needs Input Monitoring permission")
                                .font(.system(size: 12, weight: .medium))
                            Text("macOS only lets apps detect a lone ⌘ key with this permission. AskBar never records what you type.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            HStack(spacing: 10) {
                                Button("Open Input Monitoring Settings") {
                                    DoubleTapCommandMonitor.requestPermission()
                                    DoubleTapCommandMonitor.openInputMonitoringSettings()
                                }
                                Button("Check again") {
                                    inputMonitoringGranted = DoubleTapCommandMonitor.hasPermission
                                    DoubleTapCommandMonitor.shared.restart()
                                }
                            }
                        }
                    }
                }
            }
            Section("Meeting suggestions") {
                ForEach(SuggestionMode.allCases) { mode in
                    SuggestionHotkeyRow(mode: mode, store: hotkeyStore)
                }
                Button("Reset suggestion hotkeys") {
                    hotkeyStore.resetAll()
                }
                .buttonStyle(.link)
                .font(.caption)
                Text("Click a shortcut and press a new combination. Defaults: Reply ⌥Space, Recap ⌥R, Follow-up ⌥F. Shortcuts work while Meeting Mode is listening.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Section("Microphone") {
                Toggle(isOn: $micAutoStop) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-stop microphone on silence")
                        Text("Stops recording automatically after ~1.5 seconds of silence")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Toggle(isOn: $micAutoSendOnStop) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Auto-send when microphone stops")
                        Text("When recording ends, immediately send the transcribed prompt")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var resumeTab: some View {
        Form {
            Section("Resume") {
                if resumeStore.hasResume {
                    HStack {
                        Image(systemName: "doc.text.fill")
                            .foregroundStyle(.secondary)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(resumeStore.fileName)
                                .font(.system(size: 12, weight: .medium))
                            Text("\(resumeStore.resumeText.count) characters loaded locally (up to \(ResumeStore.maxPromptCharacters) sent per request)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("Replace…") {
                            resumeStore.chooseAndImportResume()
                        }
                        Button("Remove", role: .destructive) {
                            resumeStore.removeResume()
                        }
                    }
                    ScrollView {
                        Text(resumeStore.resumeText)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                    }
                    .frame(height: 180)
                    .background(
                        RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05))
                    )
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("No resume uploaded yet.")
                            .font(.system(size: 12, weight: .medium))
                        Text("Upload a PDF, TXT, MD, or RTF resume. Only extracted text is stored locally under Application Support and included silently as context when answering questions.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Button("Upload Resume…") {
                            resumeStore.chooseAndImportResume()
                        }
                    }
                }
                if !resumeStore.lastError.isEmpty {
                    Text(resumeStore.lastError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            Section("Target role & notes (optional)") {
                TextEditor(text: $resumeStore.roleNotes)
                    .font(.system(size: 12))
                    .frame(height: 96)
                Text("Add the role, company, or topics to emphasize. Saved automatically on this Mac.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var meetingTab: some View {
        Form {
            Section("Permissions") {
                HStack(alignment: .top, spacing: 10) {
                    Image(systemName: screenPermissionIcon)
                        .foregroundStyle(screenPermissionColor)
                        .padding(.top, 2)
                    VStack(alignment: .leading, spacing: 4) {
                        Text(screenPermissionTitle)
                            .font(.system(size: 12, weight: .medium))
                        Text("AskBar uses macOS Screen & System Audio Recording to listen to call audio. No screen pixels are read.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("After granting permission, quit and reopen AskBar if capture still fails.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("Check permission") {
                                screenPermissionGranted = CGPreflightScreenCaptureAccess()
                                Task { _ = await meetingCapture.requestPermission() }
                            }
                            Button("Open Screen Recording Settings") {
                                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
                                    NSWorkspace.shared.open(url)
                                }
                            }
                        }
                    }
                }
                LabeledContent("Microphone", value: microphonePermissionStatus)
                LabeledContent("Speech Recognition", value: speechPermissionStatus)
                if meetingCapture.isStarting {
                    Text("Starting Meeting Mode…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Section("Capture") {
                Picker("Transcription language", selection: meetingLanguageMode) {
                    ForEach(MeetingLanguageMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: meetingLanguageRaw) { _, _ in
                    guard meetingCapture.isCapturing else { return }
                    Task {
                        await meetingCapture.stopCapture()
                        await meetingCapture.startCapture()
                    }
                }
                Text("English is primary. Hinglish uses Qwen3-ASR with a Roman-script prompt; Hindi/Hinglish replies are given in Roman Hinglish.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                LabeledContent("Transcription engine", value: meetingCapture.transcriptionEngineName)
                Toggle(isOn: Binding(
                    get: { meetingCapture.isCapturing || meetingCapture.isStarting },
                    set: { newValue in
                        Task {
                            if newValue { await meetingCapture.startCapture() }
                            else { await meetingCapture.stopCapture() }
                        }
                    }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Listen to meeting audio")
                        Text("Captures audio from Zoom, Meet, Teams, Webex, Safari, Chrome.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                if meetingCapture.isCapturingAllAudio && meetingCapture.isCapturing {
                    Text("No supported meeting app was detected, so AskBar is listening to all system audio.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
                Picker("Rolling buffer (context window)", selection: $meetingBufferDuration) {
                    Text("30 seconds").tag(30.0)
                    Text("60 seconds").tag(60.0)
                    Text("90 seconds").tag(90.0)
                    Text("120 seconds").tag(120.0)
                }
                .pickerStyle(.menu)
                if meetingCapture.isCapturing {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Live transcript preview")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(meetingCapture.rollingTranscript.suffix(200).description)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(.primary)
                            .lineLimit(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(8)
                            .background(
                                RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05))
                            )
                    }
                }
                if !meetingCapture.lastError.isEmpty {
                    Text(meetingCapture.lastError)
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            }
            TranscriptionAccuracySection(meetingCapture: meetingCapture)
            Section("Auto-respond") {
                Toggle(isOn: $meetingAutoOnSilence) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Reply to each utterance")
                        Text("Whenever the speaker pauses, the AI replies inline in the conversation.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            Section("Auto-suggest on a timer") {
                Toggle(isOn: $meetingAutoTriggerEnabled) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Suggest a reply on a fixed interval")
                        Text("Sends the prompt below every N seconds while capturing.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Text("Interval (seconds)")
                    Spacer()
                    TextField("30", value: $meetingAutoTriggerInterval, format: .number)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 80)
                        .multilineTextAlignment(.trailing)
                }
                Text("Minimum 5 seconds. Lower values use more API credits.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Prompt sent on each trigger")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    TextEditor(text: $meetingAutoTriggerPrompt)
                        .font(.system(size: 12))
                        .frame(minHeight: 60, maxHeight: 90)
                        .padding(4)
                        .background(
                            RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.05))
                        )
                }
            }
        }
        .formStyle(.grouped)
    }

    private var keysTab: some View {
        ScrollView {
            VStack(spacing: 12) {
                ForEach(AIProvider.allCases) { provider in
                    APIKeyRow(provider: provider)
                }
            }
            .padding(.vertical, 8)
        }
    }

    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "1.0"
    }

    private var aboutTab: some View {
        VStack(spacing: 12) {
            Image(systemName: "sparkle")
                .font(.system(size: 48))
                .foregroundStyle(.tint)
            Text("AskBar")
                .font(.title.bold())
            Text("Version \(appVersion)")
                .foregroundStyle(.secondary)
            Text("A native macOS menu-bar AI assistant.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if let url = URL(string: "https://github.com/aryankinha/AskBar") {
                Link("GitHub", destination: url)
                    .padding(.top, 6)
            }
            Spacer()
        }
        .padding(.top, 24)
    }
}

private struct SuggestionHotkeyRow: View {
    let mode: SuggestionMode
    @ObservedObject var store: HotkeyStore
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Label(mode.label, systemImage: mode.systemImage)
                Spacer()
                HotkeyRecorderView(
                    combo: store.combo(for: mode),
                    onRecorded: { combo in
                        if let validation = store.validationError(for: combo, excluding: mode) {
                            error = validation
                            return false
                        }
                        let accepted = store.set(combo, for: mode)
                        if accepted { error = nil }
                        return accepted
                    },
                    onRecordingChanged: { recording in
                        HotkeyManager.shared.setSuggestionHotKeysSuspended(recording)
                    }
                )
                .frame(width: 150, height: 24)
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}

private struct ScreenSolveHotkeyRow: View {
    @ObservedObject var store: HotkeyStore
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label(HotkeyStore.screenSolveLabel, systemImage: "camera.viewfinder")
                    Text("Reads the question on your screen (on-device OCR) and answers it. Needs Screen Recording permission.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if store.screenSolveCombo != HotkeyStore.defaultScreenSolveCombo {
                    Button("Reset") {
                        store.resetScreenSolve()
                        error = nil
                    }
                    .buttonStyle(.link)
                    .font(.caption)
                }
                HotkeyRecorderView(
                    combo: store.screenSolveCombo,
                    onRecorded: { combo in
                        if let validation = store.screenSolveValidationError(for: combo) {
                            error = validation
                            return false
                        }
                        let accepted = store.setScreenSolve(combo)
                        if accepted { error = nil }
                        return accepted
                    },
                    onRecordingChanged: { recording in
                        HotkeyManager.shared.setSuggestionHotKeysSuspended(recording)
                    }
                )
                .frame(width: 150, height: 24)
            }
            if let error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
    }
}

private struct APIKeyRow: View {
    let provider: AIProvider
    @State private var key: String = ""
    @State private var hasLoadedKey = false
    @State private var selectedModel: String = ""
    @State private var saveTask: Task<Void, Never>?
    @State private var isTesting = false
    @State private var testSucceeded: Bool?
    @State private var testMessage: String?
    @State private var testTask: Task<Void, Never>?

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: provider.iconName)
                .frame(width: 22)
                .padding(.top, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text(provider.displayName)
                    .font(.system(size: 13, weight: .semibold))
                SecureField("API key", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .privacySensitive()
                    .disabled(isTesting)
                    .onSubmit { saveKey() }
                    .onChange(of: key) { _, newValue in
                        guard hasLoadedKey else { return }
                        resetTestResult()
                        // Debounce Keychain writes while the user is typing.
                        saveTask?.cancel()
                        let value = newValue
                        saveTask = Task {
                            try? await Task.sleep(for: .milliseconds(450))
                            guard !Task.isCancelled else { return }
                            APIKeyStore.setKey(value, for: provider)
                            AIProvider.syncSelectedProvider()
                        }
                    }
                Text("Stored in the macOS Keychain")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                Picker("Model", selection: $selectedModel) {
                    ForEach(provider.availableModels, id: \.self) { model in
                        Text(model).tag(model)
                    }
                }
                .pickerStyle(.menu)
                .disabled(isTesting)
                .onChange(of: selectedModel) { _, newValue in
                    resetTestResult()
                    UserDefaults.standard.set(newValue, forKey: provider.selectedModelDefaultsKey)
                }

                HStack(spacing: 8) {
                    Button {
                        runConnectionTest()
                    } label: {
                        HStack(spacing: 4) {
                            if isTesting {
                                ProgressView().controlSize(.small)
                            }
                            Text(isTesting ? "Testing…" : "Test connection")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isTesting || key.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .help("Sends one tiny request using this key and the selected model.")

                    if !isTesting, let testMessage {
                        Text(testMessage)
                            .font(.caption)
                            .foregroundStyle(testSucceeded == true ? Color.green : Color.red)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            if !key.isEmpty {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
                    .padding(.top, 2)
                    .help("A key is stored (not validated)")
            } else {
                Image(systemName: "circle.dotted")
                    .foregroundStyle(.secondary)
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.04))
        )
        .onAppear {
            key = APIKeyStore.key(for: provider) ?? ""
            let stored = UserDefaults.standard.string(forKey: provider.selectedModelDefaultsKey) ?? ""
            if provider.availableModels.contains(stored) {
                selectedModel = stored
            } else {
                selectedModel = provider.defaultModel
            }
            DispatchQueue.main.async { hasLoadedKey = true }
        }
        .onDisappear {
            testTask?.cancel()
            saveKey()
        }
    }

    private func runConnectionTest() {
        saveKey()
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, APIKeyStore.key(for: provider) == trimmed else {
            isTesting = false
            testSucceeded = false
            testMessage = "Enter and save a valid API key first."
            return
        }

        testTask?.cancel()
        isTesting = true
        testSucceeded = nil
        testMessage = nil
        testTask = Task {
            do {
                try await AIServiceFactory.testConnection(for: provider)
                guard !Task.isCancelled else { return }
                isTesting = false
                testSucceeded = true
                testMessage = "Working"
            } catch {
                guard !Task.isCancelled else { return }
                isTesting = false
                testSucceeded = false
                testMessage = error.localizedDescription
            }
        }
    }

    private func resetTestResult() {
        testTask?.cancel()
        testTask = nil
        isTesting = false
        testSucceeded = nil
        testMessage = nil
    }

    private func saveKey() {
        saveTask?.cancel()
        saveTask = nil
        APIKeyStore.setKey(key, for: provider)
        AIProvider.syncSelectedProvider()
    }
}

// MARK: - Transcription accuracy (Meeting tab)

/// Picks the meeting transcription engine. The offline Qwen3-ASR engine is
/// the default; "Groq → WhisperKit" re-transcribes each VAD segment with
/// Whisper and falls back to Qwen3-ASR.
private struct TranscriptionAccuracySection: View {
    @ObservedObject var meetingCapture: MeetingAudioCapture
    @AppStorage(MeetingTranscriptionEngine.defaultsKey) private var engineRaw: String = MeetingTranscriptionEngine.offline.rawValue
    @ObservedObject private var accurateTranscriber = AccurateTranscriber.shared
    @ObservedObject private var whisperKit = WhisperKitManager.shared
    @State private var groqKey: String = ""
    @State private var hasLoadedKey = false
    @State private var saveTask: Task<Void, Never>?

    private var engine: Binding<MeetingTranscriptionEngine> {
        Binding(
            get: { MeetingTranscriptionEngine(rawValue: engineRaw) ?? .offline },
            set: { engineRaw = $0.rawValue }
        )
    }

    private var usesWhisper: Bool {
        engine.wrappedValue == .whisper
    }

    var body: some View {
        Section("Transcription accuracy") {
            Picker(selection: engine) {
                ForEach(MeetingTranscriptionEngine.allCases) { option in
                    Text(option.displayName).tag(option)
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Meeting transcription engine")
                    Text("Offline uses the bundled Qwen3-ASR model. Groq → WhisperKit re-transcribes each utterance with Whisper after the speaker pauses, so technical terms like SRAM / DRAM come out right; Qwen3-ASR stays the fallback.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .pickerStyle(.menu)
            .onChange(of: engineRaw) { _, _ in
                if usesWhisper { whisperKit.prepareIfDownloaded() }
                guard meetingCapture.isCapturing else { return }
                Task {
                    await meetingCapture.stopCapture()
                    await meetingCapture.startCapture()
                }
            }

            if usesWhisper {
                groqKeyField
                whisperKitRow
                if !accurateTranscriber.lastEngineUsed.isEmpty {
                    Text("Last question transcribed by: \(accurateTranscriber.lastEngineUsed)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .onAppear {
            groqKey = APIKeyStore.key(account: GroqTranscriber.apiKeyAccount) ?? ""
            DispatchQueue.main.async { hasLoadedKey = true }
        }
        .onDisappear { saveKey() }
    }

    private var groqKeyField: some View {
        VStack(alignment: .leading, spacing: 6) {
            SecureField("Groq API key", text: $groqKey)
                .textFieldStyle(.roundedBorder)
                .privacySensitive()
                .onSubmit { saveKey() }
                .onChange(of: groqKey) { _, newValue in
                    guard hasLoadedKey else { return }
                    // Debounce Keychain writes while the user is typing.
                    saveTask?.cancel()
                    let value = newValue
                    saveTask = Task {
                        try? await Task.sleep(for: .milliseconds(450))
                        guard !Task.isCancelled else { return }
                        APIKeyStore.setKey(value, account: GroqTranscriber.apiKeyAccount)
                    }
                }
            HStack(spacing: 6) {
                Text("Stored in the macOS Keychain. Leave empty to use your Groq provider key. Groq has a free tier; audio of each utterance is sent to Groq.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Link("Get a key", destination: URL(string: "https://console.groq.com/keys")!)
                    .font(.caption)
            }
            if !groqKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               !GroqTranscriber.looksValid(groqKey) {
                Text("This doesn't look like a Groq key (it should start with \"gsk_\" and be one line). Groq is skipped until it's fixed — WhisperKit is used instead.")
                    .font(.caption)
                    .foregroundStyle(.red)
            }
            if !accurateTranscriber.groqStatus.isEmpty {
                Text(accurateTranscriber.groqStatus)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
        }
    }

    private var whisperKitRow: some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("On-device Whisper model")
                Text(whisperKitStatusText)
                    .font(.caption)
                    .foregroundStyle(whisperKitStatusIsError ? Color.red : Color.secondary)
                if case .downloading(let fraction) = whisperKit.state {
                    ProgressView(value: fraction)
                        .frame(maxWidth: 240)
                }
            }
            Spacer()
            switch whisperKit.state {
            case .notDownloaded, .failed:
                Button("Download (\(WhisperKitManager.approximateSize))") { whisperKit.download() }
            case .downloaded:
                Button("Load") { whisperKit.prepareIfDownloaded() }
            default:
                EmptyView()
            }
        }
    }

    private var whisperKitStatusText: String {
        switch whisperKit.state {
        case .notDownloaded:
            return "Not downloaded. Free and private — works offline and as a backup when Groq is unavailable."
        case .downloading(let fraction):
            return "Downloading… \(Int(fraction * 100))%"
        case .downloaded:
            return "Downloaded. Loads automatically when Meeting Mode starts."
        case .loading:
            return "Loading model… (the first load can take a minute or two)"
        case .ready:
            return "Ready (Whisper large-v3-turbo)."
        case .failed(let message):
            return message
        }
    }

    private var whisperKitStatusIsError: Bool {
        if case .failed = whisperKit.state { return true }
        return false
    }

    private func saveKey() {
        saveTask?.cancel()
        saveTask = nil
        guard hasLoadedKey else { return }
        APIKeyStore.setKey(groqKey, account: GroqTranscriber.apiKeyAccount)
    }
}

// MARK: - Projects tab

private struct ProjectsSettingsTab: View {
    @ObservedObject private var manager = ProjectManager.shared
    @State private var repoURL: String = ""
    @State private var expandedBrief: UUID?
    @State private var githubToken: String = ""
    @State private var hasLoadedToken = false
    @State private var tokenSaveTask: Task<Void, Never>?

    /// The provider the bar would use (falls back to one with a saved key).
    private var provider: AIProvider { AIProvider.preferredProvider() }

    var body: some View {
        Form {
            Section {
                Text("Add the projects you'll be asked about and tick the ones to use. Each question automatically gets only the project it's about — by name (\u{201C}…in my credit card default project…\u{201D}) or by matching its code — so you can keep several on.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section("Add a project") {
                HStack {
                    TextField("https://github.com/you/your-repo", text: $repoURL)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit(addRepo)
                    Button("Add Repo", action: addRepo)
                        .disabled(repoURL.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                HStack {
                    Button {
                        manager.openFolderPicker()
                    } label: {
                        Label("Add Local Folder…", systemImage: "folder.badge.plus")
                    }
                    Text("For a project you're building right now — re-read on every question.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let error = manager.lastAddError {
                    Text(error).font(.caption).foregroundStyle(.red)
                }
                SecureField("GitHub token (only for private repos)", text: $githubToken)
                    .textFieldStyle(.roundedBorder)
                    .privacySensitive()
                    .onSubmit(saveToken)
                    .onChange(of: githubToken) { _, _ in
                        guard hasLoadedToken else { return }
                        // Debounce Keychain writes while the user is typing.
                        tokenSaveTask?.cancel()
                        tokenSaveTask = Task {
                            try? await Task.sleep(for: .milliseconds(450))
                            guard !Task.isCancelled else { return }
                            saveToken()
                        }
                    }
                Text("Create a read-only token at github.com → Settings → Developer settings → Fine-grained tokens (Contents: read). Stored in the macOS Keychain.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Section("Your projects") {
                if manager.projects.isEmpty {
                    Text("No projects yet.")
                        .foregroundStyle(.secondary)
                }
                ForEach(manager.projects) { project in
                    projectRow(project)
                }
            }
        }
        .formStyle(.grouped)
        .onAppear {
            githubToken = manager.githubToken
            DispatchQueue.main.async { hasLoadedToken = true }
        }
        .onDisappear {
            if hasLoadedToken { saveToken() }
        }
    }

    private func saveToken() {
        tokenSaveTask?.cancel()
        tokenSaveTask = nil
        manager.setGitHubToken(githubToken)
    }

    @ViewBuilder
    private func projectRow(_ project: ProjectRecord) -> some View {
        let isBusy = manager.busy.contains(project.id)
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    manager.toggleActive(project.id)
                } label: {
                    Image(systemName: manager.isActive(project.id) ? "checkmark.square.fill" : "square")
                        .foregroundStyle(manager.isActive(project.id) ? Color.accentColor : Color.secondary)
                }
                .buttonStyle(.plain)
                .help(manager.isActive(project.id) ? "On — used for questions about this project (click to turn off)" : "Use this project in answers")

                Image(systemName: project.kind == .github ? "chevron.left.forwardslash.chevron.right" : "folder")
                    .foregroundStyle(.secondary)
                VStack(alignment: .leading, spacing: 1) {
                    Text(project.name).font(.system(size: 12, weight: .semibold))
                    Text(subtitle(project))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if isBusy { ProgressView().controlSize(.small) }
                Button {
                    Task { await manager.refresh(project.id) }
                } label: { Image(systemName: "arrow.clockwise") }
                .buttonStyle(.borderless)
                .disabled(isBusy)
                .help(project.kind == .github ? "Download the latest code" : "Re-read the folder")
                Button {
                    Task { await manager.generateBrief(project.id, provider: provider) }
                } label: {
                    Text(project.brief.isEmpty ? "Make Brief" : "Redo Brief")
                }
                .disabled(isBusy || project.fileCount == 0)
                .help("Ask \(provider.displayName) to summarise the project for interviews")
                Button(role: .destructive) {
                    manager.remove(project.id)
                } label: { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .disabled(isBusy)
                .help("Remove (deletes the downloaded copy)")
            }
            if let status = manager.status[project.id] {
                Text(status)
                    .font(.caption)
                    .foregroundStyle(status.contains("fail") || status.contains("error") || status.contains("not found") ? Color.red : Color.secondary)
            }
            if !project.brief.isEmpty {
                DisclosureGroup(isExpanded: Binding(
                    get: { expandedBrief == project.id },
                    set: { expandedBrief = $0 ? project.id : nil }
                )) {
                    FormattedMessageText(text: project.brief)
                        .padding(.top, 4)
                } label: {
                    Text("Project brief").font(.caption)
                }
            } else if project.fileCount > 0 && !isBusy {
                Text("Tip: click “Make Brief” so “explain your project” answers are faster and more complete.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .padding(.vertical, 2)
    }

    private func subtitle(_ project: ProjectRecord) -> String {
        var parts: [String] = []
        if project.kind == .local { parts.append("Live folder") }
        if let branch = project.branch { parts.append(branch) }
        if project.fileCount > 0 {
            parts.append("\(project.fileCount) files")
            parts.append("\(max(1, project.totalChars / 1000))K chars")
        }
        if let date = project.importedAt {
            parts.append(date.formatted(.relative(presentation: .named)))
        }
        return parts.joined(separator: " · ")
    }

    private func addRepo() {
        let url = repoURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !url.isEmpty else { return }
        repoURL = ""
        Task { await manager.addGitHub(url) }
    }
}
