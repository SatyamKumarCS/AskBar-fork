//
//  FloatingWindowController.swift
//  AskBar
//

import AppKit
import SwiftUI

extension Notification.Name {
    static let askBarStartVoiceSession = Notification.Name("askBarStartVoiceSession")
    static let askBarDidShow = Notification.Name("askBarDidShow")
    static let askBarWillHide = Notification.Name("askBarWillHide")
    static let askBarSolveScreen = Notification.Name("askBarSolveScreen")
}

final class FloatingWindowController: NSObject, NSWindowDelegate {
    private let panel: FloatingPanel
    private let defaultWidth: CGFloat = 620
    private let collapsedHeight: CGFloat = 60
    private let defaultExpandedHeight: CGFloat = 480
    private let positionKey = "barPosition"
    private let widthKey = "barWidth"
    private let expandedHeightKey = "barExpandedHeight"
    private var isExpanded: Bool = false
    private var isAnimatingFrame = false
    /// True while AskBar itself resizes the panel, so only user drags (window
    /// edges or the corner grip) are persisted as the preferred size.
    private var isApplyingFrame = false

    static let minWidth: CGFloat = 420
    static let minExpandedHeight: CGFloat = 180

    /// User-chosen width, shared by the collapsed bar and the expanded view.
    private var barWidth: CGFloat {
        BarWindowGeometry.resolvedLength(stored: UserDefaults.standard.double(forKey: widthKey),
                                         minimum: Self.minWidth,
                                         fallback: defaultWidth)
    }

    /// User-chosen height of the expanded (answer) view.
    private var expandedHeight: CGFloat {
        BarWindowGeometry.resolvedLength(stored: UserDefaults.standard.double(forKey: expandedHeightKey),
                                         minimum: Self.minExpandedHeight,
                                         fallback: defaultExpandedHeight)
    }
    private var collapsedOriginBeforeExpansion: NSPoint?
    private var didMoveWhileExpanded = false
    private var terminationObserver: NSObjectProtocol?

    var isBarVisible: Bool { panel.isVisible }

    override init() {
        let initialFrame = NSRect(x: 0, y: 0, width: 620, height: 60)
        self.panel = FloatingPanel(contentRect: initialFrame)
        self.panel.sharingType = .none
        super.init()

        let host = NSHostingView(rootView: BarView(
            onClose: { [weak self] in
                self?.hideBar()
            },
            onExpansionChange: { [weak self] expanded in
                self?.setExpanded(expanded)
            }
        ))
        host.translatesAutoresizingMaskIntoConstraints = false
        // The panel size comes from expand/collapse and user resizing, not
        // from SwiftUI's preferred content size.
        host.sizingOptions = []
        host.wantsLayer = true
        host.layer?.backgroundColor = NSColor.clear.cgColor
        panel.contentView = host
        panel.delegate = self
        isApplyingFrame = true
        panel.setContentSize(NSSize(width: barWidth, height: collapsedHeight))
        isApplyingFrame = false
        updateResizeLimits()
        panel.invalidateShadow()
        restorePosition()

        terminationObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.savePosition()
        }
    }

    deinit {
        if let terminationObserver {
            NotificationCenter.default.removeObserver(terminationObserver)
        }
    }

    private func setExpanded(_ expanded: Bool) {
        guard expanded != isExpanded else { return }
        isExpanded = expanded
        updateResizeLimits()
        if expanded {
            collapsedOriginBeforeExpansion = panel.frame.origin
            didMoveWhileExpanded = false
            applyFrame(animated: true)
        } else if let saved = collapsedOriginBeforeExpansion, !didMoveWhileExpanded {
            // Expansion may have been clamped upward near the bottom of the
            // screen. Restore the user's original collapsed origin exactly.
            collapsedOriginBeforeExpansion = nil
            animate(to: clampedFrame(origin: saved,
                                     size: fittedSize(height: collapsedHeight, near: saved)))
        } else {
            collapsedOriginBeforeExpansion = nil
            applyFrame(animated: true)
        }
    }

    private func applyFrame(animated: Bool) {
        let oldFrame = panel.frame
        let size = fittedSize(height: isExpanded ? expandedHeight : collapsedHeight,
                              near: oldFrame.origin)
        // Anchor to top edge so the bar stays visually pinned where it is.
        let proposed = NSPoint(x: oldFrame.origin.x,
                               y: oldFrame.maxY - size.height)
        let target = clampedFrame(origin: proposed, size: size)
        if animated {
            animate(to: target)
        } else {
            isApplyingFrame = true
            panel.setFrame(target, display: true)
            isApplyingFrame = false
            panel.invalidateShadow()
        }
    }

    /// The stored width and the given height, shrunk to fit the screen the
    /// bar is on.
    private func fittedSize(height: CGFloat, near origin: NSPoint) -> NSSize {
        let wanted = NSSize(width: barWidth, height: height)
        let probe = NSRect(origin: origin, size: wanted)
        guard let visible = (screenContaining(frame: probe) ?? NSScreen.main)?.visibleFrame else {
            return wanted
        }
        return BarWindowGeometry.fitted(wanted, in: visible.size)
    }

    /// Collapsed: only the width can change. Expanded: width and height,
    /// from a usable minimum up to the screen size.
    private func updateResizeLimits() {
        let screenSize = (panel.screen ?? NSScreen.main)?.visibleFrame.size
            ?? NSSize(width: 3000, height: 2000)
        if isExpanded {
            panel.minSize = NSSize(width: Self.minWidth, height: Self.minExpandedHeight)
            panel.maxSize = screenSize
        } else {
            panel.minSize = NSSize(width: Self.minWidth, height: collapsedHeight)
            panel.maxSize = NSSize(width: screenSize.width, height: collapsedHeight)
        }
    }

    private func animate(to frame: NSRect) {
        isAnimatingFrame = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.25
            context.allowsImplicitAnimation = true
            panel.animator().setFrame(frame, display: true)
        } completionHandler: { [weak self] in
            self?.isAnimatingFrame = false
            self?.panel.invalidateShadow()
        }
    }

    private func clampedFrame(origin: NSPoint, size: NSSize) -> NSRect {
        let probe = NSRect(origin: origin, size: size)
        let screen = screenContaining(frame: probe) ?? NSScreen.main
        var result = probe

        if let visible = screen?.visibleFrame {
            let minX = visible.minX + 4
            let maxX = visible.maxX - size.width - 4
            let minY = visible.minY + 4
            let maxY = visible.maxY - size.height - 4
            result.origin.x = min(max(origin.x, minX), max(minX, maxX))
            result.origin.y = min(max(origin.y, minY), max(minY, maxY))
        }
        return result
    }

    /// The screen whose visible area overlaps `frame` the most. Using the
    /// largest intersection avoids teleporting the bar to the main display
    /// when its bottom-left corner happens to sit just outside a screen.
    private func screenContaining(frame: NSRect) -> NSScreen? {
        var best: (screen: NSScreen, area: CGFloat)?
        for screen in NSScreen.screens {
            let intersection = screen.visibleFrame.intersection(frame)
            guard !intersection.isNull else { continue }
            let area = intersection.width * intersection.height
            if area > (best?.area ?? 0) {
                best = (screen, area)
            }
        }
        return best?.screen
    }

    private func restorePosition() {
        let defaults = UserDefaults.standard
        if let xStr = defaults.string(forKey: "\(positionKey)_x"),
           let yStr = defaults.string(forKey: "\(positionKey)_y"),
           let x = Double(xStr), let y = Double(yStr) {
            let candidate = NSRect(x: x, y: y, width: barWidth, height: collapsedHeight)
            if isSufficientlyVisible(candidate) {
                panel.setFrameOrigin(candidate.origin)
                return
            }
            // Saved position is on a screen that no longer exists (e.g. an
            // external monitor that's been disconnected). Fall through to the
            // default placement so the bar isn't stranded offscreen.
        }
        placeAtDefaultPosition()
    }

    private func placeAtDefaultPosition() {
        guard let screen = NSScreen.main else { return }
        let frame = screen.visibleFrame
        let height = panel.frame.height
        let width = panel.frame.width
        let proposed = NSPoint(x: frame.midX - width / 2,
                               y: frame.maxY - frame.height * 0.28 - height)
        panel.setFrameOrigin(clampedFrame(origin: proposed,
                                          size: NSSize(width: width, height: height)).origin)
    }

    private func isSufficientlyVisible(_ rect: NSRect) -> Bool {
        for screen in NSScreen.screens {
            let intersection = screen.visibleFrame.intersection(rect)
            if !intersection.isNull, intersection.width > 80, intersection.height > 20 {
                return true
            }
        }
        return false
    }

    private func savePosition() {
        let origin = panel.frame.origin
        let defaults = UserDefaults.standard
        defaults.set(String(Double(origin.x)), forKey: "\(positionKey)_x")
        // Persist the collapsed-height origin anchored to the top edge, so a
        // window dragged while expanded doesn't restore 420pt too low.
        let y = BarWindowGeometry.persistedOriginY(currentMaxY: panel.frame.maxY,
                                                   collapsedHeight: collapsedHeight)
        defaults.set(String(Double(y)), forKey: "\(positionKey)_y")
    }

    func showBar() {
        // If the display configuration changed (monitor disconnected, etc.)
        // since we last positioned the bar, recover by re-placing it.
        if !isSufficientlyVisible(panel.frame) {
            placeAtDefaultPosition()
        }
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        NotificationCenter.default.post(name: .askBarDidShow, object: nil)
    }

    /// Back to the default size and placement (menu → Reset Bar Position).
    func resetPosition() {
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "\(positionKey)_x")
        defaults.removeObject(forKey: "\(positionKey)_y")
        defaults.removeObject(forKey: widthKey)
        defaults.removeObject(forKey: expandedHeightKey)
        applyFrame(animated: false)
        placeAtDefaultPosition()
        showBar()
    }

    func startVoiceSessionFromShortcut() {
        showBar()
        NotificationCenter.default.post(name: .askBarStartVoiceSession, object: nil)
    }

    func solveScreenFromShortcut() {
        showBar()
        NotificationCenter.default.post(name: .askBarSolveScreen, object: nil)
    }

    func hideBar() {
        NotificationCenter.default.post(name: .askBarWillHide, object: nil)
        panel.orderOut(nil)
    }

    func toggleBar() {
        if panel.isVisible {
            hideBar()
        } else {
            showBar()
        }
    }

    // MARK: - NSWindowDelegate
    func windowDidMove(_ notification: Notification) {
        savePosition()
        if isExpanded, !isAnimatingFrame {
            didMoveWhileExpanded = true
        }
    }

    /// Remember the size the user drags to (window edges or the corner grip).
    func windowDidResize(_ notification: Notification) {
        if !isAnimatingFrame, !isApplyingFrame {
            let size = panel.frame.size
            let defaults = UserDefaults.standard
            defaults.set(Double(size.width), forKey: widthKey)
            if isExpanded {
                defaults.set(Double(size.height), forKey: expandedHeightKey)
            }
        }
        savePosition()
    }
}
