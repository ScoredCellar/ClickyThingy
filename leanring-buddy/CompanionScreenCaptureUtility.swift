//
//  CompanionScreenCaptureUtility.swift
//  leanring-buddy
//
//  Standalone screenshot capture for the companion voice flow.
//  Decoupled from the legacy ScreenshotManager so the companion mode
//  can capture screenshots independently without session state.
//

import AppKit
import ScreenCaptureKit

struct CompanionScreenCapture {
    let imageData: Data
    let label: String
    let isCursorScreen: Bool
    let displayWidthInPoints: Int
    let displayHeightInPoints: Int
    let displayFrame: CGRect
    let screenshotWidthInPixels: Int
    let screenshotHeightInPixels: Int
}

@MainActor
enum CompanionScreenCaptureUtility {

    /// Captures all connected displays as JPEG data, labeling each with
    /// whether the user's cursor is on that screen. This gives the AI
    /// full context across multiple monitors.
    ///
    /// `userSketchStrokes` are red marks the user drew on screen (global AppKit
    /// coordinates) while holding push-to-talk. They're painted into the
    /// screenshot so the model can see what the user circled or pointed at.
    static func captureAllScreensAsJPEG(
        userSketchStrokes: [[CGPoint]] = [],
        maximumPixelDimension: Int = 1280
    ) async throws -> [CompanionScreenCapture] {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)

        guard !content.displays.isEmpty else {
            throw NSError(domain: "CompanionScreenCapture", code: -1,
                          userInfo: [NSLocalizedDescriptionKey: "No display available for capture"])
        }

        let mouseLocation = NSEvent.mouseLocation

        // Exclude all windows belonging to this app so the AI sees
        // only the user's content, not our overlays or panels.
        let ownBundleIdentifier = Bundle.main.bundleIdentifier
        let ownAppWindows = content.windows.filter { window in
            window.owningApplication?.bundleIdentifier == ownBundleIdentifier
        }

        // Build a lookup from display ID to NSScreen so we can use AppKit-coordinate
        // frames instead of CG-coordinate frames. NSEvent.mouseLocation and NSScreen.frame
        // both use AppKit coordinates (bottom-left origin), while SCDisplay.frame uses
        // Core Graphics coordinates (top-left origin). On multi-display setups, the Y
        // origins differ for secondary displays, which breaks cursor-contains checks
        // and downstream coordinate conversions.
        var nsScreenByDisplayID: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let screenNumber = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                nsScreenByDisplayID[screenNumber] = screen
            }
        }

        // Sort displays so the cursor screen is always first
        let sortedDisplays = content.displays.sorted { displayA, displayB in
            let frameA = nsScreenByDisplayID[displayA.displayID]?.frame ?? displayA.frame
            let frameB = nsScreenByDisplayID[displayB.displayID]?.frame ?? displayB.frame
            let aContainsCursor = frameA.contains(mouseLocation)
            let bContainsCursor = frameB.contains(mouseLocation)
            if aContainsCursor != bContainsCursor { return aContainsCursor }
            return false
        }

        var capturedScreens: [CompanionScreenCapture] = []

        for (displayIndex, display) in sortedDisplays.enumerated() {
            // Use NSScreen.frame (AppKit coordinates, bottom-left origin) so
            // displayFrame is in the same coordinate system as NSEvent.mouseLocation
            // and the overlay window's screenFrame in BlueCursorView.
            let displayFrame = nsScreenByDisplayID[display.displayID]?.frame
                ?? CGRect(x: display.frame.origin.x, y: display.frame.origin.y,
                          width: CGFloat(display.width), height: CGFloat(display.height))
            let isCursorScreen = displayFrame.contains(mouseLocation)

            let filter = SCContentFilter(display: display, excludingWindows: ownAppWindows)

            let configuration = SCStreamConfiguration()
            let maxDimension = maximumPixelDimension
            let aspectRatio = CGFloat(display.width) / CGFloat(display.height)
            if display.width >= display.height {
                configuration.width = maxDimension
                configuration.height = Int(CGFloat(maxDimension) / aspectRatio)
            } else {
                configuration.height = maxDimension
                configuration.width = Int(CGFloat(maxDimension) * aspectRatio)
            }

            let capturedCGImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: configuration
            )

            let cgImage = compositeUserSketchStrokes(
                userSketchStrokes,
                onto: capturedCGImage,
                displayFrame: displayFrame
            )

            guard let jpegData = NSBitmapImageRep(cgImage: cgImage)
                    .representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
                continue
            }

            let screenLabel: String
            if sortedDisplays.count == 1 {
                screenLabel = "user's screen (cursor is here)"
            } else if isCursorScreen {
                screenLabel = "screen \(displayIndex + 1) of \(sortedDisplays.count) — cursor is on this screen (primary focus)"
            } else {
                screenLabel = "screen \(displayIndex + 1) of \(sortedDisplays.count) — secondary screen"
            }

            capturedScreens.append(CompanionScreenCapture(
                imageData: jpegData,
                label: screenLabel,
                isCursorScreen: isCursorScreen,
                displayWidthInPoints: Int(displayFrame.width),
                displayHeightInPoints: Int(displayFrame.height),
                displayFrame: displayFrame,
                screenshotWidthInPixels: configuration.width,
                screenshotHeightInPixels: configuration.height
            ))
        }

        guard !capturedScreens.isEmpty else {
            throw NSError(domain: "CompanionScreenCapture", code: -2,
                          userInfo: [NSLocalizedDescriptionKey: "Failed to capture any screen"])
        }

        return capturedScreens
    }

    /// Paints the user's sketch strokes onto a screenshot in bright red.
    /// Returns the original image untouched when there's nothing to draw.
    private static func compositeUserSketchStrokes(
        _ userSketchStrokes: [[CGPoint]],
        onto screenshotImage: CGImage,
        displayFrame: CGRect
    ) -> CGImage {
        let strokesOnThisDisplay = userSketchStrokes.filter { sketchStroke in
            sketchStroke.contains { displayFrame.insetBy(dx: -20, dy: -20).contains($0) }
        }
        guard !strokesOnThisDisplay.isEmpty else { return screenshotImage }

        let imageWidth = screenshotImage.width
        let imageHeight = screenshotImage.height
        guard let drawingContext = CGContext(
            data: nil,
            width: imageWidth,
            height: imageHeight,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return screenshotImage
        }

        drawingContext.draw(screenshotImage, in: CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))

        // Screenshot pixels per display point.
        let horizontalScale = CGFloat(imageWidth) / displayFrame.width
        let verticalScale = CGFloat(imageHeight) / displayFrame.height

        drawingContext.setStrokeColor(CGColor(red: 1.0, green: 0.2, blue: 0.2, alpha: 0.95))
        drawingContext.setLineWidth(max(3, 4 * horizontalScale))
        drawingContext.setLineCap(.round)
        drawingContext.setLineJoin(.round)

        for sketchStroke in strokesOnThisDisplay {
            // Global AppKit points and CGContext both use a bottom-left origin,
            // so only the display offset and the scale need converting.
            let imagePoints = sketchStroke.map { globalPoint in
                CGPoint(
                    x: (globalPoint.x - displayFrame.minX) * horizontalScale,
                    y: (globalPoint.y - displayFrame.minY) * verticalScale
                )
            }
            guard let firstImagePoint = imagePoints.first else { continue }
            drawingContext.beginPath()
            drawingContext.move(to: firstImagePoint)
            for nextImagePoint in imagePoints.dropFirst() {
                drawingContext.addLine(to: nextImagePoint)
            }
            drawingContext.strokePath()
        }

        return drawingContext.makeImage() ?? screenshotImage
    }
}

// MARK: - Screenshot ⇄ Screen Coordinates

extension CompanionScreenCaptureUtility {
    /// Picks the capture a model referred to by its 1-based screen number,
    /// falling back to the screen the cursor is on.
    static func targetScreenCapture(
        forScreenNumber screenNumber: Int?,
        in screenCaptures: [CompanionScreenCapture]
    ) -> CompanionScreenCapture? {
        if let screenNumber, screenNumber >= 1, screenNumber <= screenCaptures.count {
            return screenCaptures[screenNumber - 1]
        }
        return screenCaptures.first(where: { $0.isCursorScreen }) ?? screenCaptures.first
    }

    /// Converts a point in screenshot pixels (top-left origin) into global
    /// AppKit coordinates (bottom-left origin) on the matching display.
    static func convertScreenshotPointToGlobalPoint(
        screenshotX: Double,
        screenshotY: Double,
        screenCapture: CompanionScreenCapture
    ) -> CGPoint {
        let screenshotWidth = CGFloat(screenCapture.screenshotWidthInPixels)
        let screenshotHeight = CGFloat(screenCapture.screenshotHeightInPixels)
        let displayWidth = CGFloat(screenCapture.displayWidthInPoints)
        let displayHeight = CGFloat(screenCapture.displayHeightInPoints)
        let displayFrame = screenCapture.displayFrame

        let clampedX = max(0, min(CGFloat(screenshotX), screenshotWidth))
        let clampedY = max(0, min(CGFloat(screenshotY), screenshotHeight))

        let displayLocalX = clampedX * (displayWidth / screenshotWidth)
        let displayLocalY = clampedY * (displayHeight / screenshotHeight)
        let appKitLocalY = displayHeight - displayLocalY

        return CGPoint(x: displayLocalX + displayFrame.origin.x, y: appKitLocalY + displayFrame.origin.y)
    }

    /// Converts a length in screenshot pixels (like a circle radius) into display points.
    static func convertScreenshotLengthToPoints(_ screenshotLength: Double, screenCapture: CompanionScreenCapture) -> CGFloat {
        let horizontalScale = CGFloat(screenCapture.displayWidthInPoints) / CGFloat(max(screenCapture.screenshotWidthInPixels, 1))
        return CGFloat(screenshotLength) * horizontalScale
    }

    /// Labels sent alongside each screenshot so the model knows the coordinate space.
    static func makeLabeledImageAttachments(from screenCaptures: [CompanionScreenCapture]) -> [AIImageAttachment] {
        screenCaptures.map { screenCapture in
            AIImageAttachment(
                imageData: screenCapture.imageData,
                mediaType: "image/jpeg",
                label: "\(screenCapture.label) (image dimensions: \(screenCapture.screenshotWidthInPixels)x\(screenCapture.screenshotHeightInPixels) pixels)"
            )
        }
    }
}
