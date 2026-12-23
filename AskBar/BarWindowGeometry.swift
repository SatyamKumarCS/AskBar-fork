//
//  BarWindowGeometry.swift
//  AskBar
//
//  Pure window-geometry math shared with the unit tests.
//

import Foundation

enum BarWindowGeometry {
    /// The Y origin to persist for the bar. AskBar anchors expansion to the
    /// top edge, so a window that is expanded when the app quits would restore
    /// too low on the next launch. Persist the collapsed-height origin anchored
    /// to the current top edge instead.
    static func persistedOriginY(currentMaxY: CGFloat, collapsedHeight: CGFloat) -> CGFloat {
        currentMaxY - collapsedHeight
    }

    /// A user-chosen bar width or expanded height read from UserDefaults.
    /// Missing values read as 0, so anything below `minimum` falls back to
    /// the default size.
    static func resolvedLength(stored: Double, minimum: CGFloat, fallback: CGFloat) -> CGFloat {
        stored >= Double(minimum) ? CGFloat(stored) : fallback
    }

    /// Shrinks a stored size so it fits the screen's visible area (minus a
    /// small margin), e.g. after moving from a large external display.
    static func fitted(_ size: CGSize, in visible: CGSize, margin: CGFloat = 8) -> CGSize {
        CGSize(width: min(size.width, max(visible.width - margin, 0)),
               height: min(size.height, max(visible.height - margin, 0)))
    }
}
