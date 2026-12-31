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
        panel.window.close()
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
            #expect(elapsed < 1_500, "OverlayView.draw 250 frames took \(elapsed) ms")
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
            #expect(elapsed < 200, "NoteTracker.label 10k calls took \(elapsed) ms (pre-opt baseline: 767 ms)")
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
            #expect(elapsed < 500, "WindowStack.read 40 calls took \(elapsed) ms")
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
                let decoded = try #require(JSONValue.decodeObjects(encodedData))
                let moved = decoded.map { DrawingShapes.moved($0, by: CGVector(dx: 10, dy: 20)) }
                totalBounds += DrawingShapes.bounds(of: moved).width
                totalCount += DrawingShapes.count(of: moved)
                _ = DrawingShapes.encode(moved, origin: CGPoint(x: 10, y: 20), element: nil)
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim2_drawing_shapes_100=%.2f ms (bounds=%.0f count=%d)", elapsed, totalBounds, totalCount))
            #expect(totalCount > 0)
            #expect(elapsed < 1_000, "DrawingShapes JSON round-trip 100x took \(elapsed) ms (pre-opt baseline: 1295 ms)")
        }

        // 2b. Drawing & Wireframe: UnderBlur picture + blur
        do {
            let screen = try Self.makeTestCGImage(width: 1920, height: 1080)
            let size = CGSize(width: 960, height: 540)
            let started = ContinuousClock.now
            var blurredCount = 0
            for _ in 0..<10 {
                if UnderBlurView.scaledBlurred(of: screen, size: size, radius: WireframeLook.blur) != nil {
                    blurredCount += 1
                }
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim2_underblur_10=%.2f ms (ok=%d)", elapsed, blurredCount))
            #expect(blurredCount == 10)
            #expect(elapsed < 200, "UnderBlurView 10x took \(elapsed) ms")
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
            #expect(elapsed < 1_000, "NoteFingerprint 120 + 800 sim took \(elapsed) ms")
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
            #expect(bytes < 5_000_000, "NoteCaptures 8x PNG bytes grew to \(bytes) (pre-opt baseline: 6.78 MB)")
            #expect(elapsed < 600, "NoteCaptures.cropAndEncode 8x took \(elapsed) ms")
        }

        // 3c. Capture & Thumbnails: DecodedImage thumbnail decode + pixel footprint
        do {
            let full = try Self.makeTestCGImage(width: 1200, height: 900)
            let png = try #require(ScreenCapture.encodePNG(full))
            let started = ContinuousClock.now
            var totalPixels = 0
            for _ in 0..<20 {
                let dec = DecodedImage()
                if let img = dec.image(of: png, maxPixelSize: 120) {
                    totalPixels += Int(img.size.width * img.size.height)
                }
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH dim3_thumbnail_decode_20=%.2f ms (pixels=%d)", elapsed, totalPixels))
            #expect(totalPixels > 0)
            #expect(totalPixels <= 500_000, "Decoded thumbnail pixels grew to \(totalPixels) (pre-opt baseline: 21.6M)")
            #expect(elapsed < 100, "DecodedImage 20x thumbnail decode took \(elapsed) ms")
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
            #expect(panelMs < 400, "HUDPanel.init took \(panelMs) ms")
            #expect(invalidations == 0, "HUD list toggles invalidated OverlayView \(invalidations)/50 times")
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
            #expect(elapsed < 15, "NoteTracker.refreshCovers 2k idle ticks took \(elapsed) ms (pre-opt baseline: 23.3 ms)")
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
            #expect(elapsed < 400, "SessionArchive save/flush/read 40x took \(elapsed) ms")
        }
    }

    @Test func benchmarkInteractiveHotPaths() async throws {
        // Path 1a: Wireframe Enter -> CommentPanel open (simulated 120 ms ScreenCaptureKit capture)
        do {
            let store = SessionStore()
            let controller = AnnotationController(
                store: store,
                browser: BrowserController(),
                archive: Fixtures.archive(),
                defaults: MemoryDefaults()
            )
            let session = store.start(client: "You", url: nil, isLocal: true)
            controller.setStateForTesting(session: session, drafts: [], mode: .open(SessionFlow.Open(isDrawing: true)))
            let expectedImage = Data([0x89, 0x50, 0x4E, 0x47])
            controller.wireframe.pictures = { _ in
                try? await Task.sleep(for: .milliseconds(120))
                return Captures(image: expectedImage, contextImage: expectedImage)
            }
            let drawn = DrawingPanel.Drawing(
                shapes: [[
                    "id": .string("wf-1"),
                    "type": .string("card"),
                    "rect": .array([.double(100), .double(100), .double(300), .double(200)]),
                ]],
                ids: ["wf-1"],
                bounds: CGRect(x: 100, y: 100, width: 300, height: 200)
            )
            let started = ContinuousClock.now
            let note = await controller.wireframe.captureNote(of: drawn, awaitCapture: false)
            controller.openComposer(note)
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH path1_wireframe_enter_to_comment=%.2f ms (isOpen=%@)", elapsed, controller.commentBox.isOpen ? "true" : "false"))
            #expect(controller.commentBox.isOpen)
            #expect(elapsed < 100, "Wireframe Enter -> CommentPanel open took \(elapsed) ms (should not block on capture)")
            let pending = try #require(controller.commentBox.pending)
            let captures = await pending.capture.value
            #expect(captures.image == expectedImage)
            #expect(captures.contextImage == expectedImage)
            controller.discardComposer()
        }

        // Path 1b: CommentPanel reopen latency (5 cycles, closing window after to release overlay scroller animations)
        do {
            let controller = AnnotationController(
                store: SessionStore(),
                browser: BrowserController(),
                archive: Fixtures.archive(),
                defaults: MemoryDefaults()
            )
            let panel = CommentPanel(controller: controller)
            let marker = CGPoint(x: 300, y: 300)
            let target = CGRect(x: 200, y: 260, width: 100, height: 40)
            panel.show(chip: "Drawing", near: marker, below: target)
            panel.close()

            let started = ContinuousClock.now
            for _ in 0..<5 {
                panel.show(chip: "Drawing", near: marker, below: target)
                panel.close()
            }
            let elapsed = Self.ms(started.duration(to: .now))
            panel.window.close()
            print(String(format: "BENCH path1_comment_panel_reopen_5=%.2f ms (avg=%.2f ms)", elapsed, elapsed / 5.0))
            #expect(elapsed < 500)
        }

        // Path 2a: Draw Escape dispatch latency (0 JS round-trips)
        do {
            let store = SessionStore()
            let controller = AnnotationController(
                store: store,
                browser: BrowserController(),
                archive: Fixtures.archive(),
                defaults: MemoryDefaults()
            )
            let session = store.start(client: "You", url: nil, isLocal: true)
            controller.setStateForTesting(session: session, drafts: [], mode: .open(SessionFlow.Open(isDrawing: true)))
            let started = ContinuousClock.now
            for _ in 0..<100 {
                controller.setDrawingTool("arrow")
                controller.escapePressed()
            }
            let elapsed = Self.ms(started.duration(to: .now))
            print(String(format: "BENCH path2_draw_escape_100=%.2f ms (avg=%.3f ms)", elapsed, elapsed / 100.0))
            #expect(controller.drawing.isToolDown)
            #expect(elapsed < 500)
        }

        // Path 2b: Element click with existing hover opens CommentPanel synchronously
        do {
            let store = SessionStore()
            let controller = AnnotationController(
                store: store,
                browser: BrowserController(),
                archive: Fixtures.archive(),
                defaults: MemoryDefaults()
            )
            let session = store.start(client: "You", url: nil, isLocal: true)
            controller.setStateForTesting(session: session, drafts: [], mode: .open(SessionFlow.Open()))
            let rect = CGRect(x: 200, y: 200, width: 140, height: 40)
            let native = NativeElement(
                app: "Safari", bundleID: nil, window: "Docs", role: "AXButton",
                title: "Save", value: nil, label: nil, identifier: nil, url: nil, path: []
            )
            // Warm up CommentPanel once without triggering ScreenCaptureKit.
            controller.openComposer(NewNote(
                target: .element(.native(native)), frame: rect, marker: CGPoint(x: rect.maxX, y: rect.minY), chip: "Button",
                captures: Captures(image: nil, contextImage: nil)
            ))
            controller.escapePressed()

            let started = ContinuousClock.now
            controller.hover = Picked(frame: rect, element: .native(native), chip: "Button", details: ["Button"])
            controller.click(at: CGPoint(x: rect.midX, y: rect.midY))
            let opened = controller.commentBox.isOpen
            let elapsed = Self.ms(started.duration(to: .now))
            #expect(opened)
            controller.escapePressed()
            print(String(format: "BENCH path2_hover_click=%.2f ms", elapsed))
            #expect(elapsed < 100)
        }

        // Path 3: Note switching in PreviewPanel/DecodedImage (8 notes x 2400x1600 close-up + 1920x1080 context)
        do {
            var closeUps: [Data] = []
            var contexts: [Data] = []
            for i in 0..<8 {
                let closeUpImg = try Self.makeTestCGImage(width: 2400, height: 1600, phase: i)
                let contextImg = try Self.makeTestCGImage(width: 1920, height: 1080, phase: i + 10)
                closeUps.append(try #require(ScreenCapture.encodePNG(closeUpImg)))
                contexts.append(try #require(ScreenCapture.encodePNG(contextImg)))
            }

            DecodedImage.clearCache()
            let closeUpSlot = DecodedImage()
            let contextSlot = DecodedImage()

            // Cold pass: first visit to each note
            let coldStart = ContinuousClock.now
            for i in 0..<8 {
                let img = closeUpSlot.image(of: closeUps[i], maxPixelSize: PreviewView.closeUpMaxPixelSize)
                let ctx = contextSlot.image(of: contexts[i], maxPixelSize: PreviewView.contextMaxPixelSize)
                #expect(img != nil)
                #expect(ctx != nil)
            }
            let coldMs = Self.ms(coldStart.duration(to: .now))

            // Warm pass: switching back through the same 8 notes (shared cache hits)
            let warmStart = ContinuousClock.now
            for i in 0..<8 {
                let img = closeUpSlot.image(of: closeUps[i], maxPixelSize: PreviewView.closeUpMaxPixelSize)
                let ctx = contextSlot.image(of: contexts[i], maxPixelSize: PreviewView.contextMaxPixelSize)
                #expect(img != nil)
                #expect(ctx != nil)
            }
            let warmMs = Self.ms(warmStart.duration(to: .now))
            print(String(format: "BENCH path3_note_switch_cold_8=%.2f ms (avg=%.2f ms)", coldMs, coldMs / 8.0))
            print(String(format: "BENCH path3_note_switch_warm_8=%.2f ms (avg=%.2f ms)", warmMs, warmMs / 8.0))
            #expect(warmMs < 15, "Warm note switching across 8 notes took \(warmMs) ms (expected shared cache hits)")

            // Pre-decoded step pass: PreviewCard pre-decodes adjacent notes on background task
            DecodedImage.clearCache()
            let drafts: [Draft] = (0..<4).map { i in
                let annotation = Annotation(
                    comment: "Note \(i)", target: .region, frame: CGRect(x: 10, y: 10, width: 100, height: 100),
                    image: closeUps[i], contextImage: contexts[i]
                )
                return Draft(annotation: annotation, marker: .zero, chip: "Region", capture: Task { Captures(image: closeUps[i], contextImage: contexts[i]) })
            }
            let card = PreviewCard {
                PreviewPanel(
                    controller: AnnotationController(store: SessionStore(), browser: BrowserController(), archive: Fixtures.archive(), defaults: MemoryDefaults()),
                    defaults: MemoryDefaults()
                )
            }
            card.setStateForTesting(id: drafts[0].id)
            card.predecodeAdjacent(around: drafts[0].id, in: drafts)
            // Wait up to 1 s for background pre-decode of neighbor 1 (both close-up and context) to populate cache.
            let deadline = ContinuousClock.now + .seconds(1)
            while (DecodedImage.cachedImage(of: closeUps[1], maxPixelSize: PreviewView.closeUpMaxPixelSize) == nil
                   || DecodedImage.cachedImage(of: contexts[1], maxPixelSize: PreviewView.contextMaxPixelSize) == nil),
                  ContinuousClock.now < deadline
            {
                try? await Task.sleep(for: .milliseconds(5))
            }
            let predecodedSlot = DecodedImage()
            let predecodedCtxSlot = DecodedImage()
            let stepStart = ContinuousClock.now
            let nextImg = predecodedSlot.image(of: closeUps[1], maxPixelSize: PreviewView.closeUpMaxPixelSize)
            let nextCtx = predecodedCtxSlot.image(of: contexts[1], maxPixelSize: PreviewView.contextMaxPixelSize)
            let stepMs = Self.ms(stepStart.duration(to: .now))
            print(String(format: "BENCH path3_predecoded_step=%.3f ms", stepMs))
            #expect(nextImg != nil)
            #expect(nextCtx != nil)
            #expect(stepMs < 5, "Pre-decoded note step took \(stepMs) ms")
        }
    }
}
