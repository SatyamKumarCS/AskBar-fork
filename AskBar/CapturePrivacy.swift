//
//  CapturePrivacy.swift
//  AskBar
//
//  Keeps EVERY AskBar window out of screenshots, screen recordings and screen
//  sharing — not just the bar and Settings (which set `sharingType = .none`
//  themselves), but also windows AppKit creates on our behalf: popovers,
//  tooltips, pop-up menus, sheets and alerts.
//
//  Those system-created windows don't inherit `sharingType`, so we hook the
//  single place every window passes through on its way on screen
//  (`-[NSWindow orderWindow:relativeTo:]`, used by orderFront /
//  makeKeyAndOrderFront / popover and tooltip display) and mark it
//  `.none` before it is ever composited. A sweep on every app update is a
//  fallback for anything that slips past.
//

import AppKit

enum CapturePrivacy {
    private static var installed = false
    private static var updateObserver: NSObjectProtocol?

    /// Call once at launch, before any window is shown.
    @MainActor
    static func install() {
        guard !installed else { return }
        installed = true

        if let original = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.order(_:relativeTo:))),
           let replacement = class_getInstanceMethod(NSWindow.self, #selector(NSWindow.askBar_privateOrder(_:relativeTo:))) {
            method_exchangeImplementations(original, replacement)
        }

        updateObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didUpdateNotification,
            object: nil,
            queue: .main
        ) { _ in
            MainActor.assumeIsolated { hideAllWindows() }
        }
        hideAllWindows()
    }

    @MainActor
    static func hideAllWindows() {
        for window in NSApp.windows where window.sharingType != .none {
            window.sharingType = .none
        }
    }
}

extension NSWindow {
    /// Swapped with `order(_:relativeTo:)` by `CapturePrivacy.install()`;
    /// calling `askBar_privateOrder` here invokes the original implementation.
    @objc func askBar_privateOrder(_ place: NSWindow.OrderingMode, relativeTo otherWin: Int) {
        if sharingType != .none {
            sharingType = .none
        }
        askBar_privateOrder(place, relativeTo: otherWin)
    }
}
