import AppKit
import ImageIO
import os
import ScreenCaptureKit
import UniformTypeIdentifiers

/// Captures part of the screen or of one window as PNG. Tilde's own windows never appear in
/// a capture, except Tilde's browser when it is the window being annotated.
enum ScreenCapture {
    static var isAllowed: Bool {
        CGPreflightScreenCaptureAccess()
    }

    /// Whether Screen Recording is on for Tilde in System Settings now. `isAllowed` stays
    /// false until the next start of Tilde; ScreenCaptureKit follows the switch. Can show
    /// the question of macOS when Tilde has not asked for the permission yet.
    static func isSwitchedOn() async -> Bool {
        (try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)) != nil
    }

    /// A filter of the display that `frame`, a window's frame in Quartz coordinates, is most
    /// on, which shows only the windows of that window's app; and the display's frame, which a
    /// capture's `sourceRect` is relative to. Nil when the window is on no display.
    ///
    /// The filter leaves the other apps out, as a capture of the screen does, and names no
    /// window: for a filter of one window (`desktopIndependentWindow`, or a display filter that
    /// includes it) macOS puts a window of its window sharing (NSLocalWindowSharingWindow) in
    /// that window's app, and AppKit asserts on it in some apps, such as Electron ones, which
    /// crash.
    static func filter(
        showingAppOf window: SCWindow, at frame: CGRect, content: SCShareableContent
    ) -> (filter: SCContentFilter, display: CGRect)? {
        let display = content.displays.max { first, second in
            area(of: first.frame.intersection(frame)) < area(of: second.frame.intersection(frame))
        }
        guard let display, display.frame.intersects(frame), let owner = window.owningApplication else {
            return nil
        }
        let others = content.applications.filter { $0.processID != owner.processID }
        return (SCContentFilter(display: display, excludingApplications: others, exceptingWindows: []), display.frame)
    }

    private static func area(of rect: CGRect) -> CGFloat {
        rect.isNull ? 0 : rect.width * rect.height
    }

    /// Captures `rect` of the screen (Quartz coordinates) without Tilde's windows, except the
    /// ones in `keeping`. When `outline` is given, the image gets a blue outline around that
    /// rect so the agent sees which element was meant. The long side is at most `maxSide`
    /// pixels. Returns nil when Screen Recording is not allowed or the capture fails.
    static func png(of rect: CGRect, outline: CGRect?, keeping ownWindowIDs: Set<CGWindowID>, maxSide: Double) async -> Data? {
        guard let capture = await image(of: rect, keeping: ownWindowIDs, maxSide: maxSide) else {
            return nil
        }
        let box = outline.map { $0.offsetBy(dx: -capture.area.minX, dy: -capture.area.minY) }
        return png(from: capture.image, outline: box, scale: capture.scale, maxSide: maxSide)
    }

    /// Captures `rect` of the screen (Quartz coordinates) without Tilde's windows, except the
    /// ones in `keeping`. `scaleOverride` caps pixels per point (e.g. 1 for blurs); `maxSide` caps
    /// the captured long side on GPU so callers avoid software downscaling.
    static func image(
        of rect: CGRect, keeping ownWindowIDs: Set<CGWindowID>, scaleOverride: CGFloat? = nil, maxSide: Double? = nil
    ) async -> (image: CGImage, area: CGRect, scale: CGFloat)? {
        guard isAllowed else {
            return nil
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            let center = CGPoint(x: rect.midX, y: rect.midY)
            guard let display = content.displays.first(where: { $0.frame.contains(center) }) ?? content.displays.first else {
                return nil
            }

            let tilde = content.applications.filter { $0.processID == ProcessInfo.processInfo.processIdentifier }
            let kept = content.windows.filter { ownWindowIDs.contains($0.windowID) }
            let filter = SCContentFilter(display: display, excludingApplications: tilde, exceptingWindows: kept)

            let area = rect.intersection(display.frame)
            guard !area.isNull, area.width >= 1, area.height >= 1 else {
                return nil
            }

            let nativeScale = scaleOverride ?? CGFloat(filter.pointPixelScale)
            let factor = maxSide.map { min(1, $0 / Double(max(area.width * nativeScale, area.height * nativeScale))) } ?? 1
            let effectiveScale = nativeScale * CGFloat(factor)
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = area.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
            configuration.width = max(1, Int((area.width * effectiveScale).rounded()))
            configuration.height = max(1, Int((area.height * effectiveScale).rounded()))
            configuration.showsCursor = false
            configuration.captureResolution = effectiveScale <= 1 ? .nominal : .best

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return (image, area, effectiveScale)
        } catch {
            Logger(subsystem: "dev.tilde.app", category: "capture").error("screen capture failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Captures `area` of one window without other apps' windows in front of it. Returns the
    /// captured CGImage, its clamped Quartz area, and pixels per point.
    static func windowImage(
        of windowID: CGWindowID, area: CGRect, maxSide: Double? = nil
    ) async -> (image: CGImage, area: CGRect, scale: CGFloat)? {
        guard isAllowed else {
            return nil
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }),
                  let (filter, display) = filter(showingAppOf: window, at: window.frame, content: content)
            else {
                return nil
            }
            let clamped = area.intersection(window.frame).intersection(display)
            guard !clamped.isNull, clamped.width >= 1, clamped.height >= 1 else {
                return nil
            }
            let nativeScale = CGFloat(filter.pointPixelScale)
            let factor = maxSide.map { min(1, $0 / Double(max(clamped.width * nativeScale, clamped.height * nativeScale))) } ?? 1
            let effectiveScale = nativeScale * CGFloat(factor)
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = clamped.offsetBy(dx: -display.minX, dy: -display.minY)
            configuration.width = max(1, Int((clamped.width * effectiveScale).rounded()))
            configuration.height = max(1, Int((clamped.height * effectiveScale).rounded()))
            configuration.showsCursor = false
            configuration.captureResolution = effectiveScale <= 1 ? .nominal : .best

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            return (image, clamped, effectiveScale)
        } catch {
            Logger(subsystem: "dev.tilde.app", category: "capture").error("window capture failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Captures `area` of one window without other apps' windows in front of it, with a blue outline
    /// around `outline`. Both rects are Quartz coordinates. The long side is at most `maxSide`
    /// pixels.
    static func png(ofWindow windowID: CGWindowID, area: CGRect, outline: CGRect, maxSide: Double) async -> Data? {
        guard isAllowed else {
            return nil
        }

        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let window = content.windows.first(where: { $0.windowID == windowID }) else {
                return nil
            }

            guard let (filter, display) = filter(showingAppOf: window, at: window.frame, content: content) else {
                return nil
            }
            let area = area.intersection(window.frame).intersection(display)
            guard !area.isNull, area.width >= 1, area.height >= 1 else {
                return nil
            }

            let nativeScale = CGFloat(filter.pointPixelScale)
            let factor = min(1, maxSide / Double(max(area.width * nativeScale, area.height * nativeScale)))
            let effectiveScale = nativeScale * CGFloat(factor)
            let configuration = SCStreamConfiguration()
            configuration.sourceRect = area.offsetBy(dx: -display.minX, dy: -display.minY)
            configuration.width = max(1, Int((area.width * effectiveScale).rounded()))
            configuration.height = max(1, Int((area.height * effectiveScale).rounded()))
            configuration.showsCursor = false
            configuration.captureResolution = effectiveScale <= 1 ? .nominal : .best

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
            let box = outline.offsetBy(dx: -area.minX, dy: -area.minY)
            return png(from: image, outline: box, scale: effectiveScale, maxSide: maxSide)
        } catch {
            Logger(subsystem: "dev.tilde.app", category: "capture").error("window capture failed: \(error.localizedDescription, privacy: .public)")
            return nil
        }
    }

    /// Draws the optional outline (rect in points, relative to the image), limits the long
    /// side to `maxSide` px and encodes PNG. `scale` is image pixels per point.
    static func png(from image: CGImage, outline: CGRect?, scale: CGFloat, maxSide: Double) -> Data? {
        let factor = min(1, maxSide / Double(max(image.width, image.height)))
        if outline == nil, factor == 1 {
            return encodePNG(image)
        }
        let width = max(1, Int(Double(image.width) * factor))
        let height = max(1, Int(Double(image.height) * factor))

        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            return nil
        }

        let canvas = CGRect(x: 0, y: 0, width: width, height: height)
        context.interpolationQuality = .high
        context.draw(image, in: canvas)

        if let outline {
            let pixels = scale * factor
            // CGContext has a bottom-left origin; the outline rect is top-left based.
            let box = CGRect(
                x: outline.minX * pixels,
                y: CGFloat(height) - outline.maxY * pixels,
                width: outline.width * pixels,
                height: outline.height * pixels
            ).insetBy(dx: -2 * pixels, dy: -2 * pixels)
            context.setStrokeColor(NSColor.tildeBlue.cgColor)
            context.setLineWidth(2 * pixels)
            context.addPath(CGPath(roundedRect: box, cornerWidth: 4 * pixels, cornerHeight: 4 * pixels, transform: nil))
            context.strokePath()
        }

        guard let result = context.makeImage() else {
            return nil
        }
        return encodePNG(result)
    }

    static func encodePNG(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? (data as Data) : nil
    }
}
