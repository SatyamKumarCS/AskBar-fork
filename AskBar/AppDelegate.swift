//
//  AppDelegate.swift
//  AskBar
//

import AppKit
import SwiftUI
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    var floatingWindowController: FloatingWindowController?
    private var settingsWindow: NSWindow?
    private var settingsBarWasVisible = false
    private var defaultsObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    private var showHideMenuItem: NSMenuItem?
    private var meetingMenuItem: NSMenuItem?
    private var solveScreenMenuItem: NSMenuItem?
    private var resetMenuItem: NSMenuItem?
    private var suggestionMenuItems: [NSMenuItem] = []

    deinit {
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Before any window exists: keep every AskBar window, including
        // popovers, tooltips and menus, out of screenshots, recordings and
        // screen sharing.
        CapturePrivacy.install()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Status bar icon: Stealth-style waveform state so the menu bar shows
        // whether AskBar is listening.
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = item.button {
            button.imageScaling = .scaleProportionallyDown
            button.setAccessibilityLabel("AskBar")
        }

        let menu = NSMenu()
        menu.delegate = self
        menu.autoenablesItems = false

        let showItem = NSMenuItem(title: "Show AskBar", action: #selector(toggleBar), keyEquivalent: "")
        showItem.target = self
        menu.addItem(showItem)
        showHideMenuItem = showItem

        let meetingItem = NSMenuItem(title: "Start Meeting Mode", action: #selector(toggleMeetingMode), keyEquivalent: "")
        meetingItem.target = self
        menu.addItem(meetingItem)
        meetingMenuItem = meetingItem

        let solveItem = NSMenuItem(title: "Solve Screen (\(HotkeyStore.shared.screenSolveCombo.display))",
                                   action: #selector(solveScreen), keyEquivalent: "")
        solveItem.target = self
        menu.addItem(solveItem)
        solveScreenMenuItem = solveItem

        menu.addItem(NSMenuItem.separator())

        for mode in SuggestionMode.allCases {
            let action: Selector
            switch mode {
            case .reply: action = #selector(suggestReply)
            case .recap: action = #selector(suggestRecap)
            case .followUp: action = #selector(suggestFollowUp)
            }
            let item = NSMenuItem(title: "\(mode.label) (\(HotkeyStore.shared.display(for: mode)))", action: action, keyEquivalent: "")
            item.target = self
            item.isEnabled = false
            menu.addItem(item)
            suggestionMenuItems.append(item)
        }

        menu.addItem(NSMenuItem.separator())

        let settingsItem = NSMenuItem(title: "Settings…", action: #selector(openSettings), keyEquivalent: ",")
        settingsItem.target = self
        menu.addItem(settingsItem)

        let resetItem = NSMenuItem(title: "Reset Bar Position", action: #selector(resetBarPosition), keyEquivalent: "")
        resetItem.target = self
        menu.addItem(resetItem)
        resetMenuItem = resetItem

        menu.addItem(NSMenuItem.separator())

        let quitItem = NSMenuItem(title: "Quit AskBar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item

        // Pick the first provider that already has an API key saved.
        AIProvider.syncSelectedProvider()

        // Floating window
        let controller = FloatingWindowController()
        self.floatingWindowController = controller
        controller.showBar()

        updateStatusItem()

        // Global hotkeys (Carbon: no Accessibility permission required)
        HotkeyManager.shared.register(
            toggleCallback: { [weak self] in
                self?.toggleBar()
            },
            voiceSessionCallback: { [weak self] in
                let enabled = (UserDefaults.standard.object(forKey: "voiceSessionShortcutEnabled") as? Bool) ?? true
                guard enabled, let self, self.settingsWindow?.isVisible != true else { return }
                self.floatingWindowController?.startVoiceSessionFromShortcut()
                self.updateStatusItem()
            },
            suggestionCallback: { [weak self] mode in
                self?.requestSuggestion(mode)
            },
            screenSolveCallback: { [weak self] in
                self?.solveScreen()
            }
        )
        applyVoiceSessionShortcutSetting()

        // Double-tap ⌘ to hide / show. Hiding only orders the panel out, so
        // the conversation and Meeting Mode keep running.
        DoubleTapCommandMonitor.shared.start { [weak self] in
            self?.toggleBar()
        }

        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.applyVoiceSessionShortcutSetting()
        }

        // Keep the waveform/slash state and menu commands in sync with the app.
        MeetingAudioCapture.shared.$isCapturing
            .merge(with: MeetingAudioCapture.shared.$isStarting)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
            .store(in: &cancellables)

        SpeechManager.shared.$isRecording
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.updateStatusItem() }
            .store(in: &cancellables)

        // Re-register and relabel the editable hotkeys whenever Settings
        // records a new shortcut.
        HotkeyStore.shared.$combos
            .map { _ in () }
            .merge(with: HotkeyStore.shared.$screenSolveCombo.map { _ in () })
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                HotkeyManager.shared.reloadSuggestionHotkeys()
                self?.updateStatusItem()
            }
            .store(in: &cancellables)
    }

    private func updateStatusItem() {
        guard let button = statusItem?.button else { return }
        let meeting = MeetingAudioCapture.shared
        let listening = meeting.isCapturing || SpeechManager.shared.isRecording
        let symbol = listening ? "waveform" : "waveform.slash"
        let image = NSImage(systemSymbolName: symbol,
                            accessibilityDescription: listening ? "AskBar listening" : "AskBar idle")
            ?? NSImage(systemSymbolName: "sparkle", accessibilityDescription: "AskBar")
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        button.image = image
        button.toolTip = listening ? "AskBar — listening" : "AskBar — idle (⌘⇧Space)"
        button.setAccessibilityLabel(listening ? "AskBar listening" : "AskBar idle")

        showHideMenuItem?.title = floatingWindowController?.isBarVisible == true ? "Hide AskBar" : "Show AskBar"
        showHideMenuItem?.isEnabled = settingsWindow?.isVisible != true
        resetMenuItem?.isEnabled = settingsWindow?.isVisible != true

        meetingMenuItem?.title = meeting.isCapturing
            ? "Stop Meeting Mode"
            : (meeting.isStarting ? "Starting Meeting Mode…" : "Start Meeting Mode")
        meetingMenuItem?.isEnabled = !meeting.isStarting

        solveScreenMenuItem?.title = "Solve Screen (\(HotkeyStore.shared.screenSolveCombo.display))"
        solveScreenMenuItem?.isEnabled = settingsWindow?.isVisible != true

        for (index, item) in suggestionMenuItems.enumerated() {
            guard index < SuggestionMode.allCases.count else { continue }
            let mode = SuggestionMode.allCases[index]
            item.title = "\(mode.label) (\(HotkeyStore.shared.display(for: mode)))"
            item.isEnabled = meeting.isCapturing
        }
    }

    /// If Input Monitoring was just granted (or the setting turned on),
    /// start listening for double-tap ⌘ without a relaunch.
    func applicationDidBecomeActive(_ notification: Notification) {
        let monitor = DoubleTapCommandMonitor.shared
        if DoubleTapCommandMonitor.isEnabled && !monitor.isRunning && DoubleTapCommandMonitor.hasPermission {
            monitor.restart()
        }
    }

    func menuWillOpen(_ menu: NSMenu) {
        updateStatusItem()
    }

    private func applyVoiceSessionShortcutSetting() {
        let enabled = (UserDefaults.standard.object(forKey: "voiceSessionShortcutEnabled") as? Bool) ?? true
        HotkeyManager.shared.setVoiceSessionEnabled(enabled)
    }

    @objc private func toggleBar() {
        guard settingsWindow?.isVisible != true else { return }
        guard let controller = floatingWindowController else { return }
        if controller.isBarVisible {
            controller.hideBar()
        } else {
            controller.showBar()
        }
        updateStatusItem()
    }

    @objc private func toggleMeetingMode() {
        Task { @MainActor in
            let capture = MeetingAudioCapture.shared
            if capture.isCapturing || capture.isStarting {
                await capture.stopCapture()
            } else {
                await capture.startCapture()
            }
            updateStatusItem()
        }
    }

    @objc private func suggestReply() {
        requestSuggestion(.reply)
    }

    @objc private func suggestRecap() {
        requestSuggestion(.recap)
    }

    @objc private func suggestFollowUp() {
        requestSuggestion(.followUp)
    }

    /// Capture the screen and answer the question on it. Ignored while
    /// Settings is open so the bar never pops up over it.
    @objc private func solveScreen() {
        guard settingsWindow?.isVisible != true else { return }
        floatingWindowController?.solveScreenFromShortcut()
        updateStatusItem()
    }

    private func requestSuggestion(_ mode: SuggestionMode) {
        // Bring the bar forward so the answer is visible, but never on top of
        // Settings (the bug that was just fixed).
        if settingsWindow?.isVisible != true {
            floatingWindowController?.showBar()
        }
        NotificationCenter.default.post(name: .askBarSuggestionRequested, object: mode)
        updateStatusItem()
    }

    @objc func openSettings() {
        if let window = settingsWindow {
            presentSettings(window)
            return
        }
        let hosting = NSHostingController(rootView: SettingsView())
        let window = NSWindow(contentViewController: hosting)
        window.delegate = self
        window.sharingType = .none
        window.title = "AskBar Settings"
        window.styleMask = [.titled, .closable]
        window.setContentSize(NSSize(width: 600, height: 620))
        window.isReleasedWhenClosed = false
        window.center()
        self.settingsWindow = window
        presentSettings(window)
    }

    /// The floating bar sits above normal windows, so hide it while Settings is
    /// on screen. Restore it when Settings closes if it was open beforehand.
    private func presentSettings(_ window: NSWindow) {
        if floatingWindowController?.isBarVisible == true {
            settingsBarWasVisible = true
            floatingWindowController?.hideBar()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        updateStatusItem()
    }

    func windowWillClose(_ notification: Notification) {
        guard let window = notification.object as? NSWindow,
              window === settingsWindow else { return }
        if settingsBarWasVisible {
            settingsBarWasVisible = false
            // Wait until the Settings window has finished closing; showing the
            // panel from inside windowWillClose can be undone by the close.
            DispatchQueue.main.async { [weak self] in
                self?.floatingWindowController?.showBar()
                self?.updateStatusItem()
            }
        } else {
            updateStatusItem()
        }
    }

    @objc func resetBarPosition() {
        guard settingsWindow?.isVisible != true else { return }
        floatingWindowController?.resetPosition()
        updateStatusItem()
    }
}
