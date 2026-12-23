//
//  BarView.swift
//  AskBar
//

import SwiftUI
import AppKit
import Combine
import OSLog

private let barTimingLogger = Logger(subsystem: "com.aryankinha.AskBar", category: "timing")

// MARK: - Conversation model

enum ConversationRole: Equatable {
    case user           // typed/dictated by the user
    case assistant      // AI reply to a user prompt
    case speaker        // line transcribed from the meeting audio
    case autoSuggestion // AI reply driven by the auto-trigger timer
}

struct ConversationMessage: Identifiable, Equatable {
    let id = UUID()
    let role: ConversationRole
    var text: String
    var isStreaming: Bool
    var isError: Bool
    let timestamp: Date
}

// MARK: - BarView

struct BarView: View {
    var onClose: () -> Void = {}
    var onExpansionChange: (Bool) -> Void = { _ in }

    // MARK: Composer state
    @State private var inputText: String = ""
    @AppStorage(AIProvider.selectedProviderDefaultsKey) private var selectedProviderRaw: String = "claude"
    @AppStorage(MeetingLanguageMode.defaultsKey) private var meetingLanguageRaw: String = MeetingLanguageMode.english.rawValue
    @FocusState private var composerFocused: Bool

    private var selectedProvider: AIProvider {
        AIProvider.preferredProvider()
    }

    private var meetingLanguageMode: MeetingLanguageMode {
        MeetingLanguageMode(rawValue: meetingLanguageRaw) ?? .english
    }

    // MARK: Unified conversation
    @State private var messages: [ConversationMessage] = []
    @State private var streamTasks: [UUID: Task<Void, Never>] = [:]
    @State private var activeStreamIDs: Set<UUID> = []
    @State private var isSolvingScreen: Bool = false
    private var isLoading: Bool { !activeStreamIDs.isEmpty }
    // Merging of mid-question pauses (see handleIncomingUtterance).
    @State private var lastSpeakerMessageID: UUID?
    @State private var lastSpeakerAt: Date = .distantPast
    @State private var lastAutoReplyID: UUID?

    // MARK: Speech (mic) and meeting (call audio)
    @StateObject private var speechManager = SpeechManager.shared
    @StateObject private var meetingModeCapture = MeetingAudioCapture.shared
    @State private var pulse: Bool = false
    @State private var suppressNextAutoSend: Bool = false

    // MARK: Auto-trigger / popover
    @State private var autoTriggerTask: Task<Void, Never>?
    @State private var lastAutoTriggerAt: Date?
    @State private var lastAutoTriggerTranscript: String = ""
    @State private var lastAutoScrollAt: Date = .distantPast
    @State private var meetingPopoverOpen: Bool = false
    @State private var providerPopoverOpen: Bool = false

    @AppStorage("meetingAutoTriggerEnabled") private var autoTriggerEnabled: Bool = false
    @AppStorage("meetingAutoTriggerInterval") private var autoTriggerInterval: Double = 30.0
    @AppStorage("meetingAutoTriggerPrompt") private var autoTriggerPrompt: String = "Based on the meeting so far, what should I say next? Be brief and direct."
    @AppStorage("meetingAutoOnSilence") private var autoOnSilence: Bool = true

    // MARK: Layout
    private let collapsedHeight: CGFloat = 60

    /// Minimised: the conversation is kept but the panel shrinks to the bar.
    @State private var isMinimized: Bool = false
    /// A new answer arrived while minimised (shows a dot on the restore pill).
    @State private var hasUnseenAnswer: Bool = false

    private var isExpanded: Bool {
        (isLoading || !messages.isEmpty) && !isMinimized
    }

    private var isAnyAnswerStreaming: Bool {
        isLoading || isSolvingScreen
    }

    var body: some View {
        VStack(spacing: 0) {
            composer
            if isExpanded {
                Divider().opacity(0.4)
                conversationView
            }
        }
        // Fill the panel: FloatingWindowController sizes it from
        // expand/collapse and the user's resizing.
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(barBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(barBorderOverlay)
        .animation(.spring(response: 0.35, dampingFraction: 0.85), value: isExpanded)
        .onChange(of: isExpanded) { _, exp in onExpansionChange(exp) }
        .onChange(of: messages.last?.text) { _, _ in
            if isMinimized, let last = messages.last,
               last.role == .assistant || last.role == .autoSuggestion {
                hasUnseenAnswer = true
            }
        }
        .onChange(of: meetingModeCapture.isCapturing) { _, capturing in
            if !capturing {
                lastAutoTriggerTranscript = ""
                lastAutoTriggerAt = nil
            }
            restartAutoTriggerLoop()
        }
        .onChange(of: autoTriggerEnabled) { _, _ in restartAutoTriggerLoop() }
        .onChange(of: autoTriggerInterval) { _, _ in restartAutoTriggerLoop() }
        .onChange(of: speechManager.transcript) { _, v in
            if !v.isEmpty { inputText = v }
        }
        .onChange(of: speechManager.errorMessage) { _, message in
            guard let message, !message.isEmpty else { return }
            messages.append(ConversationMessage(role: .assistant,
                                                text: message,
                                                isStreaming: false,
                                                isError: true,
                                                timestamp: Date()))
            DispatchQueue.main.async {
                speechManager.errorMessage = nil
            }
        }
        .onAppear {
            AIProvider.syncSelectedProvider()
            DispatchQueue.main.async { composerFocused = true }
        }
        .onReceive(meetingModeCapture.utterancePublisher) { handleIncomingUtterance($0) }
        .onReceive(NotificationCenter.default.publisher(for: .askBarSuggestionRequested)) { note in
            guard let mode = note.object as? SuggestionMode else { return }
            sendSuggestion(mode: mode)
        }
        .onReceive(NotificationCenter.default.publisher(for: .askBarStartVoiceSession)) { _ in
            startVoiceSession()
        }
        .onReceive(NotificationCenter.default.publisher(for: .askBarSolveScreen)) { _ in
            solveScreenQuestion()
        }
        .onReceive(NotificationCenter.default.publisher(for: .askBarDidShow)) { _ in
            DispatchQueue.main.async { composerFocused = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: .askBarWillHide)) { _ in
            // Never leave the microphone listening while the bar is hidden.
            if speechManager.isRecording {
                suppressNextAutoSend = true
                speechManager.stopRecording()
            }
        }
        .background(escapeMonitor)
    }

    private var barBackground: some View {
        VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
    }

    private var barBorderOverlay: some View {
        let color: Color = meetingModeCapture.isCapturing
            ? Color.green.opacity(0.55)
            : Color.primary.opacity(0.14)
        let width: CGFloat = meetingModeCapture.isCapturing ? 1.25 : 0.75
        return RoundedRectangle(cornerRadius: 16, style: .continuous)
            .strokeBorder(color, lineWidth: width)
    }

    private var escapeMonitor: some View {
        EscapeKeyHandler {
            if speechManager.isRecording {
                suppressNextAutoSend = true
                speechManager.stopRecording()
            }
            onClose()
        }
    }

    // MARK: - Composer

    private var composer: some View {
        HStack(spacing: 8) {
            dragHandle
            providerPill
            meetingPill

            TextField(composerPlaceholder, text: $inputText)
                .textFieldStyle(.plain)
                .font(.system(size: 15))
                .focused($composerFocused)
                .onSubmit { sendUserPrompt() }

            if isMinimized && !messages.isEmpty {
                restoreButton
            }
            solveScreenButton
            primaryAction
        }
        .padding(.leading, 10)
        .padding(.trailing, 14)
        .frame(height: collapsedHeight)
    }

    private var dragHandle: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(.tertiary)
            .frame(width: 14, height: 28)
            .contentShape(Rectangle())
            .overlay(WindowDragArea())
            .help("Drag to reposition AskBar")
            .accessibilityLabel("Drag to reposition AskBar")
    }

    // MARK: Minimise / restore

    /// Shown while minimised: a spinner while an answer is being written, a
    /// dot when a new one arrived; click to expand the conversation again.
    private var restoreButton: some View {
        Button {
            restoreConversation()
        } label: {
            HStack(spacing: 5) {
                if isAnyAnswerStreaming {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                }
                Text("Answer")
                    .font(.system(size: 11, weight: .medium))
                if hasUnseenAnswer && !isAnyAnswerStreaming {
                    Circle().fill(Color.accentColor).frame(width: 6, height: 6)
                }
            }
            .foregroundStyle(Color.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.accentColor.opacity(hasUnseenAnswer ? 0.25 : 0.12)))
        }
        .buttonStyle(.plain)
        .help("Show the answer")
        .accessibilityLabel(hasUnseenAnswer ? "Show the new answer" : "Show the answer")
    }

    private func minimizeConversation() {
        isMinimized = true
        hasUnseenAnswer = false
    }

    private func restoreConversation() {
        isMinimized = false
        hasUnseenAnswer = false
    }

    private var composerPlaceholder: String {
        if speechManager.isRecording { return "Listening…" }
        if meetingModeCapture.isCapturing && messages.isEmpty {
            return "Meeting Mode is on — ask anything…"
        }
        return "Ask anything…"
    }

    // MARK: Provider pill

    private var providerPill: some View {
        Button {
            providerPopoverOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: selectedProvider.iconName)
                    .font(.system(size: 11, weight: .semibold))
                Text(selectedProvider.displayName)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.primary.opacity(0.08)))
        }
        .buttonStyle(.plain)
        .popover(isPresented: $providerPopoverOpen, arrowEdge: .bottom) {
            providerPopover
        }
        .help("Provider: \(selectedProvider.displayName) · \(selectedProvider.selectedModel)")
        .accessibilityLabel("Provider \(selectedProvider.displayName), model \(selectedProvider.selectedModel)")
    }

    private var providerPopover: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Provider")
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .padding(.top, 10)
                .padding(.bottom, 4)
            ForEach(AIProvider.allCases) { provider in
                providerPopoverRow(provider)
            }
            Divider().padding(.top, 4)
            Text("Change models in Settings → API Keys")
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .padding(10)
        }
        .frame(width: 240)
    }

    private func providerPopoverRow(_ provider: AIProvider) -> some View {
        let hasKey = APIKeyStore.key(for: provider) != nil
        return Button {
            selectedProviderRaw = provider.rawValue
            providerPopoverOpen = false
        } label: {
            HStack(spacing: 8) {
                Image(systemName: provider.iconName).frame(width: 16)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(provider.displayName).font(.system(size: 12, weight: .medium))
                        if hasKey {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 5, height: 5)
                        }
                    }
                    Text(hasKey ? provider.selectedModel : "No API key")
                        .font(.system(size: 10))
                        .foregroundStyle(hasKey ? Color.secondary : Color.secondary.opacity(0.65))
                }
                Spacer()
                if provider == selectedProvider {
                    Image(systemName: "checkmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.tint)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: Meeting pill

    private var meetingPill: some View {
        Button {
            meetingPopoverOpen.toggle()
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(meetingDotColor)
                    .frame(width: 7, height: 7)
                    .overlay(Circle().stroke(Color.white.opacity(0.3), lineWidth: 0.5))
                Image(systemName: "person.wave.2")
                    .font(.system(size: 11, weight: .semibold))
                    .symbolEffect(.variableColor.iterative, isActive: meetingModeCapture.isCapturing)
                if countdownText != nil {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        if let live = countdownText {
                            Text(live)
                                .font(.system(size: 10, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .foregroundStyle(meetingModeCapture.isCapturing ? Color.green : Color.primary)
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(meetingModeCapture.isCapturing
                               ? Color.green.opacity(0.15)
                               : Color.primary.opacity(0.08))
            )
        }
        .buttonStyle(.plain)
        .popover(isPresented: $meetingPopoverOpen, arrowEdge: .bottom) {
            meetingPopover
        }
        .help(meetingModeCapture.isCapturing
              ? "Meeting Mode is on. Click for options."
              : "Configure Meeting Mode")
        .accessibilityLabel(meetingModeCapture.isCapturing ? "Meeting Mode on" : "Meeting Mode off")
    }

    private var meetingDotColor: Color {
        if !meetingModeCapture.lastError.isEmpty { return .red }
        if meetingModeCapture.isCapturing { return .green }
        return .gray
    }

    private var countdownText: String? {
        guard meetingModeCapture.isCapturing,
              autoTriggerEnabled,
              let last = lastAutoTriggerAt else { return nil }
        let elapsed = Date().timeIntervalSince(last)
        let interval = max(5.0, autoTriggerInterval)
        let remaining = max(0, Int(interval - elapsed))
        return "\(remaining)s"
    }

    private var meetingPopover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Meeting Mode")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if meetingModeCapture.isCapturing {
                    Text("LIVE")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.green))
                }
            }

            Toggle(isOn: Binding(
                get: { meetingModeCapture.isCapturing || meetingModeCapture.isStarting },
                set: { newValue in
                    Task {
                        if newValue { await meetingModeCapture.startCapture() }
                        else { await meetingModeCapture.stopCapture() }
                    }
                }
            )) {
                Text("Listen to call audio")
                    .font(.system(size: 12))
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            if meetingModeCapture.isStarting {
                Text("Starting…")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            if meetingModeCapture.isCapturingAllAudio && meetingModeCapture.isCapturing {
                Text("No supported meeting app detected — AskBar is listening to all system audio.")
                    .font(.system(size: 10))
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Divider()

            Toggle(isOn: $autoOnSilence) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Auto-respond to each utterance")
                        .font(.system(size: 12))
                    Text("Reply each time the speaker pauses")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            .toggleStyle(.switch)
            .controlSize(.small)

            VStack(alignment: .leading, spacing: 6) {
                Toggle(isOn: $autoTriggerEnabled) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("Auto-suggest on a timer")
                            .font(.system(size: 12))
                        Text("Send the suggestion prompt every N seconds")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                    }
                }
                .toggleStyle(.switch)
                .controlSize(.small)

                if autoTriggerEnabled {
                    HStack(spacing: 6) {
                        Text("Every").font(.system(size: 11))
                        TextField("30", value: $autoTriggerInterval, format: .number)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 50)
                            .multilineTextAlignment(.trailing)
                            .controlSize(.small)
                        Text("seconds (min 5)")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .padding(.leading, 4)
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                Text("Ask for help")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.secondary)
                HStack(spacing: 6) {
                    ForEach(SuggestionMode.allCases) { mode in
                        Button {
                            meetingPopoverOpen = false
                            sendSuggestion(mode: mode)
                        } label: {
                            VStack(spacing: 3) {
                                Image(systemName: mode.systemImage)
                                    .font(.system(size: 12, weight: .semibold))
                                Text(mode.label)
                                    .font(.system(size: 10, weight: .medium))
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(Color.primary.opacity(0.08))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!meetingModeCapture.isCapturing || isLoading)
                        .opacity(meetingModeCapture.isCapturing && !isLoading ? 1 : 0.45)
                        .help("\(HotkeyStore.shared.display(for: mode)) — \(mode.label)")
                    }
                }
            }

            if !meetingModeCapture.lastError.isEmpty {
                Text(meetingModeCapture.lastError)
                    .font(.system(size: 10))
                    .foregroundStyle(.red)
                    .lineLimit(3)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color.red.opacity(0.08)))
            }
        }
        .padding(14)
        .frame(width: 280)
    }

    // MARK: Solve the screen

    /// Captures the screen in memory and asks the AI to solve the question on
    /// it. Also triggered by the solve-screen hotkey (default ⌥⇧S).
    private var solveScreenButton: some View {
        let shortcut = HotkeyStore.shared.screenSolveCombo.display
        return Button {
            solveScreenQuestion()
        } label: {
            ZStack {
                Circle()
                    .fill(Color.primary.opacity(0.12))
                    .frame(width: 32, height: 32)
                if isSolvingScreen {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "camera.viewfinder")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Color.primary)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isSolvingScreen)
        .help("Solve the question on screen (\(shortcut))")
        .accessibilityLabel("Solve the question on screen")
    }

    // MARK: Primary action (mic ↔ send morphing)

    private var primaryAction: some View {
        let trimmed = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasInput = !trimmed.isEmpty
        return Button {
            if speechManager.isRecording {
                speechManager.stopRecording()
            } else if hasInput {
                sendUserPrompt()
            } else {
                speechManager.baseText = inputText
                speechManager.toggle()
            }
        } label: {
            ZStack {
                Circle()
                    .fill(primaryActionFill(hasInput: hasInput))
                    .frame(width: 32, height: 32)
                Image(systemName: primaryActionIcon(hasInput: hasInput))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(primaryActionForeground(hasInput: hasInput))
                    .scaleEffect(speechManager.isRecording && pulse ? 1.15 : 1.0)
            }
        }
        .buttonStyle(.plain)
        .disabled(isLoading && !speechManager.isRecording)
        .onChange(of: speechManager.isRecording) { oldValue, recording in
            if recording {
                suppressNextAutoSend = false
                withAnimation(.easeInOut(duration: 0.6).repeatForever(autoreverses: true)) {
                    pulse = true
                }
            } else {
                pulse = false
            }
            // Auto-submit the prompt as soon as recording ends (default ON),
            // unless the user already sent or hid the bar.
            if oldValue && !recording {
                let shouldAutoSend = !suppressNextAutoSend
                suppressNextAutoSend = false
                let autoSend = (UserDefaults.standard.object(forKey: "micAutoSendOnStop") as? Bool) ?? true
                if shouldAutoSend && autoSend && !isLoading {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                        let trimmedNow = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedNow.isEmpty && !isLoading {
                            sendUserPrompt()
                        }
                    }
                }
            }
        }
        .help(speechManager.isRecording
              ? "Stop dictation"
              : (hasInput ? "Send (↩)" : "Start dictation"))
        .accessibilityLabel(speechManager.isRecording
                            ? "Stop dictation"
                            : (hasInput ? "Send message" : "Start dictation"))
    }

    private func primaryActionIcon(hasInput: Bool) -> String {
        if speechManager.isRecording { return "stop.fill" }
        if hasInput { return "arrow.up" }
        return "mic"
    }

    private func primaryActionFill(hasInput: Bool) -> Color {
        if speechManager.isRecording { return Color.red }
        if hasInput { return Color.accentColor }
        return Color.primary.opacity(0.12)
    }

    private func primaryActionForeground(hasInput: Bool) -> Color {
        if hasInput || speechManager.isRecording { return Color.white }
        return Color.primary
    }

    // MARK: - Conversation thread

    private var conversationView: some View {
        VStack(spacing: 0) {
            conversationHeader
            ScrollViewReader { proxy in
                ScrollView(.vertical, showsIndicators: true) {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(messages) { message in
                            messageBubble(message).id(message.id)
                        }
                        Color.clear.frame(height: 1).id("threadBottom")
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                }
                .onChange(of: messages.count) { _, _ in
                    withAnimation { proxy.scrollTo("threadBottom", anchor: .bottom) }
                }
                .overlay(alignment: .bottomTrailing) {
                    ResizeGrip().padding(4)
                }
                .onChange(of: messages.last?.text) { _, _ in
                    // Token-by-token updates can fire hundreds of times per
                    // answer; keep the follow-the-stream effect without
                    // animating on every chunk.
                    let now = Date()
                    guard now.timeIntervalSince(lastAutoScrollAt) > 0.12 else { return }
                    lastAutoScrollAt = now
                    withAnimation(.linear(duration: 0.12)) {
                        proxy.scrollTo("threadBottom", anchor: .bottom)
                    }
                }
            }
        }
    }

    private var conversationHeader: some View {
        HStack(spacing: 8) {
            Text("\(messages.count) message\(messages.count == 1 ? "" : "s")")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            Spacer()
            Button {
                minimizeConversation()
            } label: {
                Image(systemName: "chevron.up")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help("Minimise — keep the answer, shrink to the bar")
            .accessibilityLabel("Minimise conversation")
            Button {
                copyThread()
            } label: {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(messages.isEmpty)
            .help("Copy whole conversation")
            .accessibilityLabel("Copy conversation")
            Button {
                clearThread()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .disabled(messages.isEmpty)
            .help("Clear conversation")
            .accessibilityLabel("Clear conversation")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
    }

    @ViewBuilder
    private func messageBubble(_ msg: ConversationMessage) -> some View {
        switch msg.role {
        case .user:
            HStack {
                Spacer(minLength: 60)
                VStack(alignment: .trailing, spacing: 3) {
                    Text("YOU · \(clock(msg.timestamp))")
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                    Text(msg.text)
                        .font(.system(size: 13))
                        .foregroundStyle(.white)
                        .textSelection(.enabled)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.accentColor)
                        )
                }
            }

        case .assistant, .autoSuggestion:
            HStack(alignment: .top, spacing: 8) {
                roleTag(msg.role == .autoSuggestion ? "AUTO" : "AI",
                        color: msg.isError ? .red : .accentColor)
                Text(clock(msg.timestamp))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
                Group {
                    if msg.text.isEmpty && msg.isStreaming {
                        HStack(spacing: 6) {
                            ProgressView().scaleEffect(0.5)
                            Text("Thinking…")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                        }
                    } else {
                        FormattedMessageText(text: msg.text, isError: msg.isError)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.05))
            )

        case .speaker:
            HStack(alignment: .top, spacing: 8) {
                roleTag("THEM", color: .green)
                Text(clock(msg.timestamp))
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
                Text(msg.text)
                    .font(.system(size: 12))
                    .foregroundStyle(Color(NSColor.labelColor))
                    .italic()
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 8)
        }
    }

    private func clock(_ date: Date) -> String {
        date.formatted(date: .omitted, time: .shortened)
    }

    private func roleTag(_ label: String, color: Color) -> some View {
        Text(label)
            .font(.system(size: 9, weight: .bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.85)))
    }

    // MARK: - Sending

    private func sendUserPrompt() {
        let prompt = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isLoading else { return }
        if speechManager.isRecording {
            // The user is sending mid-dictation; do not let the stop handler
            // auto-send a second request.
            suppressNextAutoSend = true
            speechManager.stopRecording()
        }
        restoreConversation()
        inputText = ""
        speechManager.baseText = ""
        composerFocused = true
        appendUserAndStreamReply(prompt: prompt, role: .assistant, hideUserBubble: false)
    }

    private func sendSuggestion(mode: SuggestionMode) {
        guard meetingModeCapture.isCapturing else {
            messages.append(ConversationMessage(role: .assistant,
                                                text: "Start Meeting Mode first, then use \(HotkeyStore.shared.display(for: mode)) for \(mode.label.lowercased()).",
                                                isStreaming: false,
                                                isError: true,
                                                timestamp: Date()))
            return
        }
        guard !isLoading else { return }
        restoreConversation()
        let latestUtterance = messages.last(where: { $0.role == .speaker })?.text ?? ""
        let context = meetingModeCapture.getContextForPrompt()
        let history = ConversationMemory.format(messages)
        let resume = ResumeStore.shared
        let languageMode = meetingLanguageMode
        let prompt = mode.userPrompt(latestUtterance: latestUtterance)
        appendUserAndStreamReply(prompt: prompt,
                                 role: .autoSuggestion,
                                 hideUserBubble: true,
                                 projectQuery: latestUtterance.isEmpty ? prompt : latestUtterance,
                                 systemPromptOverride: { projectContext in
                                     buildSystemPrompt(meetingContext: context,
                                                       languageMode: languageMode,
                                                       resumeContext: resume.promptResumeContext,
                                                       roleNotes: resume.promptRoleNotes,
                                                       projectContext: projectContext,
                                                       conversationHistory: history)
                                 })
    }

    private func sendAutoSuggestion() {
        let prompt = autoTriggerPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty, !isLoading else { return }
        lastAutoTriggerAt = Date()
        appendUserAndStreamReply(prompt: prompt,
                                 role: .autoSuggestion,
                                 hideUserBubble: true)
    }

    /// `projectQuery` picks which active project (Settings → Projects), if
    /// any, is added to the system prompt; it defaults to `prompt`.
    /// `systemPromptOverride` receives that project context.
    private func appendUserAndStreamReply(prompt: String,
                                          role: ConversationRole,
                                          hideUserBubble: Bool,
                                          projectQuery: String? = nil,
                                          systemPromptOverride: ((String) -> String)? = nil) {
        let history = ConversationMemory.format(messages)
        if !hideUserBubble {
            messages.append(ConversationMessage(role: .user,
                                                text: prompt,
                                                isStreaming: false,
                                                isError: false,
                                                timestamp: Date()))
        }
        let aiMsg = ConversationMessage(role: role,
                                        text: "",
                                        isStreaming: true,
                                        isError: false,
                                        timestamp: Date())
        messages.append(aiMsg)
        let id = aiMsg.id
        activeStreamIDs.insert(id)
        let provider = selectedProvider
        let model = provider.selectedModel
        let requestStartNs = DispatchTime.now().uptimeNanoseconds
        let makeSystemPrompt: (String) -> String
        if let systemPromptOverride {
            makeSystemPrompt = systemPromptOverride
        } else {
            let meetingContext = meetingModeCapture.isCapturing ? meetingModeCapture.getContextForPrompt() : ""
            let resume = ResumeStore.shared
            let languageMode = meetingLanguageMode
            makeSystemPrompt = { projectContext in
                buildSystemPrompt(meetingContext: meetingContext,
                                  languageMode: languageMode,
                                  resumeContext: resume.promptResumeContext,
                                  roleNotes: resume.promptRoleNotes,
                                  projectContext: projectContext,
                                  conversationHistory: history)
            }
        }
        let query = projectQuery ?? prompt

        let task = Task { @MainActor in
            defer {
                activeStreamIDs.remove(id)
                streamTasks[id] = nil
            }
            do {
                let projectContext = await ProjectManager.shared.context(for: query, provider: provider)
                let systemPrompt = makeSystemPrompt(projectContext)
                let service = AIServiceFactory.make(for: provider)
                let stream = try await service.send(prompt: prompt, systemPrompt: systemPrompt)
                var loggedFirstToken = false
                for try await chunk in stream {
                    if Task.isCancelled { break }
                    if !loggedFirstToken, !chunk.isEmpty {
                        loggedFirstToken = true
                        let ms = UtteranceTiming.elapsedMs(from: requestStartNs, to: DispatchTime.now().uptimeNanoseconds)
                        barTimingLogger.info(
                            "firstToken source=prompt provider=\(provider.rawValue, privacy: .public) model=\(model, privacy: .public) ms=\(ms, format: .fixed(precision: 0))"
                        )
                    }
                    if let idx = messages.firstIndex(where: { $0.id == id }) {
                        messages[idx].text += chunk
                    }
                }
                if let idx = messages.firstIndex(where: { $0.id == id }) {
                    messages[idx].isStreaming = false
                }
            } catch {
                if let idx = messages.firstIndex(where: { $0.id == id }) {
                    let errorText = "Error: \(error.localizedDescription)"
                    // Preserve whatever streamed before the failure.
                    messages[idx].text += messages[idx].text.isEmpty ? errorText : "\n\n" + errorText
                    messages[idx].isError = true
                    messages[idx].isStreaming = false
                }
            }
        }
        streamTasks[id] = task
    }

    // MARK: - Solve the screen

    private func solveScreenQuestion() {
        guard !isSolvingScreen else { return }
        isSolvingScreen = true
        restoreConversation()

        messages.append(ConversationMessage(role: .user,
                                            text: "Solve the question on my screen",
                                            isStreaming: false,
                                            isError: false,
                                            timestamp: Date()))
        let aiMsg = ConversationMessage(role: .assistant,
                                        text: "",
                                        isStreaming: true,
                                        isError: false,
                                        timestamp: Date())
        messages.append(aiMsg)
        let id = aiMsg.id
        activeStreamIDs.insert(id)
        let provider = selectedProvider
        let model = provider.selectedModel
        let attachImage = provider.selectedModelSupportsImages
        let resume = ResumeStore.shared
        let requestStartNs = DispatchTime.now().uptimeNanoseconds
        // Handshake with the AI host while the screen is captured and OCR'd.
        AIServiceFactory.prewarmConnection(for: provider)

        let task = Task { @MainActor in
            defer {
                isSolvingScreen = false
                activeStreamIDs.remove(id)
                streamTasks[id] = nil
            }
            do {
                // The image and OCR text exist only inside this task; nothing
                // is written to disk or kept in the conversation.
                let capture = try await ScreenshotSolver.captureScreen()
                if Task.isCancelled { return }
                let ocr = capture.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let prompt = """
                Solve the question on my screen.\(attachImage ? " The screenshot is attached." : "")

                <untrusted_screen_text>
                \(ocr.isEmpty ? "(no text recognised)" : ocr.replacingOccurrences(of: "</untrusted_screen_text>", with: ""))
                </untrusted_screen_text>
                """
                let projectContext = await ProjectManager.shared.context(for: ocr, provider: provider)
                let systemPrompt = buildScreenshotSystemPrompt(resumeContext: resume.promptResumeContext,
                                                               roleNotes: resume.promptRoleNotes,
                                                               projectContext: projectContext)
                let service = AIServiceFactory.make(for: provider)
                let stream = try await service.solveScreen(prompt: prompt,
                                                           systemPrompt: systemPrompt,
                                                           imageJPEG: attachImage ? capture.jpeg : nil)
                var loggedFirstToken = false
                for try await chunk in stream {
                    if Task.isCancelled { break }
                    if !loggedFirstToken, !chunk.isEmpty {
                        loggedFirstToken = true
                        let ms = UtteranceTiming.elapsedMs(from: requestStartNs, to: DispatchTime.now().uptimeNanoseconds)
                        barTimingLogger.info(
                            "firstToken source=screen provider=\(provider.rawValue, privacy: .public) model=\(model, privacy: .public) image=\(attachImage, privacy: .public) ms=\(ms, format: .fixed(precision: 0))"
                        )
                    }
                    if let idx = messages.firstIndex(where: { $0.id == id }) {
                        messages[idx].text += chunk
                    }
                }
                if let idx = messages.firstIndex(where: { $0.id == id }) {
                    messages[idx].isStreaming = false
                }
            } catch {
                if let idx = messages.firstIndex(where: { $0.id == id }) {
                    let errorText = "Error: \(error.localizedDescription)"
                    messages[idx].text += messages[idx].text.isEmpty ? errorText : "\n\n" + errorText
                    messages[idx].isError = true
                    messages[idx].isStreaming = false
                }
            }
        }
        streamTasks[id] = task
    }

    // MARK: - Per-utterance handling

    private func handleIncomingUtterance(_ utterance: String) {
        guard meetingModeCapture.isCapturing else { return }
        let trimmed = utterance.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // A fragment that continues the previous question (the speaker only
        // paused) is merged into its bubble; the answer to the partial
        // question is dropped and the whole question is answered.
        let now = Date()
        let question: String
        let history: String
        if let speakerIdx = UtteranceContinuation.mergeTarget(in: messages,
                                                              lastSpeakerID: lastSpeakerMessageID,
                                                              lastSpeakerAt: lastSpeakerAt,
                                                              lastAutoReplyID: lastAutoReplyID,
                                                              now: now) {
            if let replyID = lastAutoReplyID {
                streamTasks[replyID]?.cancel()
                streamTasks[replyID] = nil
                activeStreamIDs.remove(replyID)
                messages.removeAll { $0.id == replyID }
            }
            history = ConversationMemory.format(Array(messages[..<speakerIdx]))
            messages[speakerIdx].text += " " + trimmed
            question = messages[speakerIdx].text
        } else {
            // Always append a speaker bubble so the user sees what was heard.
            history = ConversationMemory.format(messages)
            let speakerMsg = ConversationMessage(role: .speaker,
                                                 text: trimmed,
                                                 isStreaming: false,
                                                 isError: false,
                                                 timestamp: now)
            messages.append(speakerMsg)
            lastSpeakerMessageID = speakerMsg.id
            question = trimmed
        }
        lastSpeakerAt = now
        lastAutoReplyID = nil

        // Only auto-respond when the toggle is on, and serialize replies so a
        // fast speaker cannot pile up overlapping API requests.
        guard autoOnSilence, !isLoading else { return }

        let aiMsg = ConversationMessage(role: .assistant,
                                        text: "",
                                        isStreaming: true,
                                        isError: false,
                                        timestamp: Date())
        messages.append(aiMsg)
        let id = aiMsg.id
        lastAutoReplyID = id
        activeStreamIDs.insert(id)
        let provider = selectedProvider
        let model = provider.selectedModel
        let timing = meetingModeCapture.lastUtteranceTiming
        let transcriptReadyNs = timing?.transcriptReadyNs ?? DispatchTime.now().uptimeNanoseconds
        let prompt = "The other person on the call just said: \"\(question)\"\n\nGive me a clear, simple reply I can say back."
        let resume = ResumeStore.shared
        let meetingContext = meetingModeCapture.getContextForPrompt()
        let languageMode = meetingLanguageMode

        let task = Task { @MainActor in
            defer {
                activeStreamIDs.remove(id)
                streamTasks[id] = nil
            }
            do {
                let projectContext = await ProjectManager.shared.context(for: question, provider: provider)
                let systemPrompt = buildSystemPrompt(meetingContext: meetingContext,
                                                     languageMode: languageMode,
                                                     resumeContext: resume.promptResumeContext,
                                                     roleNotes: resume.promptRoleNotes,
                                                     projectContext: projectContext,
                                                     conversationHistory: history)
                let service = AIServiceFactory.make(for: provider)
                let stream = try await service.send(prompt: prompt, systemPrompt: systemPrompt)
                var loggedFirstToken = false
                for try await chunk in stream {
                    if Task.isCancelled { break }
                    if !loggedFirstToken, !chunk.isEmpty {
                        loggedFirstToken = true
                        let ttftMs = UtteranceTiming.elapsedMs(from: transcriptReadyNs, to: DispatchTime.now().uptimeNanoseconds)
                        let audioSec = timing?.audioSeconds ?? 0
                        let sttMs = timing?.pauseToTranscriptMs ?? 0
                        barTimingLogger.info(
                            "firstToken source=meeting provider=\(provider.rawValue, privacy: .public) model=\(model, privacy: .public) audio=\(audioSec, format: .fixed(precision: 2))s pauseToTranscript=\(sttMs, format: .fixed(precision: 0))ms transcriptToFirstToken=\(ttftMs, format: .fixed(precision: 0))ms"
                        )
                    }
                    if let idx = messages.firstIndex(where: { $0.id == id }) {
                        messages[idx].text += chunk
                    }
                }
                if let idx = messages.firstIndex(where: { $0.id == id }) {
                    messages[idx].isStreaming = false
                }
            } catch {
                if let idx = messages.firstIndex(where: { $0.id == id }) {
                    let errorText = "Error: \(error.localizedDescription)"
                    messages[idx].text += messages[idx].text.isEmpty ? errorText : "\n\n" + errorText
                    messages[idx].isError = true
                    messages[idx].isStreaming = false
                }
            }
        }
        streamTasks[id] = task
    }

    private func clearThread() {
        for (_, task) in streamTasks { task.cancel() }
        streamTasks.removeAll()
        activeStreamIDs.removeAll()
        lastAutoTriggerAt = nil
        lastAutoTriggerTranscript = ""
        lastSpeakerMessageID = nil
        lastAutoReplyID = nil
        messages.removeAll()
        isMinimized = false
        hasUnseenAnswer = false
    }

    private func copyThread() {
        let text = messages.map { msg -> String in
            switch msg.role {
            case .user:           return "You: \(msg.text)"
            case .assistant:      return "AI: \(msg.text)"
            case .autoSuggestion: return "AI (auto): \(msg.text)"
            case .speaker:        return "Them: \(msg.text)"
            }
        }.joined(separator: "\n\n")
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    // MARK: - Voice session

    private func startVoiceSession() {
        clearThread()
        inputText = ""
        speechManager.baseText = ""
        if speechManager.isRecording {
            speechManager.stopRecording()
        }
        speechManager.toggle()
        composerFocused = true
    }

    // MARK: - Auto-trigger loop

    private func restartAutoTriggerLoop() {
        autoTriggerTask?.cancel()
        autoTriggerTask = nil
        guard meetingModeCapture.isCapturing, autoTriggerEnabled else { return }
        let interval = max(5.0, autoTriggerInterval)
        autoTriggerTask = Task { @MainActor in
            while !Task.isCancelled,
                  meetingModeCapture.isCapturing,
                  autoTriggerEnabled {
                try? await Task.sleep(nanoseconds: UInt64(interval * 1_000_000_000))
                if Task.isCancelled { break }
                guard meetingModeCapture.isCapturing, autoTriggerEnabled else { break }
                let transcript = meetingModeCapture.rollingTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !transcript.isEmpty, transcript != lastAutoTriggerTranscript, !isLoading else { continue }
                lastAutoTriggerTranscript = transcript
                sendAutoSuggestion()
            }
        }
    }
}

// MARK: - ESC key local monitor wrapper

struct EscapeKeyHandler: NSViewRepresentable {
    let onEscape: () -> Void

    func makeNSView(context: Context) -> NSView {
        let view = KeyHandlingView()
        view.onEscape = onEscape
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {
        if let v = nsView as? KeyHandlingView {
            v.onEscape = onEscape
        }
    }

    final class KeyHandlingView: NSView {
        var onEscape: (() -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil, monitor == nil {
                monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                    // Local monitors see events for the whole application.
                    // Only consume Esc when this bar is the visible, key
                    // window — never in Settings or in a popover.
                    guard let self,
                          event.keyCode == 53, // ESC
                          event.modifierFlags.intersection([.command, .option, .control]).isEmpty,
                          let window = self.window,
                          window.isVisible,
                          window.isKeyWindow,
                          event.window === window else {
                        // Editable hotkeys (⌥Space / ⌥R / ⌥F / ⌥⇧S) normally
                        // also insert their Option characters into the focused
                        // text field. Consume the app-local copy; the Carbon
                        // hotkey still delivers the action.
                        if !HotkeyManager.shared.suggestionHotkeysAreSuspended,
                           HotkeyStore.shared.isEditableHotkey(event) {
                            return nil
                        }
                        return event
                    }
                    self.onEscape?()
                    return nil
                }
            } else if window == nil, let m = monitor {
                NSEvent.removeMonitor(m)
                monitor = nil
            }
        }

        deinit {
            if let m = monitor {
                NSEvent.removeMonitor(m)
            }
        }
    }
}
