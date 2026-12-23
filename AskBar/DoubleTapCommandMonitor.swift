//
//  DoubleTapCommandMonitor.swift
//  AskBar
//
//  Double-tap ⌘ (left or right) to hide / show AskBar. Hiding only orders the
//  panel out, so the conversation, streaming answers and Meeting Mode keep
//  running exactly as they were.
//
//  A bare modifier can't be a Carbon hotkey, so this uses a listen-only
//  CGEventTap on modifier changes (+ key-downs, only to cancel a tap when ⌘
//  is part of a shortcut like ⌘C). macOS gates this behind Input Monitoring.
//  No key codes or characters are stored — only "a key was pressed".
//

import AppKit
import CoreGraphics

final class DoubleTapCommandMonitor {
    static let shared = DoubleTapCommandMonitor()
    static let enabledKey = "doubleTapCommandEnabled"

    /// Max time ⌘ may be held for a press to count as a tap.
    private let maxTapDuration: TimeInterval = 0.30
    /// Max gap between the two taps.
    private let maxGapBetweenTaps: TimeInterval = 0.45

    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var onDoubleTap: (() -> Void)?

    private var commandDownAt: TimeInterval = 0
    private var pressIsClean = false
    private var lastTapAt: TimeInterval = 0

    private init() {}

    static var isEnabled: Bool {
        (UserDefaults.standard.object(forKey: enabledKey) as? Bool) ?? true
    }

    /// Whether macOS has granted Input Monitoring to AskBar.
    static var hasPermission: Bool { CGPreflightListenEventAccess() }

    /// Shows the system prompt (first time) / registers AskBar in
    /// Privacy & Security → Input Monitoring.
    @discardableResult
    static func requestPermission() -> Bool { CGRequestListenEventAccess() }

    static func openInputMonitoringSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent") {
            NSWorkspace.shared.open(url)
        }
    }

    func start(onDoubleTap: @escaping () -> Void) {
        self.onDoubleTap = onDoubleTap
        guard Self.isEnabled else { return }
        guard eventTap == nil else { return }
        if !Self.hasPermission {
            Self.requestPermission()
            guard Self.hasPermission else { return }   // takes effect after the user allows it
        }

        let mask = (1 << CGEventType.flagsChanged.rawValue) | (1 << CGEventType.keyDown.rawValue)
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                if let refcon {
                    let monitor = Unmanaged<DoubleTapCommandMonitor>.fromOpaque(refcon).takeUnretainedValue()
                    monitor.handle(type: type, event: event)
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: refcon
        ) else { return }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
    }

    func stop() {
        if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: false) }
        if let source = runLoopSource { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        eventTap = nil
        runLoopSource = nil
        resetState()
    }

    /// Re-applies the Settings toggle / newly granted permission.
    func restart() {
        stop()
        if let handler = onDoubleTap { start(onDoubleTap: handler) }
    }

    var isRunning: Bool { eventTap != nil }

    // MARK: - Detection

    func handle(type: CGEventType, event: CGEvent) {   // internal for tests
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            // macOS disables slow taps; turn it back on.
            if let tap = eventTap { CGEvent.tapEnable(tap: tap, enable: true) }
            resetState()

        case .keyDown:
            // ⌘ used as part of a shortcut (⌘C, ⌘Tab…) — not a tap.
            resetState()

        case .flagsChanged:
            let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
            let isCommandKey = keyCode == 55 || keyCode == 54   // left / right ⌘
            let flags = event.flags
            let otherModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskSecondaryFn]
            let now = ProcessInfo.processInfo.systemUptime

            guard isCommandKey, flags.intersection(otherModifiers).isEmpty else {
                resetState()
                return
            }

            if flags.contains(.maskCommand) {
                // ⌘ went down on its own.
                commandDownAt = now
                pressIsClean = true
            } else if pressIsClean {
                // ⌘ released without any other key in between.
                pressIsClean = false
                guard now - commandDownAt <= maxTapDuration else { lastTapAt = 0; return }
                if lastTapAt > 0, now - lastTapAt <= maxGapBetweenTaps {
                    lastTapAt = 0
                    DispatchQueue.main.async { [weak self] in self?.onDoubleTap?() }
                } else {
                    lastTapAt = now
                }
            }

        default:
            break
        }
    }

    private func resetState() {
        pressIsClean = false
        lastTapAt = 0
    }
}
