import AppKit
import Combine
import Foundation
import Testing
import TildeCore
@testable import TildeUI

/// Regression tests guarding the core lightweight performance invariants:
/// lazy WebKit startup, slim drawing bundle, vectorized fingerprinting,
/// scroll-isolated browser overlay state, and reused comment panel hosting.
@MainActor
struct PerformanceTests {
    /// Starting an annotation session without entering Draw or Tilde Browser must not
    /// create any drawing canvas or browser window (keeps idle session memory ~20 MB instead of ~380 MB).
    @Test func nonDrawingSessionCreatesNoWebContent() {
        let store = SessionStore()
        let controller = AnnotationController(
            store: store,
            browser: BrowserController(),
            archive: Fixtures.archive(),
            defaults: MemoryDefaults()
        )
        let session = store.start(client: "You", url: nil, isLocal: true)
        controller.setStateForTesting(session: session, drafts: [], mode: .open(SessionFlow.Open()))

        #expect(controller.drawing.panel.windowNumbers.isEmpty)
        #expect(controller.drawing.panel.activeScreenFrame == nil)
        #expect(controller.browser.window == nil)
    }

    /// The Excalidraw bundle loaded by Draw/Wireframe must stay slim (baseline was 8.5 MB).
    @Test func drawBundleStaysSlim() throws {
        let bundle = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .appendingPathComponent("../../Sources/TildeUI/DrawingWeb/draw.js")
        let attributes = try FileManager.default.attributesOfItem(atPath: bundle.path)
        let bytes = try #require(attributes[.size] as? NSNumber).intValue
        #expect(bytes > 0)
        #expect(bytes <= 2_200_000, "draw.js grew to \(bytes) bytes (budget: 2.2 MB)")
    }

    /// NoteFingerprint creation and similarity use Accelerate/vImage and must stay fast on 256×256 frames.
    @Test func fingerprintCaptureAndComparisonStayVectorized() throws {
        func makeImage(phase: Int) throws -> CGImage {
            let width = 256
            let height = 256
            var pixels = [UInt8](repeating: 255, count: width * height * 4)
            for y in 0..<height {
                for x in 0..<width {
                    let stripe = ((x + y * 3 + phase * 37) / 16) % 2 == 0 ? UInt8(30) : UInt8(230)
                    let idx = (y * width + x) * 4
                    pixels[idx] = stripe
                    pixels[idx + 1] = stripe
                    pixels[idx + 2] = stripe
                    pixels[idx + 3] = 255
                }
            }
            let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
            return try #require(CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
            ))
        }

        let imageA = try makeImage(phase: 0)
        let imageB = try makeImage(phase: 1)

        let started = ContinuousClock.now
        var fpA: NoteFingerprint?
        var fpB: NoteFingerprint?
        for _ in 0..<50 {
            fpA = NoteFingerprint(image: imageA)
            fpB = NoteFingerprint(image: imageB)
        }
        let a = try #require(fpA)
        let b = try #require(fpB)
        var same = 0.0
        var diff = 0.0
        for _ in 0..<100 {
            same = a.similarity(to: a)
            diff = a.similarity(to: b)
        }
        let elapsed = started.duration(to: .now)

        #expect(same > 0.99)
        #expect(diff < 0.5)
        #expect(elapsed < .milliseconds(500), "100 fingerprints + 200 comparisons took \(elapsed)")
    }

    /// Scroll-rate coordinate updates to browser anchor rects must not trigger BrowserController
    /// or BrowserNoteMeta objectWillChange invalidations.
    @Test func scrollingBrowserAnchorsDoesNotInvalidateBrowserController() {
        let browser = BrowserController()
        let noteID = UUID()
        browser.setStateForTesting(pageURL: "https://example.test/page", anchorRects: [noteID: CGRect(x: 10, y: 100, width: 80, height: 24)])

        var controllerChanges = 0
        var metaChanges = 0
        let c1 = browser.objectWillChange.sink { controllerChanges += 1 }
        let c2 = browser.noteMeta.objectWillChange.sink { metaChanges += 1 }
        defer {
            c1.cancel()
            c2.cancel()
        }

        for step in 1...200 {
            browser.overlay.anchorRects = [noteID: CGRect(x: 10, y: 100 + CGFloat(step), width: 80, height: 24)]
        }

        #expect(controllerChanges == 0)
        #expect(metaChanges == 0)
        #expect(browser.overlay.anchorRects[noteID]?.origin.y == 300)
    }

    /// Re-opening CommentPanel reuses its NSHostingView instead of rebuilding the SwiftUI tree on each click.
    @Test func reusedCommentPanelKeepsSingleHostingViewAndStaysFast() throws {
        let controller = AnnotationController(
            store: SessionStore(),
            browser: BrowserController(),
            archive: Fixtures.archive(),
            defaults: MemoryDefaults()
        )
        let panel = CommentPanel(controller: controller)
        let marker = CGPoint(x: 300, y: 300)
        let target = CGRect(x: 200, y: 260, width: 100, height: 40)

        panel.show(chip: "button", near: marker, below: target)
        let firstHosting = try #require(panel.window.contentView)
        panel.close()

        let started = ContinuousClock.now
        for i in 0..<20 {
            panel.show(chip: "item \(i)", near: marker, below: target)
            #expect(panel.window.contentView === firstHosting)
            panel.close()
        }
        let elapsed = started.duration(to: .now)
        #expect(elapsed < .seconds(2), "20 CommentPanel open/close cycles took \(elapsed)")
    }

    // MARK: - Multi-dimension performance benchmarks

    private static func makeTestCGImage(width: Int, height: Int, phase: Int = 0) throws -> CGImage {
        var pixels = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            let row = y * width * 4
            for x in 0..<width {
                let stripe = ((x + y * 3 + phase * 37) / 16) % 2 == 0 ? UInt8(40) : UInt8(220)
                let idx = row + x * 4
                pixels[idx] = stripe
                pixels[idx + 1] = UInt8((Int(stripe) + x) & 0xFF)
                pixels[idx + 2] = UInt8((Int(stripe) + y) & 0xFF)
                pixels[idx + 3] = 255
            }
        }
        let provider = try #require(CGDataProvider(data: Data(pixels) as CFData))
        return try #require(CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        ))
    }

    private static func ms(_ duration: Duration) -> Double {
        let c = duration.components
        return Double(c.seconds) * 1000.0 + Double(c.attoseconds) / 1e15
    }

    @Test func benchmarkAllDimensions() throws {
        // 1a. Hover & Picking: OverlayView.draw(_:) during highlight glide animation
        do {
            let store = SessionStore()
            let controller = AnnotationController(
                store: store,
                browser: BrowserController(),
                archive: Fixtures.archive(),
                defaults: MemoryDefaults()
            )
            let session = store.start(client: "You", url: nil, isLocal: true)
            let drafts = Fixtures.drafts(15, withImages: false)
            controller.setStateForTesting(session: session, drafts: drafts, mode: .open(SessionFlow.Open()))
            FloatingPanel.isSessionActive = true
            let overlay = OverlayView(controller: controller)
            overlay.frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
            let rep = try #require(overlay.bitmapImageRepForCachingDisplay(in: overlay.bounds))
            let ctx = try #require(NSGraphicsContext(bitmapImageRep: rep))

            let lines = ["Button  120×36", "\"Submit Changes\"", "Safari"]
            let started = ContinuousClock.now
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = ctx
            for step in 0..<250 {
                let rect = CGRect(x: 100 + CGFloat(step) * 2, y: 120 + CGFloat(step % 40), width: 120, height: 36)
                controller.hover = Picked(
                    frame: rect,
                    element: .native(NativeElement(app: "Safari", bundleID: nil, window: nil, role: "AXButton", title: "Submit", value: nil, label: nil, identifier: nil, url: nil, path: [])),
                    chip: "Button",
                    details: lines
                )
                let dirty = overlay.highlightRegion ?? CGRect(x: 0, y: 0, width: 260, height: 100)
                overlay.draw(dirty)
            }
            NSGraphicsContext.restoreGraphicsState()
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim1_overlay_draw_250=%.2f ms", elapsed))
            #expect(elapsed < 10_000)
        }

        // 1b. Hover & Picking: NoteTracker.label(at:) at pointer rate
        do {
            let windows = WindowStack { nil }
            let browser = BrowserController()
            let tracker = NoteTracker(windows: windows, browser: browser)
            tracker.notes = Fixtures.drafts(20, withImages: false)
            var hits = 0
            let started = ContinuousClock.now
            for i in 0..<10_000 {
                let pt = CGPoint(x: CGFloat((i * 17) % 1200), y: CGFloat((i * 31) % 800))
                if tracker.label(at: pt) != nil {
                    hits += 1
                }
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim1_label_hittest_10k=%.2f ms (hits=%d)", elapsed, hits))
            #expect(elapsed < 5_000)
        }

        // 1c. Hover & Picking: WindowStack.read
        do {
            let screenFrames = NSScreen.screens.map(\.frame.flipped)
            let started = ContinuousClock.now
            var count = 0
            for _ in 0..<40 {
                count += WindowStack.read(browserWindow: nil, tildeWindows: [], screenFrames: screenFrames, overlayLevel: OverlayWindow.overlayLevel.rawValue).count
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim1_windowstack_read_40=%.2f ms (count=%d)", elapsed, count))
            #expect(elapsed < 5_000)
        }

        // 2a. Drawing & Wireframe: shape JSON decode + encode + bounds + count
        do {
            var shapes: [JSONObject] = []
            for i in 0..<20 {
                let rectVals: [JSONValue] = [.double(Double(i * 40)), .double(Double(i * 25)), .double(180), .double(120)]
                let borders: [JSONValue] = [.string("top"), .string("bottom"), .string("left"), .string("right")]
                let card: JSONObject = [
                    "id": .string("wf-\(i)"),
                    "type": .string("card"),
                    "rect": .array(rectVals),
                    "text": .string("Card \(i)"),
                    "borders": .array(borders),
                ]
                shapes.append(card)
            }
            for i in 0..<10 {
                var pts: [JSONValue] = []
                pts.reserveCapacity(80)
                for p in 0..<80 {
                    pts.append(.array([.double(Double(i * 30 + p * 2)), .double(Double(100 + (p % 15) * 3))]))
                }
                let stroke: JSONObject = [
                    "id": .string("free-\(i)"),
                    "type": .string("freehand"),
                    "color": .string("#2F76FF"),
                    "points": .array(pts),
                ]
                shapes.append(stroke)
            }
            let encoded = DrawingPanel.json(shapes)
            let encodedData = Data(encoded.utf8)

            let started = ContinuousClock.now
            var totalBounds: CGFloat = 0
            var totalCount = 0
            for _ in 0..<100 {
                let decoded = try JSONDecoder().decode([JSONObject].self, from: encodedData)
                let moved = decoded.map { DrawingShapes.moved($0, by: CGVector(dx: 10, dy: 20)) }
                totalBounds += DrawingShapes.bounds(of: moved).width
                totalCount += DrawingShapes.count(of: moved)
                _ = DrawingShapes.encode(moved, origin: CGPoint(x: 10, y: 20), element: nil)
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim2_drawing_shapes_100=%.2f ms (bounds=%.0f count=%d)", elapsed, totalBounds, totalCount))
            #expect(totalCount > 0)
        }

        // 2b. Drawing & Wireframe: UnderBlur picture + blur
        do {
            let screen = try Self.makeTestCGImage(width: 1920, height: 1080)
            let size = CGSize(width: 960, height: 540)
            let started = ContinuousClock.now
            var blurredCount = 0
            for _ in 0..<10 {
                if let pic = UnderBlurView.picture(of: screen, size: size),
                   UnderBlurView.blurred(pic, radius: WireframeLook.blur) != nil
                {
                    blurredCount += 1
                }
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim2_underblur_10=%.2f ms (ok=%d)", elapsed, blurredCount))
            #expect(blurredCount == 10)
        }

        // 3a. Capture & Fingerprinting: downscale fingerprint + similarity + isPlain
        do {
            let imgA = try Self.makeTestCGImage(width: 640, height: 400, phase: 0)
            let imgB = try Self.makeTestCGImage(width: 640, height: 400, phase: 1)
            let started = ContinuousClock.now
            var fpA: NoteFingerprint?
            var fpB: NoteFingerprint?
            for _ in 0..<60 {
                fpA = NoteFingerprint(image: imgA, size: (400, 250))
                fpB = NoteFingerprint(image: imgB, size: (400, 250))
            }
            let a = try #require(fpA)
            let b = try #require(fpB)
            var simSum = 0.0
            var plainCount = 0
            for _ in 0..<400 {
                simSum += a.similarity(to: a)
                simSum += a.similarity(to: b)
                if a.isPlain { plainCount += 1 }
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim3_fingerprint_120_sim_800=%.2f ms (sim=%.2f plain=%d)", elapsed, simSum, plainCount))
            #expect(plainCount == 0)
        }

        // 3b. Capture & Fingerprinting: NoteCaptures.cropAndEncode
        do {
            let full = try Self.makeTestCGImage(width: 1920, height: 1080)
            let capturedArea = CGRect(x: 0, y: 0, width: 960, height: 540)
            let frame = CGRect(x: 200, y: 150, width: 220, height: 80)
            let closeUp = NoteCaptures.closeUpRect(frame: frame, outline: frame)
            let started = ContinuousClock.now
            var bytes = 0
            for _ in 0..<8 {
                let cap = NoteCaptures.cropAndEncode(
                    from: full, capturedArea: capturedArea, scale: 2,
                    closeUpRect: closeUp, frame: frame, outline: frame,
                    closeUpMaxSide: 1200, contextMaxSide: 1024
                )
                bytes += (cap.image?.count ?? 0) + (cap.contextImage?.count ?? 0)
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim3_crop_and_encode_8=%.2f ms (bytes=%d)", elapsed, bytes))
            #expect(bytes > 0)
        }

        // 3c. Capture & Thumbnails: DecodedImage thumbnail decode + pixel footprint
        do {
            let full = try Self.makeTestCGImage(width: 1200, height: 900)
            let png = try #require(ScreenCapture.encodePNG(full))
            let started = ContinuousClock.now
            var totalPixels = 0
            for _ in 0..<20 {
                let dec = DecodedImage()
                if let img = dec.image(of: png) {
                    totalPixels += Int(img.size.width * img.size.height)
                }
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim3_thumbnail_decode_20=%.2f ms (pixels=%d)", elapsed, totalPixels))
            #expect(totalPixels > 0)
        }

        // 4. Session lifecycle & panels: HUDPanel init + OverlayView invalidations on HUD toggles
        do {
            let store = SessionStore()
            let controller = AnnotationController(
                store: store,
                browser: BrowserController(),
                archive: Fixtures.archive(),
                defaults: MemoryDefaults()
            )
            let panelStart = ContinuousClock.now
            let hudPanel = HUDPanel(controller: controller)
            let panelMs = Self.ms(panelStart.duration(to: .now))
            _ = hudPanel
            let overlay = OverlayView(controller: controller)
            overlay.frame = CGRect(x: 0, y: 0, width: 1440, height: 900)
            var invalidations = 0
            for _ in 0..<50 {
                overlay.needsDisplay = false
                controller.hud.showsList.toggle()
                RunLoop.main.run(until: Date().addingTimeInterval(0.001))
                if overlay.needsDisplay {
                    invalidations += 1
                }
            }
            print(String(format: "BENCH dim4_hud_panel_init=%.2f ms", panelMs))
            print(String(format: "BENCH dim4_hud_overlay_invalidations=%d/50", invalidations))
        }

        // 6. Idle CPU: NoteTracker.refreshCovers() with unchanged window stack
        do {
            let windows = WindowStack { nil }
            let browser = BrowserController()
            let tracker = NoteTracker(windows: windows, browser: browser)
            tracker.notes = Fixtures.drafts(15, withImages: false).map { d in
                var copy = d
                copy.sourceWindow = 101
                return copy
            }
            let started = ContinuousClock.now
            for _ in 0..<2000 {
                tracker.refreshCovers()
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim6_idle_covers_2000=%.2f ms", elapsed))
            #expect(elapsed < 5_000)
        }

        // 5. Persistence: SessionArchive save + flush + readAll
        do {
            let archive = Fixtures.archive()
            let notes: [SessionRecord.Note] = (0..<20).map { i in
                SessionRecord.Note(
                    id: UUID(), comment: "Comment \(i) with details",
                    target: .region, frame: CGRect(x: CGFloat(i * 10), y: 20, width: 100, height: 40),
                    marker: CGPoint(x: CGFloat(i * 10 + 100), y: 20), chip: "Region", anchor: nil, isUnfinished: nil
                )
            }
            let base = SessionRecord(
                id: "bench123", created: Date(), updated: Date(), client: "You", node: nil,
                isLocal: true, state: .active, pageURL: nil, scopeApp: "Safari", notes: notes, reportFolder: nil
            )
            let started = ContinuousClock.now
            for i in 0..<40 {
                var rec = base
                rec.updated = Date().addingTimeInterval(Double(i))
                archive.save(rec)
                archive.flush()
                _ = archive.all()
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim5_archive_save_read_40=%.2f ms", elapsed))
            #expect(elapsed < 10_000)
        }
    }
}
