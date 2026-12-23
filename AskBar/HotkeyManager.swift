//
//  HotkeyManager.swift
//  AskBar
//
//  Uses Carbon's RegisterEventHotKey API. Unlike CGEvent taps this:
//   - does NOT require Accessibility permission
//   - is reserved at the OS level so the keystroke is not consumed by other apps
//   - survives sleep/wake cycles and Mission Control changes
//   - never gets "disabled by timeout" the way event taps do
//

import AppKit
import Carbon.HIToolbox

final class HotkeyManager {
    static let shared = HotkeyManager()

    private var toggleCallback: (() -> Void)?
    private var voiceSessionCallback: (() -> Void)?
    private var suggestionCallback: ((SuggestionMode) -> Void)?
    private var screenSolveCallback: (() -> Void)?

    private var toggleHotKeyRef: EventHotKeyRef?
    private var voiceHotKeyRef: EventHotKeyRef?
    private var replyHotKeyRef: EventHotKeyRef?
    private var recapHotKeyRef: EventHotKeyRef?
    private var followUpHotKeyRef: EventHotKeyRef?
    private var screenSolveHotKeyRef: EventHotKeyRef?
    private var eventHandlerRef: EventHandlerRef?
    private var voiceSessionEnabled = true
    private var suggestionHotKeysSuspended = false

    var suggestionHotkeysAreSuspended: Bool { suggestionHotKeysSuspended }

    // Distinct 4-char IDs so the global event handler knows which fired.
    private let toggleHotKeyID: UInt32 = 0x41534B31 // 'ASK1'
    private let voiceHotKeyID:  UInt32 = 0x41534B32 // 'ASK2'
    private let replyHotKeyID:  UInt32 = 0x41534B33 // 'ASK3'
    private let recapHotKeyID:  UInt32 = 0x41534B34 // 'ASK4'
    private let followUpHotKeyID: UInt32 = 0x41534B35 // 'ASK5'
    private let screenSolveHotKeyID: UInt32 = 0x41534B36 // 'ASK6'
    private let signature:      OSType = 0x41534B72 // 'ASKr'

    private init() {}

    func register(toggleCallback: @escaping () -> Void,
                  voiceSessionCallback: @escaping () -> Void,
                  suggestionCallback: @escaping (SuggestionMode) -> Void,
                  screenSolveCallback: @escaping () -> Void) {
        self.toggleCallback = toggleCallback
        self.voiceSessionCallback = voiceSessionCallback
        self.suggestionCallback = suggestionCallback
        self.screenSolveCallback = screenSolveCallback

        installEventHandlerIfNeeded()
        registerHotKeys()
    }

    /// ⌘⇧V is only reserved while the feature is enabled. Otherwise it would
    /// keep shadowing "Paste and Match Style" system-wide.
    func setVoiceSessionEnabled(_ enabled: Bool) {
        guard enabled != voiceSessionEnabled else { return }
        voiceSessionEnabled = enabled
        if enabled {
            registerVoiceHotKey()
        } else {
            if let ref = voiceHotKeyRef {
                UnregisterEventHotKey(ref)
                voiceHotKeyRef = nil
            }
        }
    }

    // MARK: - Setup

    private func installEventHandlerIfNeeded() {
        guard eventHandlerRef == nil else { return }

        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()

        let status = InstallEventHandler(
            GetApplicationEventTarget(),
            { (_, eventRef, userData) -> OSStatus in
                guard let eventRef = eventRef, let userData = userData else {
                    return OSStatus(eventNotHandledErr)
                }
                var hkID = EventHotKeyID()
                let err = GetEventParameter(
                    eventRef,
                    EventParamName(kEventParamDirectObject),
                    EventParamType(typeEventHotKeyID),
                    nil,
                    MemoryLayout<EventHotKeyID>.size,
                    nil,
                    &hkID
                )
                guard err == noErr else { return err }

                let manager = Unmanaged<HotkeyManager>.fromOpaque(userData).takeUnretainedValue()
                manager.handleHotKey(id: hkID.id)
                return noErr
            },
            1,
            &spec,
            selfPtr,
            &eventHandlerRef
        )

        if status != noErr {
            print("AskBar: InstallEventHandler failed (status=\(status))")
        }
    }

    private func registerHotKeys() {
        // ⌘⇧Space – toggle bar
        registerHotKey(keyCode: UInt32(kVK_Space),
                       modifiers: UInt32(cmdKey | shiftKey),
                       id: toggleHotKeyID,
                       ref: &toggleHotKeyRef,
                       label: "⌘⇧Space (toggle)")

        if voiceSessionEnabled {
            registerVoiceHotKey()
        }

        registerSuggestionHotKeys()
    }

    private func registerVoiceHotKey() {
        // ⌘⇧V – new voice session
        registerHotKey(keyCode: UInt32(kVK_ANSI_V),
                       modifiers: UInt32(cmdKey | shiftKey),
                       id: voiceHotKeyID,
                       ref: &voiceHotKeyRef,
                       label: "⌘⇧V (voice session)")
    }

    // MARK: - Suggestion hotkeys

    // The recorder-editable hotkeys (three suggestions + solve screen) are
    // registered, suspended and reloaded together.

    /// Re-register the editable hotkeys after the user records a new one.
    func reloadSuggestionHotkeys() {
        registerSuggestionHotKeys()
    }

    /// While the Settings recorder is listening, release all editable hotkeys so
    /// pressing the current shortcut can actually reach the recorder.
    func setSuggestionHotKeysSuspended(_ suspended: Bool) {
        guard suspended != suggestionHotKeysSuspended else { return }
        suggestionHotKeysSuspended = suspended
        if suspended {
            unregisterSuggestionHotKeys()
        } else {
            registerSuggestionHotKeys()
        }
    }

    private func unregisterSuggestionHotKeys() {
        if let ref = replyHotKeyRef { UnregisterEventHotKey(ref); replyHotKeyRef = nil }
        if let ref = recapHotKeyRef { UnregisterEventHotKey(ref); recapHotKeyRef = nil }
        if let ref = followUpHotKeyRef { UnregisterEventHotKey(ref); followUpHotKeyRef = nil }
        if let ref = screenSolveHotKeyRef { UnregisterEventHotKey(ref); screenSolveHotKeyRef = nil }
    }

    private func registerSuggestionHotKeys() {
        unregisterSuggestionHotKeys()
        guard !suggestionHotKeysSuspended else { return }

        let store = HotkeyStore.shared
        let reply = store.combo(for: .reply)
        registerHotKey(keyCode: reply.keyCode,
                       modifiers: reply.modifiers,
                       id: replyHotKeyID,
                       ref: &replyHotKeyRef,
                       label: "\(reply.display) (suggest reply)")

        let recap = store.combo(for: .recap)
        registerHotKey(keyCode: recap.keyCode,
                       modifiers: recap.modifiers,
                       id: recapHotKeyID,
                       ref: &recapHotKeyRef,
                       label: "\(recap.display) (recap)")

        let followUp = store.combo(for: .followUp)
        registerHotKey(keyCode: followUp.keyCode,
                       modifiers: followUp.modifiers,
                       id: followUpHotKeyID,
                       ref: &followUpHotKeyRef,
                       label: "\(followUp.display) (follow-up)")

        let screenSolve = store.screenSolveCombo
        registerHotKey(keyCode: screenSolve.keyCode,
                       modifiers: screenSolve.modifiers,
                       id: screenSolveHotKeyID,
                       ref: &screenSolveHotKeyRef,
                       label: "\(screenSolve.display) (solve screen)")
    }

    private func registerHotKey(keyCode: UInt32,
                                modifiers: UInt32,
                                id: UInt32,
                                ref: inout EventHotKeyRef?,
                                label: String) {
        // Unregister any previous registration before re-registering.
        if let existing = ref {
            UnregisterEventHotKey(existing)
            ref = nil
        }

        let hkID = EventHotKeyID(signature: signature, id: id)
        let status = RegisterEventHotKey(
            keyCode,
            modifiers,
            hkID,
            GetApplicationEventTarget(),
            0,
            &ref
        )

        if status != noErr {
            print("AskBar: RegisterEventHotKey failed for \(label) (status=\(status)). " +
                  "Another app may already own this combination.")
        } else {
            print("AskBar: registered hotkey \(label)")
        }
    }

    // MARK: - Dispatch

    private func handleHotKey(id: UInt32) {
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            switch id {
            case self.toggleHotKeyID:
                self.toggleCallback?()
            case self.voiceHotKeyID:
                self.voiceSessionCallback?()
            case self.replyHotKeyID:
                self.suggestionCallback?(.reply)
            case self.recapHotKeyID:
                self.suggestionCallback?(.recap)
            case self.followUpHotKeyID:
                self.suggestionCallback?(.followUp)
            case self.screenSolveHotKeyID:
                self.screenSolveCallback?()
            default:
                break
            }
        }
    }

    deinit {
        if let ref = toggleHotKeyRef { UnregisterEventHotKey(ref) }
        if let ref = voiceHotKeyRef  { UnregisterEventHotKey(ref) }
        if let ref = replyHotKeyRef { UnregisterEventHotKey(ref) }
        if let ref = recapHotKeyRef { UnregisterEventHotKey(ref) }
        if let ref = followUpHotKeyRef { UnregisterEventHotKey(ref) }
        if let ref = screenSolveHotKeyRef { UnregisterEventHotKey(ref) }
        if let handler = eventHandlerRef { RemoveEventHandler(handler) }
    }
}
