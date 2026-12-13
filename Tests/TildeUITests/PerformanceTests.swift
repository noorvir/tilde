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
        #expect(elapsed < .milliseconds(500), "20 CommentPanel open/close cycles took \(elapsed)")
    }
}
