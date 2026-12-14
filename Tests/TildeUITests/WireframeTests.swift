@testable import TildeUI
import TildeCore
import AppKit
import Carbon.HIToolbox
import SwiftUI
import Testing

/// The mode a session starts in, and the mode that is kept for the next session.
struct StartModeTests {
    typealias Open = SessionFlow.Open
    typealias StartMode = SessionFlow.StartMode

    /// A session starts in the mode that was on last, in annotation mode until one is saved.
    /// An older saved `"wireframe"` normalizes to `.draw`. In Tilde's browser it starts with no
    /// mode, so the user can type an address first.
    @Test func aSessionStartsInTheModeThatWasOnLast() {
        #expect(StartMode(saved: nil, inBrowser: false) == .noMode)
        #expect(StartMode(saved: "annotating", inBrowser: false) == .annotating)
        #expect(StartMode(saved: "none", inBrowser: false) == .noMode)
        #expect(StartMode(saved: "draw", inBrowser: false) == .draw)
        #expect(StartMode(saved: "wireframe", inBrowser: false) == .draw)
        #expect(StartMode(saved: "recording", inBrowser: false) == .noMode)
        for saved in [nil, "annotating", "none", "draw", "wireframe"] {
            #expect(StartMode(saved: saved, inBrowser: true) == .noMode)
        }
    }

    /// A session begins with no mode; the start mode's event then turns that mode on, and that
    /// mode is the one to keep.
    @Test(arguments: [StartMode.annotating, .noMode, .draw])
    func aStartModesEventTurnsTheModeOn(mode: StartMode) {
        var flow = SessionFlow(mode: .idle)
        _ = flow.handle(.begin, SessionFlow.Facts())
        #expect(flow.startMode == .noMode)

        if let event = mode.event {
            _ = flow.handle(event, SessionFlow.Facts())
        }
        #expect(flow.startMode == mode)
        #expect(flow.isAnnotating == (mode == .annotating))
        #expect(flow.session?.isDrawing == (mode == .draw))
    }

    /// The mode on screen is kept, also through a pause of Draw. Recording mode counts as no
    /// mode. A state that is no mode of the user's choice keeps nothing: choosing, the hold key,
    /// another app in front, sending, no session.
    @Test func theModeOnScreenIsTheModeToKeep() {
        func kept(_ open: Open) -> StartMode? {
            SessionFlow(mode: .open(open)).startMode
        }
        #expect(kept(Open()) == .annotating)
        #expect(kept(Open(pauses: [.user])) == .noMode)
        #expect(kept(Open(pauses: [.user, .otherApp])) == .noMode)
        #expect(kept(Open(isDrawing: true)) == .draw)
        #expect(kept(Open(pauses: [.user], isDrawing: true)) == .draw)
        #expect(kept(Open(activity: .recording(.ready))) == .noMode)
        #expect(kept(Open(activity: .recording(.recording))) == .noMode)

        #expect(kept(Open(activity: .picking(.onScreen))) == nil)
        #expect(kept(Open(activity: .picking(.area))) == nil)
        #expect(kept(Open(pauses: [.hold])) == nil)
        #expect(kept(Open(pauses: [.otherApp])) == nil)
        #expect(SessionFlow(mode: .sending(operation: 1, returnTo: Open())).startMode == nil)
        #expect(SessionFlow(mode: .idle).startMode == nil)
    }
}

/// Wireframe tool inside Draw mode, without the canvas's window: shortcuts, notes, reports,
/// bar swap, and HUD width. The canvas's page has its own tests.
@MainActor
@Suite(.serialized)
struct WireframeTests {
    typealias Open = SessionFlow.Open
    let controller: AnnotationController

    init() async throws {
        controller = try await Fixtures.controller()
    }

    private func open(_ open: Open, drafts: [Draft] = []) {
        controller.setStateForTesting(session: Fixtures.session(), drafts: drafts, mode: .open(open))
    }

    /// A key as the keyboard gives it: its character, its key code and its modifiers.
    private func key(_ characters: String, code: Int = 0, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws -> NSEvent {
        try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: 0, context: nil,
            characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat, keyCode: UInt16(code)
        ))
    }

    // MARK: - Tools and shortcuts

    /// W in Draw mode selects the Wireframe tool, and switching to another Draw tool stays in Draw mode.
    @Test func wSelectsWireframeToolInDraw() throws {
        open(Open(isDrawing: true))
        controller.setDrawingTool("arrow")

        #expect(controller.handleKey(try key("w", code: kVK_ANSI_W), in: .canvas))
        #expect(controller.drawing.tool == "wireframe")
        #expect(controller.drawing.isWireframeTool)
        #expect(controller.isDrawing)

        #expect(controller.handleKey(try key("a", code: kVK_ANSI_A), in: .canvas))
        #expect(controller.drawing.tool == "arrow")
        #expect(!controller.drawing.isWireframeTool)
        #expect(controller.isDrawing)

        #expect(controller.handleKey(try key("r", code: kVK_ANSI_R), in: .canvas))
        #expect(controller.drawing.tool == "rectangle")
    }

    // MARK: - Esc and keyboard

    /// The session holds the keyboard, and with it Esc system-wide, in every mode and after Esc
    /// paused it. A pause by the user gives the keyboard to the app in front until the session
    /// goes on; another app in front that pauses the session keeps it too.
    @Test func theSessionHoldsTheKeyboardUntilTheUserPauses() {
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: Fixtures.archive(), defaults: MemoryDefaults())
        controller.setStateForTesting(session: Fixtures.session(), mode: .open(Open(pauses: [.user])))
        controller.dispatch(.toggleAnnotating)
        #expect(controller.holdsKeyboard)

        controller.dispatch(.togglePause)
        #expect(!controller.holdsKeyboard)
        controller.dispatch(.togglePause)
        #expect(controller.holdsKeyboard)

        controller.escapePressed()
        #expect(controller.pauses == [.user])
        #expect(controller.holdsKeyboard)

        // The canvas's window is not opened here.
        controller.dispatch(.startDrawing, with: [.showCanvas: {}])
        #expect(controller.holdsKeyboard)
        controller.dispatch(.togglePause)
        #expect(!controller.holdsKeyboard)
        controller.dispatch(.togglePause)
        controller.dispatch(.toggleAnnotating)
        #expect(controller.holdsKeyboard)

        controller.dispatch(.otherAppInFront)
        #expect(!controller.holdsKeyboard)
        controller.dispatch(.scopeAppInFront)
        #expect(controller.holdsKeyboard)

        controller.dispatch(.requestCancel)
        #expect(controller.session == nil)
        #expect(!controller.holdsKeyboard)
    }

    /// Esc in Draw puts Draw's tool down, and its tool is kept for the next time; a tool's
    /// button or key takes a tool up again.
    @Test func escPutsDrawsToolDown() {
        open(Open(isDrawing: true))
        controller.setDrawingTool("ellipse")
        #expect(!controller.drawing.isToolDown)

        controller.escapePressed()
        #expect(controller.drawing.isToolDown)
        #expect(controller.isToolDown)
        #expect(controller.drawing.tool == "ellipse")
        #expect(controller.isDrawing)
        #expect(controller.pauses.isEmpty)

        controller.setDrawingTool("arrow")
        #expect(!controller.drawing.isToolDown)
        #expect(!controller.isToolDown)
        #expect(controller.drawing.tool == "arrow")
    }

    /// Esc in Draw with wireframe components on the canvas puts the tool down and never discards them.
    @Test func escWithWireframesOnCanvasPutsToolDownInsteadOfDiscarding() {
        var flow = SessionFlow(mode: .open(Open(isDrawing: true)))
        var facts = SessionFlow.Facts(notes: 1)
        facts.shapes = 2
        facts.hasWireframes = true
        let effects = flow.handle(.escape, facts)
        #expect(effects == [.putToolDown])
        #expect(flow.session?.isDrawing == true)
        #expect(flow.session?.question == nil)
    }

    /// The mode on screen goes to the defaults when it changes, for the next session.
    @Test func theModeOnScreenIsSavedForTheNextSession() throws {
        let defaults = MemoryDefaults()
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: Fixtures.archive(), defaults: defaults)
        controller.setStateForTesting(session: Fixtures.session(), mode: .open(Open(pauses: [.user])))
        #expect(defaults.string(forKey: "LastMode") == nil)

        controller.dispatch(.toggleAnnotating)
        #expect(defaults.string(forKey: "LastMode") == "annotating")
        controller.dispatch(.togglePause)
        #expect(defaults.string(forKey: "LastMode") == "none")
        // The canvas's window is not opened here.
        controller.dispatch(.startDrawing, with: [.showCanvas: {}])
        #expect(defaults.string(forKey: "LastMode") == "draw")
        // The hold key and the session's end are no modes to keep.
        controller.dispatch(.toggleAnnotating)
        controller.dispatch(.holdBegan)
        #expect(defaults.string(forKey: "LastMode") == "annotating")
        controller.dispatch(.holdEnded)
        controller.dispatch(.requestCancel)
        #expect(controller.session == nil)
        #expect(defaults.string(forKey: "LastMode") == "annotating")
    }

    /// The sessions in a row that used no canvas are counted, for the choice to load the canvas
    /// ahead; a session that used Draw starts the count again.
    @Test func sessionsWithoutACanvasAreCounted() throws {
        let defaults = MemoryDefaults()
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: Fixtures.archive(), defaults: defaults)
        for count in 1...2 {
            controller.setStateForTesting(session: Fixtures.session(), mode: .open(Open(pauses: [.user])))
            controller.dispatch(.requestCancel)
            #expect(controller.session == nil)
            #expect(defaults.integer(forKey: "SessionsWithoutCanvas") == count)
        }

        controller.setStateForTesting(session: Fixtures.session(), mode: .open(Open(pauses: [.user])))
        // The canvas's window is not opened here.
        controller.dispatch(.startDrawing, with: [.showCanvas: {}])
        controller.dispatch(.requestCancel)
        #expect(controller.session == nil)
        #expect(defaults.integer(forKey: "SessionsWithoutCanvas") == 0)
    }

    // MARK: - Bar swap

    /// The reusable accessory bar swap closes its popover first, then returns to the primary bar.
    @Test func barSwapClosesPopoverBeforeReturningToPrimary() {
        var bar = HUDBarSwap()
        let toggled = bar.handle(.toggle)
        #expect(toggled)
        #expect(bar == HUDBarSwap(isAlternate: true, isPopoverOpen: false))
        let popoverOpened = bar.handle(.togglePopover)
        #expect(popoverOpened)
        #expect(bar == HUDBarSwap(isAlternate: true, isPopoverOpen: true))
        let escapedPopover = bar.handle(.escape)
        #expect(escapedPopover)
        #expect(bar == HUDBarSwap(isAlternate: true, isPopoverOpen: false))
        let pressedCanvas = bar.handle(.canvasPress)
        #expect(pressedCanvas)
        #expect(bar == HUDBarSwap())
        let escapedPrimary = bar.handle(.escape)
        let pressedPrimary = bar.handle(.canvasPress)
        #expect(!escapedPrimary)
        #expect(!pressedPrimary)
    }

    // MARK: - The note and the report

    /// Wireframe detection distinguishes pure and mixed wireframe+Draw notes from plain Draw notes.
    @Test func containsWireframeDetectsWireframeAndMixedShapes() {
        let arrow: JSONObject = ["type": .string("arrow"), "from": .array([.int(10), .int(20)]), "to": .array([.int(100), .int(80)]), "color": .string("#2F76FF")]
        let rect: JSONObject = ["type": .string("rectangle"), "rect": .array([.int(10), .int(20), .int(100), .int(60)]), "color": .string("#FF3B30")]
        #expect(!DrawingShapes.containsWireframe([arrow, rect]))
        #expect(DrawingShapes.containsWireframe(Fixtures.wireframeShapes))
        #expect(DrawingShapes.containsWireframe([Fixtures.wireframeShapes[0], arrow]))
    }

    /// The report of a wireframe has its components from the top left of their window (or of
    /// the screen), with kind, text, borders and rows, without the canvas's ids, and says
    /// what the two pictures show.
    @Test func theReportHasTheComponentsFromTheirWindow() throws {
        let window = Fixtures.window.frame
        let text = WireframeMode.report(of: Fixtures.wireframeShapes, origin: window.origin, isOnWindow: true)
        let report = try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])

        #expect(report["origin"] as? [Double] == [100, 100])
        #expect(report["originIs"] as? String == "window")
        #expect((report["wireframe"] as? String)?.contains("the image shows it drawn over the screen, the context image the screen under it") == true)
        let shapes = try #require(report["shapes"] as? [[String: Any]])
        #expect(shapes.count == 2)
        #expect(shapes[0]["type"] as? String == "card")
        #expect(shapes[0]["text"] as? String == "Plan")
        #expect(shapes[0]["rect"] as? [Double] == [40, 60, 240, 120])
        #expect(shapes[0]["borders"] as? [String] == ["top", "right", "bottom", "left"])
        #expect(shapes[0]["id"] == nil)
        #expect(shapes[0]["color"] == nil)
        #expect(shapes[1]["type"] as? String == "table")
        #expect(shapes[1]["rows"] as? Int == 3)
        #expect(shapes[1]["columns"] as? Int == 2)
        #expect(shapes[1]["rect"] as? [Double] == [40, 200, 400, 160])

        let onScreen = WireframeMode.report(of: Fixtures.wireframeShapes, origin: .zero, isOnWindow: false)
        #expect(onScreen.contains("\"originIs\":\"screen\""))
    }

    /// The agent gets a wireframe as a drawing: the components and what the pictures are, in
    /// the feedback's text.
    @Test func theFeedbackTextDescribesTheWireframe() {
        let draft = Fixtures.wireframe()
        let text = reportText(for: Feedback(annotations: [draft.annotation]), folder: nil)
        #expect(text.contains("Add a plan card"))
        #expect(text.contains("Drawing on the screen"))
        #expect(text.contains("\"type\":\"card\""))
        #expect(text.contains("\"text\":\"Plan\""))
        #expect(text.contains("A wireframe of the change"))
    }

    /// A wireframe's note gives its components back as they were drawn; another note gives none.
    @Test func aWireframeNoteGivesItsComponentsBack() throws {
        let draft = Fixtures.wireframe()
        #expect(draft.isWireframe)
        let saved = try #require(WireframeMode.Saved(draft))
        #expect(saved.origin == Fixtures.window.frame.origin)
        #expect(saved.isOnWindow)
        #expect(saved.shapes.map { $0["type"]?.stringValue } == ["card", "table"])
        #expect(saved.shapes[0]["rect"]?.doubles == [40, 60, 240, 120])

        for other in Fixtures.drafts(3) {
            #expect(!other.isWireframe)
            #expect(WireframeMode.Saved(other) == nil)
        }
        // A plain Draw note also restores its shapes for editing.
        let arrow: JSONObject = ["type": .string("arrow"), "from": .array([.double(10), .double(20)]), "to": .array([.double(100), .double(80)]), "color": .string("#2F76FF")]
        let drawing = Target.drawing(shapes: DrawingShapes.encode([arrow], origin: CGPoint(x: 50, y: 60), element: nil))
        let annotation = Annotation(comment: "", target: drawing, frame: .zero, image: nil, contextImage: nil)
        let plainDraft = Draft(annotation: annotation, marker: .zero, chip: "Drawing", capture: Task { Captures(image: nil, contextImage: nil) })
        #expect(plainDraft.isEditableDrawing)
        let plainSaved = try #require(WireframeMode.Saved(plainDraft))
        #expect(plainSaved.origin == CGPoint(x: 50, y: 60))
        #expect(!plainSaved.isOnWindow)
        #expect(plainSaved.shapes.first?["type"]?.stringValue == "arrow")
    }

    /// A wireframe drawn again keeps its note: the same id, comment and chip, with the new
    /// components, frame, label place, window and pictures.
    @Test func aWireframeDrawnAgainKeepsItsNoteAndComment() async {
        let old = Fixtures.wireframe()
        let moved = Fixtures.wireframeShapes.map { DrawingShapes.moved($0, by: CGVector(dx: 50, dy: 20)) }
        let frame = DrawingShapes.bounds(of: moved)
        let window = ElementPicker.WindowInfo(number: 77, pid: 12, app: "Notes", title: nil, frame: CGRect(x: 0, y: 0, width: 900, height: 700))
        let pictures = Captures(image: Data([1]), contextImage: Data([2]))
        let note = NewNote(
            target: .drawing(shapes: WireframeMode.report(of: moved, origin: .zero, isOnWindow: true)), frame: frame,
            marker: CGPoint(x: frame.maxX, y: frame.minY), chip: WireframeMode.chip, window: window, captures: pictures, drawingIDs: ["a", "b"]
        )

        let redrawn = old.redrawn(as: note)
        #expect(redrawn.id == old.id)
        #expect(redrawn.annotation.comment == "Add a plan card")
        #expect(redrawn.chip == WireframeMode.chip)
        #expect(redrawn.annotation.frame == frame)
        #expect(redrawn.marker == CGPoint(x: frame.maxX, y: frame.minY))
        #expect(redrawn.annotation.image == Data([1]))
        #expect(redrawn.annotation.contextImage == Data([2]))
        #expect(redrawn.sourceWindow == 77)
        #expect(redrawn.sourcePID == 12)
        #expect(WireframeMode.Saved(redrawn)?.shapes.first?["rect"]?.doubles == [190, 180, 240, 120])
        let captures = await redrawn.capture.value
        #expect(captures.image == Data([1]))
    }

    /// Redrawing a note onto a different target (or onto the desktop with no window) clears stale
    /// window, PID, anchor, page, and pictureArea fields instead of keeping the old target's.
    @Test func redrawnClearsStaleTargetFieldsWhenMovedOffWindow() {
        var old = Fixtures.wireframe()
        old.sourceWindow = 77
        old.sourcePID = 12
        old.pictureArea = CGRect(x: 10, y: 20, width: 30, height: 40)
        old.anchor = PageAnchor(url: "https://example.com", selector: "#btn", text: "Save", documentRect: CGRect(x: 10, y: 20, width: 30, height: 40))
        old.page = Task { nil }

        let note = NewNote(
            target: .drawing(shapes: WireframeMode.report(of: Fixtures.wireframeShapes, origin: .zero, isOnWindow: false)),
            frame: CGRect(x: 400, y: 300, width: 200, height: 100),
            marker: CGPoint(x: 600, y: 300),
            chip: "Drawing",
            window: nil,
            anchor: nil,
            pictureArea: nil,
            captures: Captures(image: Data([3]), contextImage: nil)
        )
        let redrawn = old.redrawn(as: note)
        #expect(redrawn.sourceWindow == nil)
        #expect(redrawn.sourcePID == nil)
        #expect(redrawn.anchor == nil)
        #expect(redrawn.pictureArea == nil)
        #expect(redrawn.page == nil)
        #expect(redrawn.fingerprint == nil)
    }

    /// Edit Wireframe on a wireframe's note enters Draw mode with the Wireframe tool and closes
    /// the preview; on another note it does nothing.
    @Test func editWireframeStartsDrawOnlyForAWireframeNote() {
        let wireframe = Fixtures.wireframe()
        let drafts = Fixtures.drafts(1) + [wireframe]
        controller.setStateForTesting(session: Fixtures.session(), drafts: drafts, mode: .open(Open(panel: .preview)), previewID: wireframe.id)

        controller.editWireframe(drafts[0].id)
        #expect(!controller.isDrawing)
        #expect(controller.previewCard.id == wireframe.id)

        controller.editWireframe(wireframe.id)
        #expect(controller.isDrawing)
        #expect(controller.previewCard.id == nil)
        #expect(controller.drawing.tool == "wireframe")
        #expect(controller.wireframe.shownNote == wireframe.id)
        #expect(controller.drafts.count == 2)
    }

    // MARK: - The HUD

    /// The pill keeps its width in Draw mode, paused or not.
    @Test func drawModeKeepsThePillWidth() {
        for pauses in [[], [SessionFlow.PauseReason.user]] as [Set<SessionFlow.PauseReason>] {
            controller.setStateForTesting(session: Fixtures.session(isLocal: true), drafts: Fixtures.drafts(10), mode: .open(Open(pauses: pauses, isDrawing: true)))
            // Inside the panel's 16 pt padding.
            let width = NSHostingView(rootView: HUDView(controller: controller)).fittingSize.width - 32
            #expect(width == HUDView.width)
        }
    }

    /// Draw's tool redraws only the views that observe `drawing`, not the whole controller.
    @Test func aToolDoesNotRedrawTheControllersViews() {
        open(Open(isDrawing: true))
        var changes = 0
        let subscription = controller.objectWillChange.sink { changes += 1 }
        var toolChanges = 0
        let tools = controller.drawing.objectWillChange.sink { toolChanges += 1 }

        controller.setDrawingTool("wireframe")
        controller.drawing.putToolDown()
        #expect(changes == 0)
        #expect(toolChanges > 0)
        subscription.cancel()
        tools.cancel()
    }
}
