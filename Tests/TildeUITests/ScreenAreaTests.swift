@testable import TildeUI
import TildeCore
import CoreGraphics
import Foundation
import Testing

struct ScreenAreaTests {
    private let primary = DisplayBounds(displayID: 1, frame: CGRect(x: 0, y: 0, width: 1800, height: 1169))
    private let secondary = DisplayBounds(displayID: 2, frame: CGRect(x: 1800, y: -271, width: 2560, height: 1440))

    // MARK: - Clamping and resolution

    @Test func clampedEnforcesMinSizeDisplayBoundsAndIntegralPoints() {
        let clamped = ScreenArea.clamped(CGRect(x: -40.4, y: 1120.7, width: 20.2, height: 30.8), to: primary.frame)
        #expect(clamped == CGRect(x: 0, y: 1105, width: 64, height: 64))

        let reversed = ScreenArea.clamped(CGRect(x: 500, y: 400, width: -200, height: -150), to: primary.frame)
        #expect(reversed == CGRect(x: 300, y: 250, width: 200, height: 150))

        let oversized = ScreenArea.clamped(CGRect(x: 100, y: 100, width: 5000, height: 5000), to: primary.frame)
        #expect(oversized == primary.frame)

        let tinyDisplay = CGRect(x: 0, y: 0, width: 40, height: 40)
        #expect(ScreenArea.clamped(CGRect(x: 0, y: 0, width: 40, height: 40), to: tinyDisplay) == nil)

        let invalid = CGRect(x: CGFloat.nan, y: 0, width: 100, height: 100)
        #expect(ScreenArea.clamped(invalid, to: primary.frame) == nil)
    }

    @Test func resolveChecksConnectedDisplayAndClamps() {
        let area = ScreenArea(displayID: secondary.displayID, rect: CGRect(x: 4200, y: 1000, width: 400, height: 300))
        let resolved = ScreenArea.resolve(area, in: [primary, secondary])
        #expect(resolved == ScreenArea(displayID: secondary.displayID, rect: CGRect(x: 3960, y: 869, width: 400, height: 300)))

        #expect(ScreenArea.resolve(area, in: [primary]) == nil)
    }

    // MARK: - Persistence

    @Test func saveAndLoadPreservesLocalPositionAcrossDisplayRearrangementAndDisconnect() {
        let defaults = MemoryDefaults()
        let original = ScreenArea(displayID: secondary.displayID, rect: CGRect(x: 2000, y: -171, width: 800, height: 600))
        ScreenArea.save(original, to: defaults, displays: [primary, secondary])

        // Moving the display to the left of the primary display preserves the display-local (200, 100) offset.
        let movedSecondary = DisplayBounds(displayID: secondary.displayID, frame: CGRect(x: -2560, y: 0, width: 2560, height: 1440))
        let restored = ScreenArea.load(from: defaults, displays: [primary, movedSecondary])
        #expect(restored == ScreenArea(displayID: secondary.displayID, rect: CGRect(x: -2360, y: 100, width: 800, height: 600)))

        // Shrinking the display resolution clamps cleanly inside the smaller bounds.
        let shrunkSecondary = DisplayBounds(displayID: secondary.displayID, frame: CGRect(x: 1800, y: 0, width: 900, height: 650))
        let clamped = ScreenArea.load(from: defaults, displays: [primary, shrunkSecondary])
        #expect(clamped == ScreenArea(displayID: secondary.displayID, rect: CGRect(x: 1900, y: 50, width: 800, height: 600)))

        // Disconnecting the display returns nil without erasing stored data.
        #expect(ScreenArea.load(from: defaults, displays: [primary]) == nil)
        #expect(ScreenArea.load(from: defaults, displays: [primary, secondary]) == original)
    }

    // MARK: - Capture geometry

    @Test func areaCaptureGeometryComputesDisplayLocalSourceRectAndEvenRetinaPixels() throws {
        // Primary Retina 2× display.
        let primaryGeo = try #require(ScreenRecorder.areaCaptureGeometry(
            area: CGRect(x: 100, y: 200, width: 800, height: 600),
            displayFrame: primary.frame,
            pointPixelScale: 2
        ))
        #expect(primaryGeo.sourceRect == CGRect(x: 100, y: 200, width: 800, height: 600))
        #expect(primaryGeo.width == 1600)
        #expect(primaryGeo.height == 1200)

        // Offset secondary display with odd points at 1× rounds down to even H.264 dimensions.
        let offsetGeo = try #require(ScreenRecorder.areaCaptureGeometry(
            area: CGRect(x: 1900, y: -171, width: 401, height: 303),
            displayFrame: secondary.frame,
            pointPixelScale: 1
        ))
        #expect(offsetGeo.sourceRect == CGRect(x: 100, y: 100, width: 401, height: 303))
        #expect(offsetGeo.width == 400)
        #expect(offsetGeo.height == 302)

        // Large Retina region scales proportionally to maxSide 2560 with even dimensions.
        let scaledGeo = try #require(ScreenRecorder.areaCaptureGeometry(
            area: CGRect(x: 1800, y: -271, width: 2000, height: 1000),
            displayFrame: secondary.frame,
            pointPixelScale: 2
        ))
        #expect(scaledGeo.sourceRect == CGRect(x: 0, y: 0, width: 2000, height: 1000))
        #expect(scaledGeo.width == 2560)
        #expect(scaledGeo.height == 1280)

        // Degenerate or non-intersecting area returns nil.
        #expect(ScreenRecorder.areaCaptureGeometry(area: CGRect(x: 10, y: 10, width: 1, height: 100), displayFrame: primary.frame, pointPixelScale: 2) == nil)
        #expect(ScreenRecorder.areaCaptureGeometry(area: CGRect(x: 5000, y: 0, width: 200, height: 200), displayFrame: primary.frame, pointPixelScale: 2) == nil)
    }

    // MARK: - Interactive area selection state

    @Test func hitTestingPrioritizesCornersOverEdgesOverInterior() {
        let selection = ScreenArea(displayID: primary.displayID, rect: CGRect(x: 200, y: 200, width: 400, height: 300))
        let state = AreaSelectionState(selection: selection)

        #expect(state.hitTest(at: CGPoint(x: 204, y: 204), on: primary.displayID) == .handle(.topLeft))
        #expect(state.hitTest(at: CGPoint(x: 600, y: 200), on: primary.displayID) == .handle(.topRight))
        #expect(state.hitTest(at: CGPoint(x: 200, y: 500), on: primary.displayID) == .handle(.bottomLeft))
        #expect(state.hitTest(at: CGPoint(x: 598, y: 498), on: primary.displayID) == .handle(.bottomRight))

        #expect(state.hitTest(at: CGPoint(x: 400, y: 202), on: primary.displayID) == .handle(.top))
        #expect(state.hitTest(at: CGPoint(x: 400, y: 498), on: primary.displayID) == .handle(.bottom))
        #expect(state.hitTest(at: CGPoint(x: 203, y: 350), on: primary.displayID) == .handle(.left))
        #expect(state.hitTest(at: CGPoint(x: 597, y: 350), on: primary.displayID) == .handle(.right))

        #expect(state.hitTest(at: CGPoint(x: 400, y: 350), on: primary.displayID) == .interior)
        #expect(state.hitTest(at: CGPoint(x: 50, y: 50), on: primary.displayID) == .outside)
        #expect(state.hitTest(at: CGPoint(x: 400, y: 350), on: secondary.displayID) == .outside)
    }

    @Test func createDragSupportsAllDirectionsClampsToDisplayAndRestoresOnMicroDrag() {
        var state = AreaSelectionState()
        #expect(!state.canConfirm)

        // Bottom-right to top-left drag extending beyond display origin.
        state.mouseDown(at: CGPoint(x: 300, y: 250), display: primary)
        #expect(!state.canConfirm)
        state.mouseDragged(to: CGPoint(x: -50, y: -30), display: primary)
        #expect(state.displayed?.rect == CGRect(x: 0, y: 0, width: 300, height: 250))
        state.mouseUp(display: primary)
        #expect(state.selection == ScreenArea(displayID: primary.displayID, rect: CGRect(x: 0, y: 0, width: 300, height: 250)))
        #expect(state.canConfirm)

        // Accidental click / micro-drag outside restores previous selection.
        state.mouseDown(at: CGPoint(x: 800, y: 600), display: primary)
        #expect(!state.canConfirm)
        state.mouseDragged(to: CGPoint(x: 820, y: 610), display: primary)
        state.mouseUp(display: primary)
        #expect(state.selection == ScreenArea(displayID: primary.displayID, rect: CGRect(x: 0, y: 0, width: 300, height: 250)))
        #expect(state.canConfirm)
    }

    @Test func movingClampsToDisplayWithoutChangingSize() {
        let initial = ScreenArea(displayID: primary.displayID, rect: CGRect(x: 200, y: 200, width: 400, height: 300))
        var state = AreaSelectionState(selection: initial)

        state.mouseDown(at: CGPoint(x: 300, y: 300), display: primary)
        #expect(!state.canConfirm)
        state.mouseDragged(to: CGPoint(x: 2500, y: 2000), display: primary)
        #expect(state.selection == ScreenArea(displayID: primary.displayID, rect: CGRect(x: 1400, y: 869, width: 400, height: 300)))

        state.mouseDragged(to: CGPoint(x: -500, y: -500), display: primary)
        #expect(state.selection == ScreenArea(displayID: primary.displayID, rect: CGRect(x: 0, y: 0, width: 400, height: 300)))
        state.mouseUp(display: primary)
        #expect(state.canConfirm)
    }

    @Test func allEightResizeHandlesRespectMinSizeAndDisplayBounds() {
        let initialRect = CGRect(x: 400, y: 300, width: 300, height: 200)
        for handle in AreaSelectionState.Handle.allCases {
            var state = AreaSelectionState(selection: ScreenArea(displayID: primary.displayID, rect: initialRect))
            let grab: CGPoint = switch handle {
            case .topLeft: CGPoint(x: initialRect.minX, y: initialRect.minY)
            case .top: CGPoint(x: initialRect.midX, y: initialRect.minY)
            case .topRight: CGPoint(x: initialRect.maxX, y: initialRect.minY)
            case .left: CGPoint(x: initialRect.minX, y: initialRect.midY)
            case .right: CGPoint(x: initialRect.maxX, y: initialRect.midY)
            case .bottomLeft: CGPoint(x: initialRect.minX, y: initialRect.maxY)
            case .bottom: CGPoint(x: initialRect.midX, y: initialRect.maxY)
            case .bottomRight: CGPoint(x: initialRect.maxX, y: initialRect.maxY)
            }

            state.mouseDown(at: grab, display: primary)
            // Drag aggressively past the opposite edge to verify minSize clamping.
            state.mouseDragged(to: CGPoint(x: initialRect.midX, y: initialRect.midY), display: primary)
            // Drag far across the opposite edge too.
            let pastOpposite = CGPoint(
                x: grab.x < initialRect.midX ? initialRect.maxX + 200 : initialRect.minX - 200,
                y: grab.y < initialRect.midY ? initialRect.maxY + 200 : initialRect.minY - 200
            )
            state.mouseDragged(to: pastOpposite, display: primary)
            let resized = state.selection?.rect ?? .zero
            #expect(resized.width >= ScreenArea.minSize.width, "handle \(handle) width \(resized.width)")
            #expect(resized.height >= ScreenArea.minSize.height, "handle \(handle) height \(resized.height)")
            #expect(primary.frame.contains(resized), "handle \(handle) escaped display")
            state.mouseUp(display: primary)
            #expect(state.canConfirm)
        }
    }

    @Test func revalidateCancelsActiveDragAndDropsDisconnectedDisplay() {
        let initial = ScreenArea(displayID: secondary.displayID, rect: CGRect(x: 2000, y: 0, width: 400, height: 300))
        var state = AreaSelectionState(selection: initial)
        state.mouseDown(at: CGPoint(x: 2100, y: 100), display: secondary)
        #expect(state.drag != nil)

        state.revalidate(in: [primary])
        #expect(state.drag == nil)
        #expect(state.selection == nil)
    }

    @Test func resolveAcrossDisplayRearrangementPreservesLocalPosition() {
        // Secondary starts at (1800, -271); selection is at local (300, 371) on that display.
        let initial = ScreenArea(displayID: secondary.displayID, rect: CGRect(x: 2100, y: 100, width: 400, height: 300))
        let movedSecondary = DisplayBounds(displayID: secondary.displayID, frame: CGRect(x: -1920, y: 0, width: 1920, height: 1080))

        let resolved = ScreenArea.resolve(initial, from: [primary, secondary], to: [primary, movedSecondary])
        #expect(resolved == ScreenArea(displayID: secondary.displayID, rect: CGRect(x: -1620, y: 371, width: 400, height: 300)))

        var state = AreaSelectionState(selection: initial)
        state.revalidate(from: [primary, secondary], to: [primary, movedSecondary])
        #expect(state.selection == resolved)
    }

    @Test func selectingPresentationAllowsCreateAnywhereWhileAdjustableDoesNot() {
        let area = ScreenArea(displayID: primary.displayID, rect: CGRect(x: 100, y: 100, width: 300, height: 200))
        #expect(AreaSelectionController.Presentation.selecting(area).isInteractive)
        #expect(AreaSelectionController.Presentation.selecting(area).allowsCreateAnywhere)
        #expect(AreaSelectionController.Presentation.adjustable(area).isInteractive)
        #expect(!AreaSelectionController.Presentation.adjustable(area).allowsCreateAnywhere)
        #expect(!AreaSelectionController.Presentation.recording(area, .recording).isInteractive)
    }

    @MainActor
    @Test func cancelAreaModeWhileSelectingPreservesCommittedAreaAndClearInReadyClearsIt() async throws {
        let controller = try await Fixtures.controller()
        let display = try #require(DisplayBounds.active.first)
        let committed = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 40, y: display.frame.minY + 40, width: 240, height: 180)
        )
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .open(SessionFlow.Open(activity: .recording(.ready))))
        controller.scope.set(.area(committed))
        controller.defaults.set(true, forKey: ScreenArea.usesSavedKey)
        defer {
            controller.areaSelection.close()
            controller.defaults.removeObject(forKey: ScreenArea.usesSavedKey)
        }

        // Opening the source dropdown, choosing Select screen area, and pressing Escape cancels
        // picking without wiping the committed area.
        controller.dispatch(.pickSource)
        controller.dispatch(.selectArea)
        let enteredPicking = controller.isPickingArea
        #expect(enteredPicking)
        controller.cancelAreaMode()
        let leftPicking = !controller.isPickingArea
        let isReady = controller.recording == .ready
        let keptSource = controller.scope.source
        let keptSavedFlag = controller.defaults.bool(forKey: ScreenArea.usesSavedKey)
        #expect(leftPicking)
        #expect(isReady)
        #expect(keptSource == .area(committed))
        #expect(keptSavedFlag)

        // Cancelling from Record-ready clears the committed area and saved preference.
        controller.cancelAreaMode()
        let clearedSource = controller.scope.source
        let clearedSavedFlag = controller.defaults.bool(forKey: ScreenArea.usesSavedKey)
        #expect(clearedSource == nil)
        #expect(!clearedSavedFlag)
    }

    @MainActor
    @Test func selectingDoesNotOverwriteReplacementDragOnSubsequentSync() throws {
        let display = try #require(DisplayBounds.active.first)
        let initial = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 40, y: display.frame.minY + 40, width: 200, height: 140)
        )
        let selection = AreaSelectionController()
        defer { selection.close() }

        selection.present(.selecting(initial))
        #expect(selection.state.selection == initial)

        // Simulate dragging a replacement selection while still in `.selecting`, then receiving
        // another `present(.selecting(initial))` from a session sync before clicking Record.
        selection.mouseDown(at: CGPoint(x: display.frame.minX + 300, y: display.frame.minY + 240), on: display)
        selection.mouseDragged(to: CGPoint(x: display.frame.minX + 560, y: display.frame.minY + 420), on: display)
        selection.mouseUp(on: display)
        let dragged = selection.state.selection
        #expect(dragged != nil && dragged != initial)

        selection.present(.selecting(initial))
        #expect(selection.state.selection == dragged)
    }

    @MainActor
    @Test func hasWaitingDraftSaveCoversKeepingDrawAndClearDraftsBumpsEpoch() async throws {
        let controller = try await Fixtures.controller()
        controller.setStateForTesting(session: Fixtures.session(), drafts: Fixtures.drafts(1, withImages: false), mode: .open(SessionFlow.Open()))
        let initialEpoch = controller.draftsEpoch

        let waiter = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(5))
        }
        defer { waiter.cancel() }
        controller.keepingDraw = waiter
        #expect(controller.hasWaitingDraftSave)

        controller.dispatch(.requestClearAll)
        controller.dispatch(.confirm)
        #expect(controller.draftsEpoch == initialEpoch + 1)
        #expect(controller.keepingDraw == nil)
    }

    @MainActor
    @Test func draggingReplacementInSelectingDoesNotOverwriteSavedDefaults() async throws {
        let controller = try await Fixtures.controller()
        let display = try #require(DisplayBounds.active.first)
        let committed = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 40, y: display.frame.minY + 40, width: 220, height: 160)
        )
        let replacement = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 300, y: display.frame.minY + 200, width: 320, height: 240)
        )
        ScreenArea.save(committed, to: controller.defaults, displays: [display])
        controller.defaults.set(true, forKey: ScreenArea.usesSavedKey)
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .open(SessionFlow.Open(activity: .recording(.ready))))
        controller.scope.set(.area(committed))
        defer { controller.areaSelection.close() }

        controller.dispatch(.pickSource)
        controller.dispatch(.selectArea)
        controller.areaSelectionChanged(replacement)

        let saved = ScreenArea.load(from: controller.defaults, displays: [display])
        #expect(saved == committed)
    }

    @MainActor
    @Test func movingDrawCountsInFactsAndWaitUpToDoesNotHangOnStalledTask() async throws {
        let controller = try await Fixtures.controller()
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .open(SessionFlow.Open()))

        let stalled = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(10))
        }
        defer { stalled.cancel() }
        controller.movingDraw = stalled
        let noteCount = controller.facts.notes
        let waiting = controller.hasWaitingDraftSave
        #expect(noteCount == 1)
        #expect(waiting)

        let clock = ContinuousClock()
        let start = clock.now
        await AnnotationController.waitUpTo(.milliseconds(80), for: [stalled])
        let elapsed = start.duration(to: clock.now)
        #expect(elapsed < .seconds(2))
    }

    @MainActor
    @Test func finishingEditDrawingWithZeroShapesDeletesEditedNote() async throws {
        let controller = try await Fixtures.controller()
        let draft = Fixtures.drafts(1, withImages: false)[0]
        var open = SessionFlow.Open()
        open.isDrawing = true
        controller.setStateForTesting(session: Fixtures.session(), drafts: [draft], mode: .open(open))
        controller.wireframe.shownNote = draft.id

        controller.dispatch(.finishDrawing)
        let remaining = controller.drafts.count
        #expect(remaining == 0)
    }
}
