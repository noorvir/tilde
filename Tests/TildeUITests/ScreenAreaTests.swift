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

        // Top-center notch moves the frame; bottom/left/right notches resize.
        #expect(state.hitTest(at: CGPoint(x: 400, y: 202), on: primary.displayID) == .move)
        #expect(state.hitTest(at: CGPoint(x: 400, y: 498), on: primary.displayID) == .handle(.bottom))
        #expect(state.hitTest(at: CGPoint(x: 203, y: 350), on: primary.displayID) == .handle(.left))
        #expect(state.hitTest(at: CGPoint(x: 597, y: 350), on: primary.displayID) == .handle(.right))

        // Frame border outside corners and resize notches moves the area.
        #expect(state.hitTest(at: CGPoint(x: 260, y: 202), on: primary.displayID) == .move)
        #expect(state.hitTest(at: CGPoint(x: 597, y: 260), on: primary.displayID) == .move)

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
        #expect(!AreaSelectionController.Presentation.recording(area, isRecording: true).isInteractive)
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

        // With no saved area in defaults, Select screen area enters `.picking(.area)`, and
        // finishing a drag commits straight into Record-ready adjustable mode with saved defaults.
        controller.defaults.removeObject(forKey: ScreenArea.storageKey)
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

        // With a saved area in defaults, Select screen area commits directly into Record-ready
        // adjustable mode so the dropdown shows the area and clicks pass through.
        ScreenArea.save(committed, to: controller.defaults, displays: [display])
        controller.scope.set(nil)
        controller.dispatch(.pickSource)
        controller.dispatch(.selectArea)
        let committedDirectly = !controller.isPickingArea && controller.recording == .ready && controller.scope.source == .area(committed)
        #expect(committedDirectly)

        // Cancelling from Record-ready clears the active source while preserving the saved rect.
        controller.cancelAreaMode()
        let clearedSource = controller.scope.source
        let clearedSavedFlag = controller.defaults.bool(forKey: ScreenArea.usesSavedKey)
        #expect(clearedSource == nil)
        #expect(!clearedSavedFlag)
        #expect(ScreenArea.load(from: controller.defaults, displays: [display]) == committed)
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
        let initialEpoch = controller.drawLifecycle.epoch

        let waiter = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(5))
        }
        defer { waiter.cancel() }
        controller.drawLifecycle.setKeepingForTesting(waiter)
        #expect(controller.hasWaitingDraftSave)

        controller.dispatch(.requestClearAll)
        controller.dispatch(.confirm)
        #expect(controller.drawLifecycle.epoch == initialEpoch + 1)
        #expect(controller.drawLifecycle.keeping == nil)
    }

    @MainActor
    @Test func draggingInSelectingCommitsDirectlyIntoAdjustableModeAndSavesPosition() async throws {
        let controller = try await Fixtures.controller()
        let display = try #require(DisplayBounds.active.first)
        let drawn = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 300, y: display.frame.minY + 200, width: 320, height: 240)
        )
        controller.defaults.removeObject(forKey: ScreenArea.storageKey)
        controller.defaults.removeObject(forKey: ScreenArea.usesSavedKey)
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .open(SessionFlow.Open(activity: .recording(.ready))))
        defer { controller.areaSelection.close() }

        controller.dispatch(.pickSource)
        controller.dispatch(.selectArea)
        let inPicking = controller.isPickingArea
        #expect(inPicking)

        controller.areaSelectionChanged(drawn)
        let committed = !controller.isPickingArea && controller.recording == .ready && controller.scope.source == .area(drawn)
        let usesSaved = controller.defaults.bool(forKey: ScreenArea.usesSavedKey)
        let saved = ScreenArea.load(from: controller.defaults, displays: [display])
        #expect(committed)
        #expect(usesSaved)
        #expect(saved == drawn)
    }

    @MainActor
    @Test func movingDrawCountsInFactsAndWaitUpToDoesNotHangOnStalledTask() async throws {
        let controller = try await Fixtures.controller()
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .open(SessionFlow.Open()))

        let stalled = Task<Void, Never> {
            try? await Task.sleep(for: .seconds(10))
        }
        defer { stalled.cancel() }
        controller.drawLifecycle.setMovingForTesting(stalled, hasShapes: false)
        let emptyMoveCount = controller.facts.notes
        #expect(emptyMoveCount == 0)

        controller.drawLifecycle.setMovingForTesting(stalled, hasShapes: true)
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
    @Test func finishingEditDrawingWithZeroShapesDeletesOnlyAfterCanvasLoaded() async throws {
        let controller = try await Fixtures.controller()
        let draft = Fixtures.drafts(1, withImages: false)[0]
        var open = SessionFlow.Open()
        open.isDrawing = true
        controller.setStateForTesting(session: Fixtures.session(), drafts: [draft], mode: .open(open))
        controller.wireframe.editingNote = .loading(draft.id)

        // Pressing Done before the restored shapes finished loading must keep the saved note.
        controller.dispatch(.finishDrawing)
        let keptCount = controller.drafts.count
        #expect(keptCount == 1)

        // Once the restored note has loaded and the user deletes all shapes, Done deletes the note.
        controller.setStateForTesting(session: Fixtures.session(), drafts: [draft], mode: .open(open))
        controller.wireframe.editingNote = .loaded(draft.id)
        controller.dispatch(.finishDrawing)
        let remaining = controller.drafts.count
        #expect(remaining == 0)
    }

    @MainActor
    @Test func escapingMidDragInSelectingResetsStateOnReturnToAdjustable() throws {
        let display = try #require(DisplayBounds.active.first)
        let initial = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 40, y: display.frame.minY + 40, width: 200, height: 140)
        )
        let selection = AreaSelectionController()
        defer { selection.close() }

        selection.present(.selecting(initial))
        selection.mouseDown(at: CGPoint(x: display.frame.minX + 300, y: display.frame.minY + 240), on: display)
        selection.mouseDragged(to: CGPoint(x: display.frame.minX + 540, y: display.frame.minY + 420), on: display)
        #expect(selection.state.drag != nil)

        selection.present(.adjustable(initial))
        #expect(selection.state.drag == nil)
        #expect(selection.state.selection == initial)

        // Late mouse-up after cancel must not apply the cancelled drag.
        selection.mouseUp(on: display)
        #expect(selection.state.selection == initial)
    }

    @Test func resizeAppliesDeltaFromGrabPointWithoutInitialJump() {
        let initialRect = CGRect(x: 400, y: 300, width: 300, height: 200)
        var state = AreaSelectionState(selection: ScreenArea(displayID: primary.displayID, rect: initialRect))

        // Grab 8 pt left and 7 pt above the top-left corner (still inside the 12 pt corner hit radius).
        state.mouseDown(at: CGPoint(x: 392, y: 293), display: primary)
        state.mouseDragged(to: CGPoint(x: 402, y: 298), display: primary)
        #expect(state.selection?.rect == CGRect(x: 410, y: 305, width: 290, height: 195))
    }

    @MainActor
    @Test func wireframeSavedRejectsUnknownShapeTypesAndTranslatesOffScreenOrigin() throws {
        let unknownPayload = ##"{"origin":[0,0],"shapes":[{"type":"image","rect":[10,10,100,100],"color":"#FF3B30"}]}"##
        let unknownDraft = Draft(
            annotation: Annotation(
                id: UUID(), comment: "", target: .drawing(shapes: unknownPayload),
                frame: CGRect(x: 10, y: 10, width: 100, height: 100), image: nil, contextImage: nil
            ),
            marker: CGPoint(x: 110, y: 10), chip: "Drawing", capture: Task { Captures(image: nil, contextImage: nil) }
        )
        #expect(WireframeMode.Saved(unknownDraft) == nil)

        let offScreenPayload = ##"{"origin":[-2000,0],"shapes":[{"type":"diamond","rect":[100,100,120,80],"color":"#FF3B30"},{"type":"line","points":[[100,200],[220,240]],"color":"#FF3B30"}]}"##
        let offScreenDraft = Draft(
            annotation: Annotation(
                id: UUID(), comment: "", target: .drawing(shapes: offScreenPayload),
                frame: CGRect(x: -1900, y: 100, width: 120, height: 140), image: nil, contextImage: nil
            ),
            marker: CGPoint(x: -1780, y: 100), chip: "Drawing", capture: Task { Captures(image: nil, contextImage: nil) }
        )
        let saved = try #require(WireframeMode.Saved(offScreenDraft))
        let activeScreen = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let translatedOrigin = WireframeMode.originOnScreen(
            for: saved, of: offScreenDraft, picker: ElementPicker(browser: BrowserController()), activeScreen: activeScreen
        )
        let translatedBounds = DrawingShapes.bounds(of: saved.shapes).offsetBy(dx: translatedOrigin.x, dy: translatedOrigin.y)
        #expect(activeScreen.contains(translatedBounds))
    }

    @Test func restoreInDrawWithUnsavedShapesAsksConfirmation() {
        var open = SessionFlow.Open()
        open.isDrawing = true
        var flow = SessionFlow(mode: .open(open))
        var facts = SessionFlow.Facts(notes: 0)
        facts.shapes = 1

        let effects = flow.handle(.restore, facts)
        #expect(flow.session?.question == .restore)
        #expect(effects.contains(.askRestore))
        #expect(!effects.contains(.restoreDrafts))

        var wfFlow = SessionFlow(mode: .open(open))
        var wfFacts = SessionFlow.Facts(notes: 0)
        wfFacts.hasWireframes = true
        let wfEffects = wfFlow.handle(.restore, wfFacts)
        #expect(wfFlow.session?.question == .restore)
        #expect(wfEffects.contains(.askRestore))
        #expect(!wfEffects.contains(.restoreDrafts))
    }

    @MainActor
    @Test func clearDraftsClearsLiveDrawGroupShownNoteAndMovingDrawBackup() async throws {
        let controller = try await Fixtures.controller()
        let draft = Fixtures.drafts(1, withImages: false)[0]
        controller.setStateForTesting(session: Fixtures.session(), drafts: [draft], mode: .open(SessionFlow.Open()))

        let backup = SessionRecord.Note(
            id: UUID(), comment: "", target: .drawing(shapes: "{}"),
            frame: CGRect(x: 10, y: 10, width: 100, height: 80), marker: CGPoint(x: 110, y: 10),
            chip: "Drawing", anchor: nil, isUnfinished: true
        )
        controller.drawLifecycle.setLiveBackupForTesting(backup)
        let movingWaiter = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        defer { movingWaiter.cancel() }
        controller.drawLifecycle.setMovingForTesting(movingWaiter, backup: backup)
        controller.wireframe.editingNote = .loaded(draft.id)

        let beforeUnfinished = controller.snapshot?.unfinished.count ?? 0
        #expect(beforeUnfinished >= 2)

        controller.dispatch(.requestClearAll)
        controller.dispatch(.confirm)

        let clearedLive = controller.drawLifecycle.liveBackup == nil
        let clearedMoving = controller.drawLifecycle.moving == nil
        let clearedEditing = controller.wireframe.editingNote == .none
        #expect(clearedLive)
        #expect(clearedMoving)
        #expect(clearedEditing)
    }

    @MainActor
    @Test func wireframeSavedRejectsMalformedPointPairsAndTranslatesHorizontalLine() throws {
        let malformedPayload = ##"{"origin":[0,0],"shapes":[{"type":"freehand","points":[[10]],"color":"#FF3B30"}]}"##
        let malformedDraft = Draft(
            annotation: Annotation(
                id: UUID(), comment: "", target: .drawing(shapes: malformedPayload),
                frame: CGRect(x: 10, y: 10, width: 10, height: 10), image: nil, contextImage: nil
            ),
            marker: CGPoint(x: 20, y: 10), chip: "Drawing", capture: Task { Captures(image: nil, contextImage: nil) }
        )
        #expect(WireframeMode.Saved(malformedDraft) == nil)
        // Defensive bounds helper must not crash on malformed point arrays.
        let malformedShapes: [JSONObject] = [["type": .string("freehand"), "points": .array([.array([.double(10)])])]]
        #expect(DrawingShapes.bounds(of: malformedShapes) == .zero)

        // Horizontal line (height == 0) on a disconnected display still translates into the active screen.
        let linePayload = ##"{"origin":[-2000,0],"shapes":[{"type":"line","points":[[100,200],[300,200]],"color":"#FF3B30"}]}"##
        let lineDraft = Draft(
            annotation: Annotation(
                id: UUID(), comment: "", target: .drawing(shapes: linePayload),
                frame: CGRect(x: -1900, y: 200, width: 200, height: 0), image: nil, contextImage: nil
            ),
            marker: CGPoint(x: -1700, y: 200), chip: "Drawing", capture: Task { Captures(image: nil, contextImage: nil) }
        )
        let saved = try #require(WireframeMode.Saved(lineDraft))
        let activeScreen = CGRect(x: 0, y: 0, width: 1800, height: 1169)
        let translatedOrigin = WireframeMode.originOnScreen(
            for: saved, of: lineDraft, picker: ElementPicker(browser: BrowserController()), activeScreen: activeScreen
        )
        let translatedBounds = DrawingShapes.bounds(of: saved.shapes).offsetBy(dx: translatedOrigin.x, dy: translatedOrigin.y)
        #expect(activeScreen.contains(CGPoint(x: translatedBounds.minX, y: translatedBounds.minY)))
        #expect(activeScreen.contains(CGPoint(x: translatedBounds.maxX, y: translatedBounds.maxY)))
    }

    @MainActor
    @Test func discardDrawnShapesCancelsEditWithoutDeletingSavedNote() async throws {
        let controller = try await Fixtures.controller()
        let draft = Fixtures.drafts(1, withImages: false)[0]
        var open = SessionFlow.Open()
        open.isDrawing = true
        controller.setStateForTesting(session: Fixtures.session(), drafts: [draft], mode: .open(open))
        controller.wireframe.editingNote = .loaded(draft.id)

        // Pressing Esc to discard canvas shapes cancels the edit without deleting the saved note on Done.
        controller.discardDrawnShapes()
        let clearedEditing = controller.wireframe.editingNote == .none
        #expect(clearedEditing)

        controller.dispatch(.finishDrawing)
        let remaining = controller.drafts.count
        #expect(remaining == 1)
    }

    @MainActor
    @Test func stopAnnotatingClearsMovingDrawAndBackup() async throws {
        let controller = try await Fixtures.controller()
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .open(SessionFlow.Open()))
        let waiter = Task<Void, Never> { try? await Task.sleep(for: .seconds(5)) }
        defer { waiter.cancel() }
        controller.drawLifecycle.setMovingForTesting(waiter, backup: SessionRecord.Note(
            id: UUID(), comment: "", target: .drawing(shapes: "{}"),
            frame: CGRect(x: 10, y: 10, width: 100, height: 80), marker: CGPoint(x: 110, y: 10),
            chip: "Drawing", anchor: nil, isUnfinished: true
        ))

        controller.stopAnnotating()
        let clearedMoving = controller.drawLifecycle.moving == nil
        #expect(clearedMoving)
    }

    @MainActor
    @Test func syncAreaOverlayClosesDuringSendingMode() async throws {
        let controller = try await Fixtures.controller()
        let display = try #require(DisplayBounds.active.first)
        let area = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 40, y: display.frame.minY + 40, width: 240, height: 180)
        )
        let open = SessionFlow.Open(activity: .recording(.ready))
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .sending(operation: 1, returnTo: open))
        controller.scope.set(.area(area))
        controller.areaSelection.present(.adjustable(area))
        defer { controller.areaSelection.close() }

        controller.syncAreaOverlay()
        let isClosed = !controller.areaSelection.isOpen
        #expect(isClosed)
    }

    @MainActor
    @Test func disconnectAndReconnectDisplayRestoresSavedAreaInRecordReady() async throws {
        let controller = try await Fixtures.controller()
        var currentDisplays = [primary, secondary]
        controller.activeDisplays = { currentDisplays }
        controller.lastDisplays = currentDisplays
        let saved = ScreenArea(displayID: secondary.displayID, rect: CGRect(x: 2000, y: 0, width: 400, height: 300))
        ScreenArea.save(saved, to: controller.defaults, displays: currentDisplays)
        controller.defaults.set(true, forKey: ScreenArea.usesSavedKey)
        controller.setStateForTesting(session: Fixtures.session(), drafts: [], mode: .open(SessionFlow.Open(activity: .recording(.ready))))
        controller.scope.set(.area(saved))
        defer { controller.areaSelection.close() }

        // Disconnect secondary display: source clears to nil while saved preference remains.
        currentDisplays = [primary]
        controller.screensChanged()
        let afterDisconnect = controller.scope.source
        #expect(afterDisconnect == nil)

        // Reconnect secondary display: Record-ready reloads the saved area automatically.
        currentDisplays = [primary, secondary]
        controller.screensChanged()
        let afterReconnect = controller.scope.source
        #expect(afterReconnect == .area(saved))
    }
}
