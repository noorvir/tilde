@testable import TildeUI
import AppKit
import Testing
import TildeCore

/// Verifies right-click pass-through across annotation surfaces, `CanvasPanel` held/dropped click
/// recovery, and HUD action refusal behavior/logging.
@MainActor
@Suite(.serialized)
struct ClickPassThroughTests {
    private func makeMouseEvent(
        _ type: NSEvent.EventType,
        at windowPoint: NSPoint = NSPoint(x: 120, y: 120),
        windowNumber: Int = 0,
        buttonNumber: Int = 0,
        reposted: Bool = false
    ) throws -> NSEvent {
        if reposted, type == .rightMouseDown {
            let cg = try #require(CGEvent(
                mouseEventSource: nil,
                mouseType: .rightMouseDown,
                mouseCursorPosition: CGPoint(x: windowPoint.x, y: windowPoint.y),
                mouseButton: .right
            ))
            cg.setIntegerValueField(.eventSourceUserData, value: PointerPassThrough.repostedRightClickMarker)
            return try #require(NSEvent(cgEvent: cg))
        }
        return try #require(NSEvent.mouseEvent(
            with: type,
            location: windowPoint,
            modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: windowNumber,
            context: nil,
            eventNumber: 1,
            clickCount: 1,
            pressure: type == .leftMouseUp || type == .rightMouseUp ? 0 : 1
        ))
    }

    /// Offscreen `CanvasPanel` double so tests never order real windows onto the WindowServer.
    private final class TestCanvasPanel: CanvasPanel {
        var isOnScreen = true
        var canKey = true
        var isKey = false
        var makeKeySucceeds = false

        override var isVisible: Bool { isOnScreen }
        override var canBecomeKey: Bool { canKey }
        override var isKeyWindow: Bool { isKey }

        override func makeKey() {
            if canKey, makeKeySucceeds {
                isKey = true
            }
        }

        override func orderOut(_ sender: Any?) {
            isOnScreen = false
            super.orderOut(sender)
        }

        override func close() {
            isOnScreen = false
            super.close()
        }
    }

    private func makeCanvasPanel() -> TestCanvasPanel {
        let panel = TestCanvasPanel(
            contentRect: NSRect(x: 100, y: 100, width: 400, height: 300),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true
        )
        panel.isReleasedWhenClosed = false
        panel.holdTimeoutDuration = 0.03
        return panel
    }

    private func waitUntil(timeout: Duration = .seconds(1), _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: - Single shared right-click rule

    @Test func sharedRightClickRuleTakesOnlyTildeElements() {
        #expect(!RightClickHit().takesRightClick)
        #expect(RightClickHit(isOverTildeChrome: true).takesRightClick)
        #expect(RightClickHit(isOverTildeWindow: true).takesRightClick)
        #expect(RightClickHit(isOverNoteMarker: true).takesRightClick)
        #expect(RightClickHit(isOverNoteCard: true).takesRightClick)
        #expect(RightClickHit(isOverCanvasItem: true).takesRightClick)
    }

    @Test func overlayPassesRightClickThroughOutsideTildeElementsAndPreventsLoop() async throws {
        let controller = try await Fixtures.controller()
        controller.setStateForTesting(session: Fixtures.session(), mode: .open(SessionFlow.Open()))
        FloatingPanel.isSessionActive = true
        defer { controller.setStateForTesting(session: nil, mode: .idle) }

        var postedPoints: [CGPoint] = []
        let previousPoster = PointerPassThrough.postRightMouseDown
        PointerPassThrough.postRightMouseDown = { point, _, _ in postedPoints.append(point) }
        defer {
            PointerPassThrough.postRightMouseDown = previousPoster
            PointerPassThrough.endRightClickPassThrough()
        }

        let overlay = OverlayWindow(
            frame: NSRect(x: 0, y: 0, width: 400, height: 300),
            level: OverlayWindow.overlayLevel,
            isWindowSized: false,
            controller: controller
        )
        overlay.isReleasedWhenClosed = false
        overlay.ignoresMouseEvents = false
        defer { overlay.close() }

        let rightDown = try makeMouseEvent(.rightMouseDown, at: NSPoint(x: 150, y: 150), windowNumber: overlay.windowNumber)
        overlay.sendEvent(rightDown)

        #expect(postedPoints.count == 1)
        #expect(PointerPassThrough.isPassingRightClickThrough)
        #expect(overlay.ignoresMouseEvents)

        // A reposted right-click must never re-post again.
        let reposted = try makeMouseEvent(.rightMouseDown, at: NSPoint(x: 150, y: 150), windowNumber: overlay.windowNumber, reposted: true)
        overlay.sendEvent(reposted)
        #expect(postedPoints.count == 1)

        PointerPassThrough.endRightClickPassThrough()
        #expect(!PointerPassThrough.isPassingRightClickThrough)
    }

    @Test func canvasRightClickPassesThroughOnEmptySpaceAndTakesCanvasItems() async throws {
        FloatingPanel.isSessionActive = true
        var postedPoints: [CGPoint] = []
        let previousPoster = PointerPassThrough.postRightMouseDown
        PointerPassThrough.postRightMouseDown = { point, _, _ in postedPoints.append(point) }
        defer {
            PointerPassThrough.postRightMouseDown = previousPoster
            PointerPassThrough.endRightClickPassThrough()
        }

        let panel = makeCanvasPanel()
        defer { panel.close() }

        var delivered: [NSEvent.EventType] = []
        panel.onDeliverEvent = { delivered.append($0.type) }

        // Empty canvas: synchronous false -> passes through.
        panel.takesRightClickSync = { _ in false }
        let emptyDown = try makeMouseEvent(.rightMouseDown, at: NSPoint(x: 80, y: 80), windowNumber: panel.windowNumber)
        panel.sendEvent(emptyDown)
        #expect(postedPoints.count == 1)
        #expect(delivered.isEmpty)
        PointerPassThrough.endRightClickPassThrough()

        // Canvas item hit (async): delivers right-down and buffered right-up to the canvas.
        panel.takesRightClickSync = { _ in nil }
        panel.takesRightClickAsync = { _ in true }
        let itemDown = try makeMouseEvent(.rightMouseDown, at: NSPoint(x: 120, y: 120), windowNumber: panel.windowNumber)
        let itemUp = try makeMouseEvent(.rightMouseUp, at: NSPoint(x: 120, y: 120), windowNumber: panel.windowNumber)
        panel.sendEvent(itemDown)
        panel.sendEvent(itemUp)
        try await waitUntil { delivered.count == 2 }
        #expect(postedPoints.count == 1)
        #expect(delivered == [.rightMouseDown, .rightMouseUp])
    }

    // MARK: - CanvasPanel held/dropped click recovery

    @Test func canvasDeliversHeldLeftClickAfterKeyWindowTimeoutWithoutDropping() async throws {
        FloatingPanel.isSessionActive = true
        let panel = makeCanvasPanel()
        defer { panel.close() }

        var delivered: [NSEvent.EventType] = []
        panel.onDeliverEvent = { delivered.append($0.type) }

        let down = try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 100, y: 100), windowNumber: panel.windowNumber)
        let drag = try makeMouseEvent(.leftMouseDragged, at: NSPoint(x: 140, y: 120), windowNumber: panel.windowNumber)
        let up = try makeMouseEvent(.leftMouseUp, at: NSPoint(x: 160, y: 130), windowNumber: panel.windowNumber)

        panel.sendEvent(down)
        panel.sendEvent(drag)
        panel.sendEvent(up)

        try await waitUntil { !panel.isHoldingForKey }
        #expect(!panel.isHoldingForKey)
        #expect(delivered == [.leftMouseDown, .leftMouseDragged, .leftMouseUp])
    }

    @Test func canvasDoesNotSwallowRightClickWhileHoldingForKeyOrTakenByOverlay() async throws {
        FloatingPanel.isSessionActive = true
        var postedPoints: [CGPoint] = []
        let previousPoster = PointerPassThrough.postRightMouseDown
        PointerPassThrough.postRightMouseDown = { point, _, _ in postedPoints.append(point) }
        defer {
            PointerPassThrough.postRightMouseDown = previousPoster
            PointerPassThrough.endRightClickPassThrough()
        }

        let panel = makeCanvasPanel()
        defer { panel.close() }

        var delivered: [NSEvent.EventType] = []
        panel.onDeliverEvent = { delivered.append($0.type) }
        panel.takesRightClickSync = { _ in false }

        // While holdingForKey, a right-click passes through and the held left-click still delivers.
        panel.onPress = { _ in false }
        panel.sendEvent(try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 70, y: 70), windowNumber: panel.windowNumber))
        panel.sendEvent(try makeMouseEvent(.rightMouseDown, at: NSPoint(x: 80, y: 80), windowNumber: panel.windowNumber))
        #expect(postedPoints.count == 1)
        try await waitUntil { !panel.isHoldingForKey }
        #expect(delivered == [.leftMouseDown])
        PointerPassThrough.endRightClickPassThrough()

        // While takenByOverlay (e.g. note label press whose mouseUp was lost), right-click still passes through.
        panel.onPress = { _ in true }
        panel.sendEvent(try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 50, y: 50), windowNumber: panel.windowNumber))
        #expect(panel.isTakenByOverlay)
        panel.sendEvent(try makeMouseEvent(.rightMouseDown, at: NSPoint(x: 60, y: 60), windowNumber: panel.windowNumber))
        #expect(postedPoints.count == 2)
        PointerPassThrough.endRightClickPassThrough()

        // Focus loss clears takenByOverlay cleanly.
        panel.resignKey()
        #expect(!panel.isTakenByOverlay)
    }

    @Test func canvasOrderOutAndDeactivationClearHeldEventsCleanly() async throws {
        FloatingPanel.isSessionActive = true
        let panel = makeCanvasPanel()
        defer { panel.close() }

        var delivered: [NSEvent.EventType] = []
        panel.onDeliverEvent = { delivered.append($0.type) }

        panel.sendEvent(try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 90, y: 90), windowNumber: panel.windowNumber))
        panel.orderOut(nil)
        #expect(!panel.isHoldingForKey)

        try await Task.sleep(for: .milliseconds(80))
        #expect(delivered.isEmpty)
    }

    @Test func canvasDeliversImmediatelyWhenCannotBecomeKey() throws {
        let panel = makeCanvasPanel()
        panel.canKey = false
        defer { panel.close() }

        var delivered: [NSEvent.EventType] = []
        panel.onDeliverEvent = { delivered.append($0.type) }

        panel.sendEvent(try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 90, y: 90), windowNumber: panel.windowNumber))
        #expect(!panel.isHoldingForKey)
        #expect(delivered == [.leftMouseDown])
    }

    @Test func canvasFlushesPriorHeldClickOnSecondLeftMouseDown() async throws {
        FloatingPanel.isSessionActive = true
        let panel = makeCanvasPanel()
        defer { panel.close() }

        var delivered: [NSEvent.EventType] = []
        panel.onDeliverEvent = { delivered.append($0.type) }

        panel.sendEvent(try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 60, y: 60), windowNumber: panel.windowNumber))
        panel.sendEvent(try makeMouseEvent(.leftMouseDown, at: NSPoint(x: 80, y: 80), windowNumber: panel.windowNumber))
        try await waitUntil { !panel.isHoldingForKey }
        #expect(delivered == [.leftMouseDown, .leftMouseDown])
    }

    // MARK: - HUD refusal logging & behavior

    @Test func sessionFlowReportsRefusalReasonsAndControllerLogsRefusedHUDActions() async throws {
        let controller = try await Fixtures.controller()
        var refused: [(SessionFlow.Event, String, String)] = []
        controller.onHUDActionRefused = { event, mode, reason in
            refused.append((event, mode, reason))
        }

        // Idle session refuses HUD actions.
        controller.dispatch(.toggleAnnotating)
        #expect(refused.count == 1)
        #expect(refused.last?.0 == .toggleAnnotating)
        #expect(refused.last?.1 == "idle")
        #expect(refused.last?.2 == "sessionIdle")

        // Open session with 0 notes refuses clearAll.
        controller.setStateForTesting(session: Fixtures.session(), mode: .open(SessionFlow.Open()))
        controller.dispatch(.requestClearAll)
        #expect(refused.count == 2)
        #expect(refused.last?.0 == .requestClearAll)
        #expect(refused.last?.2 == "noNotes")

        // Open question refuses unrelated HUD actions.
        controller.setStateForTesting(
            session: Fixtures.session(),
            drafts: Fixtures.drafts(1),
            mode: .open(SessionFlow.Open(question: .clearAll))
        )
        controller.dispatch(.startDrawing)
        #expect(refused.count == 3)
        #expect(refused.last?.0 == .startDrawing)
        #expect(refused.last?.2 == "questionOpen(clearAll)")

        // Accepted HUD action and non-HUD system event do not log a refusal.
        controller.dispatch(.dismissConfirmation)
        controller.dispatch(.scopeAppInFront)
        #expect(refused.count == 3)
    }
}
