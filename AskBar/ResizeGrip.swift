//
//  ResizeGrip.swift
//  AskBar
//
//  Bottom-right corner grip for resizing the floating panel when the answer
//  is open. Dragging keeps the top-left corner fixed; limits come from the
//  window's minSize / maxSize, and FloatingWindowController saves the result.
//

import SwiftUI
import AppKit

struct ResizeGrip: View {
    var body: some View {
        ZStack {
            Image(systemName: "arrow.up.left.and.arrow.down.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(90))
            ResizeGripHandle()
        }
        .frame(width: 18, height: 18)
        .help("Drag to resize")
    }
}

private struct ResizeGripHandle: NSViewRepresentable {
    func makeNSView(context: Context) -> GripView { GripView() }
    func updateNSView(_ nsView: GripView, context: Context) {}

    final class GripView: NSView {
        private var startMouse: NSPoint = .zero
        private var startFrame: NSRect = .zero

        // Don't let the drag move the window (panel is movable by background).
        override var mouseDownCanMoveWindow: Bool { false }

        override func resetCursorRects() {
            let cursor: NSCursor
            if #available(macOS 15.0, *) {
                cursor = NSCursor.frameResize(position: .bottomRight, directions: .all)
            } else {
                cursor = .crosshair
            }
            addCursorRect(bounds, cursor: cursor)
        }

        override func mouseDown(with event: NSEvent) {
            guard let window else { return }
            startMouse = NSEvent.mouseLocation
            startFrame = window.frame
        }

        override func mouseDragged(with event: NSEvent) {
            guard let window else { return }
            let now = NSEvent.mouseLocation
            let dx = now.x - startMouse.x
            let dy = now.y - startMouse.y   // screen y grows upwards

            var width = startFrame.width + dx
            var height = startFrame.height - dy
            width = min(max(width, window.minSize.width), window.maxSize.width)
            height = min(max(height, window.minSize.height), window.maxSize.height)

            // Keep the top-left corner pinned.
            let frame = NSRect(x: startFrame.minX,
                               y: startFrame.maxY - height,
                               width: width,
                               height: height)
            window.setFrame(frame, display: true)
        }
    }
}
