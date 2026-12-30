import AppKit

/// The screenshots of a note: the close-up of its target, and the context around it.
enum NoteCaptures {
    /// Starts the screenshots of a new target. `window` is the window the target belongs to.
    /// For an element (`outline` set), both screenshots come from that window alone, so no
    /// other window, Tilde's included, can cover them. `withContext`: the session wants the
    /// context image too.
    @MainActor
    static func start(
        of frame: CGRect, outline: CGRect?, window: ElementPicker.WindowInfo?, browser: BrowserController, withContext: Bool
    ) -> Task<Captures, Never> {
        let closeUpRect = closeUpRect(frame: frame, outline: outline)
        let keeping = Set(browser.windowNumber.map { [CGWindowID($0)] } ?? [])
        let isInBrowserPage = window != nil && window?.number == browser.windowNumber
        let pageFrame = browser.pageFrame?.flipped
        return Task {
            // Tilde's browser draws its page itself, with no Screen Recording; the visible part
            // of the page is the context, like a whole window elsewhere.
            if isInBrowserPage || !ScreenCapture.isAllowed {
                if isInBrowserPage, withContext, let pageFrame, let snap = await browser.snapshotImage(of: pageFrame) {
                    return await Task.detached(priority: .userInitiated) {
                        Self.cropAndEncode(from: snap.image, capturedArea: snap.area, scale: snap.scale, closeUpRect: closeUpRect, frame: frame, outline: outline, closeUpMaxSide: 1600, contextMaxSide: 1024)
                    }.value
                }
                let image = await browser.snapshot(of: closeUpRect, outline: outline)
                return Captures(image: image, contextImage: nil)
            }

            // Single window capture when both close-up and context come from the same window.
            if let outline, let window, withContext,
               let shot = await ScreenCapture.windowImage(of: CGWindowID(window.number), area: window.frame)
            {
                return await Task.detached(priority: .userInitiated) {
                    Self.cropAndEncode(from: shot.image, capturedArea: shot.area, scale: shot.scale, closeUpRect: closeUpRect, frame: frame, outline: outline, closeUpMaxSide: 1200, contextMaxSide: 1024)
                }.value
            }

            async let image = closeUpImage(of: closeUpRect, outline: outline, window: window, keeping: keeping)
            async let contextImage = contextImage(of: frame, isRegion: outline == nil, window: window, keeping: keeping, enabled: withContext)
            return await Captures(image: image, contextImage: contextImage)
        }
    }

    /// A drawing in its window (or else on its screen) and the whole screen, with the drawings
    /// on them: `keeping` has the canvases' windows.
    @MainActor
    static func ofDrawing(bounds: CGRect, in windowFrame: CGRect?, keeping: Set<CGWindowID>) async -> Captures {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let screen = NSScreen.screens.first { $0.frame.flipped.contains(center) }?.frame.flipped ?? bounds
        async let image = ScreenCapture.png(of: windowFrame ?? screen, outline: nil, keeping: keeping, maxSide: 1600)
        async let wholeScreen = ScreenCapture.png(of: screen, outline: nil, keeping: keeping, maxSide: 2048)
        return await Captures(image: image, contextImage: wholeScreen)
    }

    /// A wireframe's area of the screen as it is with the wireframe on it, and as it is under
    /// it. `canvas` has the canvases' windows; `page` has the window of Tilde's browser, which
    /// both pictures keep.
    @MainActor
    static func ofWireframe(area: CGRect, canvas: Set<CGWindowID>, page: Set<CGWindowID>) async -> Captures {
        async let over = ScreenCapture.png(of: area, outline: nil, keeping: canvas.union(page), maxSide: 2048)
        async let under = ScreenCapture.png(of: area, outline: nil, keeping: page, maxSide: 2048)
        return await Captures(image: over, contextImage: under)
    }

    /// Derives both close-up and context PNGs in parallel from one window/page capture off the main actor.
    nonisolated static func cropAndEncode(
        from image: CGImage, capturedArea: CGRect, scale: CGFloat,
        closeUpRect: CGRect, frame: CGRect, outline: CGRect?,
        closeUpMaxSide: Double, contextMaxSide: Double
    ) -> Captures {
        nonisolated(unsafe) var closeUp: Data?
        nonisolated(unsafe) var contextImage: Data?
        DispatchQueue.concurrentPerform(iterations: 2) { index in
            if index == 0 {
                let clampedCloseUp = closeUpRect.intersection(capturedArea)
                if !clampedCloseUp.isNull, clampedCloseUp.width >= 1, clampedCloseUp.height >= 1 {
                    let pixels = CGRect(
                        x: (clampedCloseUp.minX - capturedArea.minX) * scale,
                        y: (clampedCloseUp.minY - capturedArea.minY) * scale,
                        width: clampedCloseUp.width * scale,
                        height: clampedCloseUp.height * scale
                    ).integral
                    if let cropped = image.cropping(to: pixels) {
                        let actualScale = CGFloat(cropped.width) / clampedCloseUp.width
                        let box = outline.map { $0.offsetBy(dx: -clampedCloseUp.minX, dy: -clampedCloseUp.minY) }
                        closeUp = ScreenCapture.png(from: cropped, outline: box, scale: actualScale, maxSide: closeUpMaxSide)
                    }
                }
            } else {
                let contextBox = frame.offsetBy(dx: -capturedArea.minX, dy: -capturedArea.minY)
                contextImage = ScreenCapture.png(from: image, outline: contextBox, scale: scale, maxSide: contextMaxSide)
            }
        }
        return Captures(image: closeUp, contextImage: contextImage)
    }

    /// What the close-up shows: an element (`outline` set) with 4 pt around it so its outline
    /// fits, or a region exactly.
    static func closeUpRect(frame: CGRect, outline: CGRect?) -> CGRect {
        outline.map { $0.insetBy(dx: -4, dy: -4) } ?? frame
    }

    /// Whether at least 80% of a region lies inside a window, so the window is its context.
    static func isMostlyInside(_ region: CGRect, _ window: CGRect) -> Bool {
        let inside = window.intersection(region)
        return !inside.isNull && inside.width * inside.height >= 0.8 * region.width * region.height
    }

    /// The target alone: an element from its own window, or a region from the screen. An
    /// element whose window cannot be captured, such as one that just closed, has no picture:
    /// the screen there may show another window.
    private static func closeUpImage(
        of rect: CGRect, outline: CGRect?, window: ElementPicker.WindowInfo?, keeping: Set<CGWindowID>
    ) async -> Data? {
        if let outline, let window {
            return await ScreenCapture.png(ofWindow: CGWindowID(window.number), area: rect, outline: outline, maxSide: 1200)
        }
        return await ScreenCapture.png(of: rect, outline: outline, keeping: keeping, maxSide: 1200)
    }

    /// The whole window the target belongs to, with the target outlined. For a region: the
    /// window that holds most of it, or else its screen. Nil when `enabled` is false.
    private static func contextImage(
        of frame: CGRect, isRegion: Bool, window: ElementPicker.WindowInfo?, keeping: Set<CGWindowID>, enabled: Bool
    ) async -> Data? {
        guard enabled else {
            return nil
        }

        if let window {
            if !isRegion || isMostlyInside(frame, window.frame) {
                return await ScreenCapture.png(ofWindow: CGWindowID(window.number), area: window.frame, outline: frame, maxSide: 1024)
            }
        }

        let center = CGPoint(x: frame.midX, y: frame.midY).flipped
        let screen = NSScreen.screens.first { $0.frame.contains(center) } ?? NSScreen.screens.first
        let bounds = screen?.frame.flipped ?? frame
        return await ScreenCapture.png(of: bounds, outline: frame, keeping: keeping, maxSide: 1024)
    }
}
