//
//  ScreenshotSolver.swift
//  AskBar
//
//  One-shot screen capture for "solve the question on my screen".
//
//  Privacy properties (by construction):
//   • Captured with ScreenCaptureKit straight into memory — no file is ever
//     written, nothing goes to the clipboard, no screenshot sound or flash
//     (that's the Screenshot app's behaviour, not ScreenCaptureKit's).
//   • AskBar's own windows are excluded from the image.
//   • The image and OCR text live only in local variables for the duration
//     of one request and are released afterwards; they are never stored in
//     the conversation or UserDefaults.
//   • Text is recognised on-device (Vision). The image itself is only sent to
//     the selected AI provider, and only if that model accepts images
//     (`AIProvider.selectedModelSupportsImages`).
//

import AppKit
import ScreenCaptureKit
import Vision

enum ScreenshotSolverError: LocalizedError {
    case permissionDenied
    case noDisplay

    var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Screen Recording permission is required. Enable AskBar in System Settings → Privacy & Security → Screen & System Audio Recording."
        case .noDisplay:
            return "No display found to capture."
        }
    }
}

/// In-memory result of one capture. Not persisted anywhere.
struct ScreenCaptureResult {
    /// On-device OCR of the screen, top-to-bottom.
    let text: String
    /// Downscaled JPEG for vision-capable models (≤1568 px long side).
    let jpeg: Data
}

enum ScreenshotSolver {

    /// Captures the display the mouse pointer is on (that's where the user
    /// just clicked the camera button or is looking when using the hotkey).
    static func captureScreen() async throws -> ScreenCaptureResult {
        let content: SCShareableContent
        do {
            content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        } catch {
            throw ScreenshotSolverError.permissionDenied
        }

        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        let screenID = screen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID
        guard let display = content.displays.first(where: { $0.displayID == screenID }) ?? content.displays.first else {
            throw ScreenshotSolverError.noDisplay
        }

        let ownPID = ProcessInfo.processInfo.processIdentifier
        let askBar = content.applications.filter { $0.processID == ownPID }
        let filter = SCContentFilter(display: display, excludingApplications: askBar, exceptingWindows: [])

        let scale = screen?.backingScaleFactor ?? 2
        let config = SCStreamConfiguration()
        config.width = Int(CGFloat(display.width) * scale)   // full resolution for OCR
        config.height = Int(CGFloat(display.height) * scale)
        config.showsCursor = false
        config.capturesAudio = false

        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

        async let text = recognizeText(in: image)
        async let jpeg = jpegData(from: image, maxLongSide: 1568)
        return ScreenCaptureResult(text: await text, jpeg: await jpeg)
    }

    // MARK: - OCR (on-device)

    nonisolated private static func recognizeText(in image: CGImage) async -> String {
        await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = false   // keep code / identifiers verbatim
            // Explicit language: automaticallyDetectsLanguage made OCR take ~49 s
            // on a Retina screen vs ~0.2 s with a fixed language (measured).
            request.recognitionLanguages = ["en-US"]
            let handler = VNImageRequestHandler(cgImage: image, options: [:])
            do { try handler.perform([request]) } catch { return "" }
            let observations = request.results ?? []
            // Vision's origin is bottom-left: sort top-to-bottom, then left-to-right.
            let sorted = observations.sorted {
                let a = $0.boundingBox, b = $1.boundingBox
                if abs(a.midY - b.midY) > 0.01 { return a.midY > b.midY }
                return a.minX < b.minX
            }
            return sorted.compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
        }.value
    }

    // MARK: - Downscale + JPEG (in memory)

    nonisolated private static func jpegData(from image: CGImage, maxLongSide: CGFloat) async -> Data {
        await Task.detached(priority: .userInitiated) {
            let w = CGFloat(image.width), h = CGFloat(image.height)
            let ratio = min(1, maxLongSide / max(w, h))
            let size = CGSize(width: (w * ratio).rounded(), height: (h * ratio).rounded())
            let rep = NSBitmapImageRep(bitmapDataPlanes: nil,
                                       pixelsWide: Int(size.width), pixelsHigh: Int(size.height),
                                       bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                       isPlanar: false, colorSpaceName: .deviceRGB,
                                       bytesPerRow: 0, bitsPerPixel: 0)
            guard let rep, let ctx = NSGraphicsContext(bitmapImageRep: rep) else { return Data() }
            ctx.cgContext.interpolationQuality = .high
            ctx.cgContext.draw(image, in: CGRect(origin: .zero, size: size))
            return rep.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) ?? Data()
        }.value
    }
}
