import Accelerate
import AppKit
import ScreenCaptureKit

/// A tiny greyscale picture of what a note is on, to tell whether that content is still on
/// screen in apps that do not describe their contents, such as the iOS Simulator.
struct NoteFingerprint: Equatable, Sendable {
    /// The longer side of the picture, in pixels. Sharp enough to read: small text on rows of
    /// the same layout must look different.
    static let longestSide: CGFloat = 400
    /// Points of surroundings around the note's area: a small piece of text alone looks like
    /// any other, while its surroundings tell pages apart.
    static let context: CGFloat = 40
    /// Grey levels, row by row.
    let levels: [UInt8]
    private let mean: Double
    private let sumSqCentered: Double
    /// A plain area looks the same on any page, so it confirms nothing about an element.
    let isPlain: Bool

    static func == (lhs: NoteFingerprint, rhs: NoteFingerprint) -> Bool {
        lhs.levels == rhs.levels
    }

    private static func stats(of levels: [UInt8]) -> (mean: Double, sumSqCentered: Double, isPlain: Bool) {
        guard !levels.isEmpty else {
            return (0, 0, true)
        }
        let count = levels.count
        let n = vDSP_Length(count)
        var floats = [Float](repeating: 0, count: count)
        vDSP_vfltu8(levels, 1, &floats, 1, n)
        var meanF: Float = 0
        var sumSqF: Float = 0
        vDSP_meanv(floats, 1, &meanF, n)
        vDSP_svesq(floats, 1, &sumSqF, n)
        let denom = Double(count)
        let mean = Double(meanF)
        let sumSqCentered = max(0, Double(sumSqF) - denom * mean * mean)
        let isPlain = (sumSqCentered / denom).squareRoot() < 3
        return (mean, sumSqCentered, isPlain)
    }

    /// How alike two pictures are in structure, from 0 to 1. It compares the pattern of light
    /// and dark, not overall brightness: different text on the same background has about the
    /// same brightness but another pattern. Plain areas have no pattern, so they compare by
    /// brightness.
    func similarity(to other: NoteFingerprint) -> Double {
        guard levels.count == other.levels.count, !levels.isEmpty else {
            return 0
        }
        if isPlain && other.isPlain {
            return max(0, 1 - abs(mean - other.mean) / 255 * 8)
        }
        if isPlain || other.isPlain {
            return 0
        }
        let count = levels.count
        let n = vDSP_Length(count)
        var a = [Float](repeating: 0, count: count)
        var b = [Float](repeating: 0, count: count)
        vDSP_vfltu8(levels, 1, &a, 1, n)
        vDSP_vfltu8(other.levels, 1, &b, 1, n)
        var dot: Float = 0
        vDSP_dotpr(a, 1, b, 1, &dot, n)
        let cov = Double(dot) - Double(count) * mean * other.mean
        return max(0, cov / (sumSqCentered * other.sumSqCentered).squareRoot())
    }

    /// Scales any image down to a fingerprint, at its own size or at `size`.
    init?(image: CGImage, size: (width: Int, height: Int)? = nil) {
        let (width, height) = size ?? (image.width, image.height)
        guard width > 0, height > 0 else {
            return nil
        }
        if let fast = Self.fastGrayLevels(of: image, width: width, height: height) {
            self.init(levels: fast)
            return
        }
        var levels = [UInt8](repeating: 0, count: width * height)
        let drawn: Bool = levels.withUnsafeMutableBytes { bytes in
            guard let context = CGContext(
                data: bytes.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else {
                return false
            }
            context.interpolationQuality = (image.width == width && image.height == height) ? .none : .medium
            context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        guard drawn else {
            return nil
        }
        self.init(levels: levels)
    }

    /// SIMD RGBA/BGRA-to-luma conversion (with optional vImage downscale),
    /// avoiding CoreGraphics ColorSync overhead on ScreenCaptureKit frames.
    private static func fastGrayLevels(of image: CGImage, width: Int, height: Int) -> [UInt8]? {
        let srcW = image.width
        let srcH = image.height
        guard image.bitsPerComponent == 8, image.bitsPerPixel == 32,
              let cfData = image.dataProvider?.data,
              let srcPtr = CFDataGetBytePtr(cfData)
        else {
            return nil
        }
        let srcRowBytes = image.bytesPerRow
        guard CFDataGetLength(cfData) >= srcRowBytes * srcH else {
            return nil
        }
        let info = image.bitmapInfo
        let alpha = image.alphaInfo
        let isLittle = info.contains(.byteOrder32Little)
        let isBig = info.contains(.byteOrder32Big) || !isLittle
        let matrix: [Int16]
        if isLittle, alpha == .premultipliedFirst || alpha == .noneSkipFirst || alpha == .first {
            // Memory layout: B, G, R, A
            matrix = [29, 150, 77, 0]
        } else if isBig, alpha == .premultipliedLast || alpha == .noneSkipLast || alpha == .last {
            // Memory layout: R, G, B, A
            matrix = [77, 150, 29, 0]
        } else {
            return nil
        }
        var gray = [UInt8](repeating: 0, count: srcW * srcH)
        let lumaErr: vImage_Error = gray.withUnsafeMutableBufferPointer { dstBuf in
            var src = vImage_Buffer(data: UnsafeMutableRawPointer(mutating: srcPtr), height: vImagePixelCount(srcH), width: vImagePixelCount(srcW), rowBytes: srcRowBytes)
            var dst = vImage_Buffer(data: dstBuf.baseAddress, height: vImagePixelCount(srcH), width: vImagePixelCount(srcW), rowBytes: srcW)
            return vImageMatrixMultiply_ARGB8888ToPlanar8(&src, &dst, matrix, 256, nil, 0, vImage_Flags(kvImageNoFlags))
        }
        guard lumaErr == kvImageNoError else {
            return nil
        }
        if srcW == width && srcH == height {
            return gray
        }
        var scaled = [UInt8](repeating: 0, count: width * height)
        let scaleErr: vImage_Error = gray.withUnsafeMutableBufferPointer { srcBuf in
            scaled.withUnsafeMutableBufferPointer { dstBuf in
                var src = vImage_Buffer(data: srcBuf.baseAddress, height: vImagePixelCount(srcH), width: vImagePixelCount(srcW), rowBytes: srcW)
                var dst = vImage_Buffer(data: dstBuf.baseAddress, height: vImagePixelCount(height), width: vImagePixelCount(width), rowBytes: width)
                return vImageScale_Planar8(&src, &dst, nil, vImage_Flags(kvImageNoFlags))
            }
        }
        return scaleErr == kvImageNoError ? scaled : nil
    }

    init(levels: [UInt8]) {
        self.levels = levels
        let s = Self.stats(of: levels)
        self.mean = s.mean
        self.sumSqCentered = s.sumSqCentered
        self.isPlain = s.isPlain
    }

    /// What the picture check looks at for a note at a point of a window that shows no elements.
    static func area(around point: CGPoint) -> CGRect {
        CGRect(x: point.x - 80, y: point.y - 50, width: 160, height: 100)
    }

    /// The area of a window, without other apps' windows in front of it. Nil without Screen
    /// Recording or when the window is gone.
    /// `windowFrame`: where the window is now, if known; its description can be from earlier.
    static func capture(window windowID: CGWindowID, area: CGRect, windowFrame: CGRect? = nil) async -> NoteFingerprint? {
        await capture(window: windowID, areas: [area], windowFrame: windowFrame)[0]
    }

    /// The same for several areas of one window, from one screenshot of the part of the window
    /// that holds them all. A fingerprint is the same whether its area was taken alone or with
    /// others: each is cut from a screenshot at 2 pixels a point, then scaled down.
    static func capture(window windowID: CGWindowID, areas: [CGRect], windowFrame: CGRect? = nil) async -> [NoteFingerprint?] {
        let none = [NoteFingerprint?](repeating: nil, count: areas.count)
        guard let (window, content) = await CapturableWindows.shared.window(windowID) else {
            return none
        }
        let frame = windowFrame ?? window.frame
        let rects = areas.map { area -> CGRect? in
            let rect = area.insetBy(dx: -context, dy: -context).intersection(frame)
            return !rect.isNull && rect.width >= 1 && rect.height >= 1 ? rect : nil
        }
        guard let union = rects.compactMap({ $0 }).reduce(nil, { (union: CGRect?, rect) in union?.union(rect) ?? rect }) else {
            return none
        }

        // The capture is of the screen, so it takes the areas where the window is at this
        // moment: `frame` and the areas can be from before a move, together.
        let now = currentFrame(of: windowID) ?? frame
        let placed = union.offsetBy(dx: now.minX - frame.minX, dy: now.minY - frame.minY)
        guard let (filter, display) = ScreenCapture.filter(showingAppOf: window, at: now, content: content) else {
            return none
        }

        // Only capture at 2x when at least one note area needs >1x detail for longestSide.
        let neededScale = rects.compactMap { $0 }.map { longestSide / max($0.width, $0.height) }.max() ?? 2
        let scale: CGFloat = min(2, max(1, neededScale))
        let configuration = SCStreamConfiguration()
        configuration.sourceRect = placed.offsetBy(dx: -display.minX, dy: -display.minY)
        configuration.width = max(1, Int((union.width * scale).rounded()))
        configuration.height = max(1, Int((union.height * scale).rounded()))
        configuration.showsCursor = false
        configuration.captureResolution = scale <= 1 ? .nominal : .best
        guard let image = try? await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration) else {
            await CapturableWindows.shared.forget(windowID)
            return none
        }
        return rects.map { rect in
            rect.flatMap { cut(rect: $0, from: image, of: union, scale: scale) }
        }
    }

    /// The window's frame in Quartz coordinates now, from the window server.
    private static func currentFrame(of windowID: CGWindowID) -> CGRect? {
        let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], windowID) as? [[String: Any]] ?? []
        guard let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary else {
            return nil
        }
        return CGRect(dictionaryRepresentation: bounds)
    }

    /// The fingerprint of `rect` in a screenshot of `union` taken at `scale` pixels a point.
    static func cut(rect: CGRect, from image: CGImage, of union: CGRect, scale: CGFloat) -> NoteFingerprint? {
        let pixels = CGRect(x: (rect.minX - union.minX) * scale, y: (rect.minY - union.minY) * scale, width: rect.width * scale, height: rect.height * scale).integral
        guard let part = image.cropping(to: pixels) else {
            return nil
        }
        let size = min(scale, longestSide / max(rect.width, rect.height))
        return NoteFingerprint(image: part, size: (Int(rect.width * size), Int(rect.height * size)))
    }
}

/// Whether a note's content is on screen, from how alike its area is to its fingerprint over
/// time. Two thresholds and two readings in a row keep it from flickering.
struct NoteVisibility: Equatable, Codable {
    static let hideBelow = 0.97
    static let showAbove = 0.985
    static let readingsToChange = 2

    private(set) var isVisible = true
    private var readings = 0

    /// No change is under way: the last reading agreed with what shows.
    var isSettled: Bool {
        readings == 0
    }

    /// What a page identity says about a note's content; nil when the picture decides. Only an
    /// element that the app still reports is confirmed by its page: a page can change what it
    /// shows on the same address.
    static func similarity(isSamePage: Bool, isElementConfirmed: Bool) -> Double? {
        if !isSamePage {
            return 0
        }
        return isElementConfirmed ? 1 : nil
    }

    /// Takes a new similarity and returns whether the note shows. Nothing alike at all hides it
    /// at once: that is another page, not a small change.
    mutating func update(similarity: Double) -> Bool {
        if similarity == 0 {
            isVisible = false
            readings = 0
            return false
        }
        let wantsChange = isVisible ? similarity < Self.hideBelow : similarity > Self.showAbove
        readings = wantsChange ? readings + 1 : 0
        if readings >= Self.readingsToChange {
            isVisible.toggle()
            readings = 0
        }
        return isVisible
    }
}

/// Remembers window descriptions: asking for all of them on every check is heavy for the system.
private actor CapturableWindows {
    static let shared = CapturableWindows()
    private var content: SCShareableContent?

    /// The window, with the apps and displays on screen when it was listed.
    func window(_ id: CGWindowID) async -> (window: SCWindow, content: SCShareableContent)? {
        if let content, let window = content.windows.first(where: { $0.windowID == id }) {
            return (window, content)
        }
        // All apps with windows, not only those on screen now: a capture leaves out the apps of
        // this list, and an app with no window on screen yet, such as Tilde before its first
        // label, would show in later captures.
        guard let fresh = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false) else {
            return nil
        }
        content = fresh
        return fresh.windows.first { $0.windowID == id }.map { ($0, fresh) }
    }

    /// The window could not be captured: the next capture lists the windows again.
    func forget(_ id: CGWindowID) {
        content = nil
    }
}
