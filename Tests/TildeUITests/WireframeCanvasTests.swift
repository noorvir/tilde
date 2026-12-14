@testable import TildeUI
import AppKit
import Testing

/// Wireframe mode on the drawing canvas's page: what the pointer and the keys do to its
/// components, and what the page reports of them. The page is the real one, in no window;
/// each test has its own.
@MainActor
@Suite(.tags(.webKit), .webKitRuns)
struct WireframeCanvasTests {
    typealias Shape = CanvasPage.Shape
    let page: CanvasPage

    /// A component is drawn here: 240 × 120 at (200, 150).
    private let corner = CGPoint(x: 200, y: 150)
    private let oppositeCorner = CGPoint(x: 440, y: 270)
    private let inside = CGPoint(x: 320, y: 210)
    private let allBorders = ["top", "right", "bottom", "left"]

    init() async throws {
        page = CanvasPage()
        try await page.load()
    }

    /// Every wireframe kind has an icon, as Tilde gives them; the kinds menu lists only those.
    private func start(tool: String) async throws {
        let kinds = WireframeMode.kinds.map { "\($0.kind): 'data:,'" }.joined(separator: ", ")
        try await page.draw("setWireframeIcons({\(kinds)})")
        if tool.isEmpty {
            try await page.draw("setNoTool()")
        } else {
            try await page.draw("setTool('wireframe', '\(tool)')")
        }
    }

    /// Draws a component of `tool` with a drag between two corners.
    private func drawComponent(_ tool: String, from start: CGPoint? = nil, to end: CGPoint? = nil) async throws {
        try await self.start(tool: tool)
        try await page.drag(from: start ?? corner, to: end ?? oppositeCorner)
    }

    private func rects() async throws -> [[Double]] {
        try await page.shapes().map(\.rect)
    }

    // MARK: - Tools

    /// A drag with a tool draws that tool's component in the dragged rectangle, with all four
    /// borders; a rectangle and a circle are filled. Done takes it, once.
    @Test func eachToolDrawsItsComponent() async throws {
        for (tool, _, _) in WireframeMode.kinds {
            try await drawComponent(tool)
            let isPlainShape = tool == "rectangle" || tool == "ellipse"
            let expected = Shape(type: tool, rect: [200, 150, 240, 120], borders: allBorders, filled: isPlainShape ? true : nil)
            var drawn = try await page.shapes()
            #expect(drawn.count == 1, "\(tool) drew \(drawn.count) components")
            drawn.indices.forEach { drawn[$0].id = "" }
            #expect(drawn == [expected], "\(tool)")

            let taken = try await page.takeShapes()
            #expect(taken.map(\.type) == [tool])
            #expect(try await page.takeShapes().isEmpty)
        }
    }

    /// On a slow page the next press can come before the page has finished the one before:
    /// each drag still draws its component, and a double-click still types text on one.
    @Test func eachPressIsFinishedAlsoWhenTheNextOneComesFirst() async throws {
        try await start(tool: "card")
        try await page.fireAtOnce([
            ("pointerdown", corner), ("pointermove", oppositeCorner), ("pointerup", oppositeCorner),
            ("pointerdown", CGPoint(x: 600, y: 400)), ("pointermove", CGPoint(x: 800, y: 500)), ("pointerup", CGPoint(x: 800, y: 500)),
        ])
        #expect(try await page.shapes().map(\.type) == ["card", "card"])
        #expect(try await rects() == [[200, 150, 240, 120], [600, 400, 200, 100]])

        try await page.doubleClick(inside)
        #expect(try await page.shows("#tilde-label"))
    }

    /// A tool key right after a release can reach the page before it finishes the drag, as
    /// Tilde's keys come through its main thread: the drag still draws the tool it was pressed
    /// with, and the next one draws the new tool.
    @Test func aToolChosenRightAfterTheReleaseLeavesTheDragsComponent() async throws {
        try await start(tool: "card")
        try await page.run("fire('pointermove', 200, 150); window.pressed = fire('pointerdown', 200, 150); 0")
        // Excalidraw applies the moves once a frame: a wait after each.
        for point in ["320, 210", "440, 270"] {
            try await page.run("fire('pointermove', \(point), {isPressed: true, target: window.pressed}); 0")
            try await page.settle()
        }
        // No timer of the page runs between the release and the new tool.
        try await page.run("fire('pointerup', 440, 270, {target: window.pressed}); window.tildeDraw.setTool('wireframe', 'table'); 0")
        try await page.settle()
        #expect(try await page.shapes().map(\.type) == ["card"])

        try await page.drag(from: CGPoint(x: 600, y: 400), to: CGPoint(x: 800, y: 500))
        #expect(try await page.shapes().map(\.type) == ["card", "table"])
    }

    /// Excalidraw applies a drag's moves once a frame. A component ends where the drag is
    /// released, also when its last move came while the page waited for a frame, and that frame
    /// came before the release.
    @Test func aComponentEndsWhereTheDragIsReleased() async throws {
        try await start(tool: "card")
        try await page.fireAtOnce([("pointerdown", corner), ("pointermove", CGPoint(x: 300, y: 200)), ("pointermove", oppositeCorner)])
        try await page.run("fire('pointerup', \(oppositeCorner.x), \(oppositeCorner.y), {target: window.pressed}); 0")
        try await page.settle()
        #expect(try await rects() == [[200, 150, 240, 120]])
    }

    /// A click on empty space draws nothing, and a drag of a few points too.
    @Test func aClickDrawsNothing() async throws {
        try await start(tool: "card")
        try await page.click(corner)
        try await page.drag(from: corner, to: CGPoint(x: corner.x + 2, y: corner.y + 2))
        #expect(try await page.shapes().isEmpty)
    }

    /// The components are drawn in order, the last one in front; Draw's colour does not reach
    /// a component.
    @Test func componentsStackInTheOrderTheyAreDrawn() async throws {
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 700, y: 500))
        try await drawComponent("table", from: CGPoint(x: 150, y: 160), to: CGPoint(x: 550, y: 400))
        try await page.draw("setColor('#FF3B30')")
        try await drawComponent("button", from: CGPoint(x: 580, y: 420), to: CGPoint(x: 680, y: 460))

        #expect(try await page.shapes().map(\.type) == ["section", "table", "button"])
        let raw = try await page.rawShapes()
        #expect(raw.allSatisfy { $0["color"] == nil })
    }

    // MARK: - Text

    /// A double-click on a component opens its text in place; Return keeps the text, and the
    /// component keeps its place and kind.
    @Test func aDoubleClickTypesAComponentsText() async throws {
        try await drawComponent("card")
        try await page.click(inside)
        #expect(try await !page.shows("#tilde-label"))
        // Apart from the click before.
        try await Task.sleep(for: .milliseconds(450))
        try await page.doubleClick(inside)
        #expect(try await page.shows("#tilde-label"))

        try await page.typeLabel("Plan")
        #expect(try await page.press("Enter"))
        #expect(try await !page.shows("#tilde-label"))
        let texted = try await page.shapes()
        #expect(texted.map(\.text) == ["Plan"])
        #expect(texted.map(\.type) == ["card"])
        #expect(texted.map(\.rect) == [[200, 150, 240, 120]])
    }

    /// Every kind takes a text by a double-click, with its tool or with none.
    @Test func everyKindTakesAText() async throws {
        for (tool, _, _) in WireframeMode.kinds {
            for hasTool in [true, false] {
                try await drawComponent(tool)
                if !hasTool {
                    try await start(tool: "")
                }
                try await page.doubleClick(inside)
                try await page.typeLabel("Go")
                try await page.press("Enter")
                #expect(try await page.shapes().map(\.text) == ["Go"], "\(tool), with its tool: \(hasTool)")
                try await page.draw("clear()")
            }
        }
    }

    /// A double-click types the text of the component under it in every state: with a tool and
    /// with none, selected or not, and nested in a section, for the part and for the section.
    @Test func aDoubleClickTypesTextInEveryState() async throws {
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 700, y: 500))
        try await drawComponent("card", from: CGPoint(x: 150, y: 150), to: CGPoint(x: 350, y: 250))
        let card = CGPoint(x: 250, y: 200)
        let section = CGPoint(x: 500, y: 400)
        var texts: [String?] = [nil, nil]
        for hasTool in [true, false] {
            try await start(tool: hasTool ? "card" : "")
            for isSelected in [false, true] {
                for (index, point) in [section, card].enumerated() {
                    if isSelected {
                        try await page.click(point)
                        try await Task.sleep(for: .milliseconds(450))
                    } else {
                        try await page.click(CGPoint(x: 900, y: 700))
                    }
                    try await page.doubleClick(point)
                    let text = "\(index) \(hasTool) \(isSelected)"
                    try await page.typeLabel(text)
                    try await page.press("Enter")
                    texts[index] = text
                    #expect(try await page.shapes().map(\.text) == texts, "with a tool: \(hasTool), selected: \(isSelected)")
                    #expect(try await page.shapes().count == 2)
                }
            }
        }
    }

    /// Esc in the field keeps the text as it was; a click elsewhere keeps the new text; an
    /// empty text takes the text away.
    @Test func escKeepsTheOldTextAndAClickAwayKeepsTheNewOne() async throws {
        try await drawComponent("button")
        try await page.doubleClick(inside)
        try await page.typeLabel("Save")
        try await page.press("Enter")

        try await page.doubleClick(inside)
        try await page.typeLabel("Cancel")
        #expect(try await page.press("Escape"))
        #expect(try await page.shapes().map(\.text) == ["Save"])
        // Esc in the field is the field's: Tilde does not get it.
        #expect(!page.messages.contains("escape"))

        try await page.doubleClick(inside)
        try await page.typeLabel("Send")
        try await page.click(CGPoint(x: 900, y: 600))
        #expect(try await page.shapes().map(\.text) == ["Send"])

        try await page.doubleClick(inside)
        try await page.typeLabel("")
        try await page.press("Enter")
        #expect(try await page.shapes().map(\.text) == [nil])
    }

    /// A component's text moves and resizes with it. A drag on the text of the selected
    /// component moves the text off it: a free text from then on, which the component no longer
    /// takes along. Undo puts the text back on the component.
    @Test func aTextFollowsItsComponentUntilItIsMovedOffIt() async throws {
        try await drawComponent("card")
        try await start(tool: "")
        try await page.doubleClick(inside)
        try await page.typeLabel("Plan")
        try await page.press("Enter")

        // Away from the text, a drag moves the card and its text.
        try await page.drag(from: CGPoint(x: 230, y: 170), to: CGPoint(x: 280, y: 200))
        #expect(try await rects() == [[250, 180, 240, 120]])
        #expect(try await page.shapes().map(\.text) == ["Plan"])
        try await page.hover(CGPoint(x: 370, y: 240))
        try await page.drag(from: CGPoint(x: 490, y: 300), to: CGPoint(x: 530, y: 340), on: Self.resizer)
        #expect(try await page.shapes().map(\.text) == ["Plan"])

        // The text is in the card's middle, at (390, 260): a drag there moves it off.
        try await page.click(CGPoint(x: 300, y: 200))
        try await page.drag(from: CGPoint(x: 390, y: 260), to: CGPoint(x: 690, y: 460), meta: true)
        let freed = try await page.shapes()
        #expect(freed.map(\.type) == ["card", "text"])
        #expect(freed.map(\.text) == [nil, "Plan"])
        let free = try #require(freed.last?.rect)
        #expect(abs(free[0] + free[2] / 2 - 690) <= 1 && abs(free[1] + free[3] / 2 - 460) <= 1, "\(free)")

        // The card moves without it now.
        try await page.drag(from: CGPoint(x: 260, y: 190), to: CGPoint(x: 160, y: 190), meta: true)
        #expect(try await page.shapes().last?.rect == free)

        try await page.press("z", meta: true)
        try await page.press("z", meta: true)
        let undone = try await page.shapes()
        #expect(undone.map(\.type) == ["card"])
        #expect(undone.map(\.text) == ["Plan"])
    }

    /// Wireframe components and Draw shapes coexist on one canvas: switching to Arrow keeps
    /// wireframe components on screen, unified Undo/Redo steps across both, and restoring a
    /// mixed note brings both back.
    @Test func wireframeAndDrawShapesCoexistWithUnifiedUndoAndRestore() async throws {
        try await drawComponent("card")
        try await page.draw("setColor('#FF3B30')")
        try await page.draw("setTool('arrow')")
        try await page.drag(from: CGPoint(x: 450, y: 210), to: CGPoint(x: 620, y: 210))

        let mixed = try await page.rawShapes()
        #expect(mixed.map { $0["type"]?.stringValue } == ["card", "arrow"])
        #expect(mixed[0]["color"] == nil)
        #expect(mixed[1]["color"]?.stringValue == "#FF3B30")

        // Unified Undo removes the arrow first, then the card; Redo brings both back.
        try await page.draw("undoCanvas()")
        #expect(try await page.rawShapes().map { $0["type"]?.stringValue } == ["card"])
        try await page.draw("undoCanvas()")
        #expect(try await page.rawShapes().isEmpty)
        try await page.draw("redoCanvas()")
        #expect(try await page.rawShapes().map { $0["type"]?.stringValue } == ["card"])
        try await page.draw("redoCanvas()")
        #expect(try await page.rawShapes().map { $0["type"]?.stringValue } == ["card", "arrow"])

        // Restoring a saved mixed note brings back both the card and the coloured arrow.
        try await page.draw("clear()")
        let json = "[{type: 'card', rect: [10, 20, 240, 120], text: 'Plan'}, {type: 'arrow', from: [260, 80], to: [400, 80], color: '#FF3B30'}]"
        try await page.draw("restoreWireframe({shapes: \(json), origin: [100, 100]})")
        let restored = try await page.rawShapes()
        #expect(restored.map { $0["type"]?.stringValue } == ["card", "arrow"])
        #expect(restored[0]["rect"]?.doubles == [110, 120, 240, 120])
        #expect(restored[1]["color"]?.stringValue == "#FF3B30")
    }

    /// Drawing the first wireframe component posts `hasWireframes` before `group` so Tilde never
    /// treats the settling Excalidraw rectangle as a non-wireframe Draw shape.
    @Test func firstWireframeComponentPostsHasWireframesBeforeGroup() async throws {
        try await start(tool: "card")
        let before = page.messages.count
        try await page.drag(from: corner, to: CGPoint(x: corner.x + 240, y: corner.y + 120))
        let emitted = Array(page.messages.dropFirst(before))
        let wfIndex = try #require(emitted.firstIndex(of: "hasWireframes"))
        let groupIndex = try #require(emitted.firstIndex(of: "group"))
        #expect(wfIndex < groupIndex, "expected hasWireframes before group, got \(emitted)")
    }

    /// A note's free text and a component's text show again from its report.
    @Test func aNotesTextShowsAgain() async throws {
        try await start(tool: "card")
        let shapes = "[{type: 'card', rect: [10, 20, 240, 120], text: 'Plan'}, {type: 'text', rect: [10, 160, 60, 18], text: 'Note'}]"
        try await page.draw("restoreWireframe({shapes: \(shapes), origin: [100, 100]})")
        let shown = try await page.shapes()
        #expect(shown.map(\.type) == ["card", "text"])
        #expect(shown.map(\.text) == ["Plan", "Note"])
        #expect(shown.map(\.rect) == [[110, 120, 240, 120], [110, 260, 60, 18]])
    }

    // MARK: - No tool, after Esc

    /// With no tool, as after Esc, a drag on empty space draws nothing; components can still be
    /// moved (a section too), resized and given a text. A tool draws again.
    @Test func withNoToolNothingDrawsAndComponentsStillChange() async throws {
        try await drawComponent("section")
        try await start(tool: "")

        try await page.drag(from: CGPoint(x: 600, y: 500), to: CGPoint(x: 800, y: 650))
        #expect(try await page.shapes().count == 1)

        try await page.drag(from: inside, to: CGPoint(x: inside.x + 50, y: inside.y + 30))
        #expect(try await rects() == [[250, 180, 240, 120]])

        try await page.hover(CGPoint(x: 370, y: 240))
        try await page.drag(from: CGPoint(x: 490, y: 300), to: CGPoint(x: 530, y: 340), on: Self.resizer)
        #expect(try await rects() == [[250, 180, 280, 160]])

        try await page.doubleClick(CGPoint(x: 370, y: 240))
        try await page.typeLabel("Header")
        try await page.press("Enter")
        #expect(try await page.shapes().map(\.text) == ["Header"])

        try await drawComponent("card", from: CGPoint(x: 700, y: 500), to: CGPoint(x: 900, y: 650))
        #expect(try await page.shapes().map(\.type) == ["section", "card"])
    }

    /// With no tool, the page takes a press only on a component and its handles, and anywhere
    /// while text is typed; Tilde lets every other press through to the app behind. A press that
    /// went through ends the selection. With a tool, it takes every press.
    @Test func withNoToolOnlyComponentsTakeThePointer() async throws {
        let empty = CGPoint(x: 800, y: 600)
        try await drawComponent("card")
        #expect(page.messages.last { $0 == "tool" || $0 == "noTool" } == "tool")
        #expect(try await page.takesPointer(empty))

        try await start(tool: "")
        #expect(page.messages.last { $0 == "tool" || $0 == "noTool" } == "noTool")
        #expect(try await page.takesPointer(inside))
        #expect(try await !page.takesPointer(empty))
        // No label tag above the component's top left edge.
        #expect(try await !page.takesPointer(CGPoint(x: corner.x + 20, y: corner.y - 8)))
        // The chip shows above the selected component.
        try await page.click(inside)
        #expect(try await page.shows(Self.chip))
        let center = "(() => { const box = document.querySelector('\(Self.chip)').getBoundingClientRect(); return [box.left + box.width / 2, box.top + box.height / 2]; })()"
        let values = try #require(try await page.run(center) as? [Double])
        let chip = CGPoint(x: values[0], y: values[1])
        #expect(chip.y < corner.y)
        #expect(try await page.takesPointer(chip))

        try await page.draw("pointerWentThrough(true)")
        #expect(try await !page.shows(Self.chip))
        #expect(try await !page.takesPointer(chip))

        // Two clicks apart from the one before are a double-click.
        try await Task.sleep(for: .milliseconds(450))
        try await page.doubleClick(inside)
        #expect(try await page.shows("#tilde-label"))
        #expect(try await page.takesPointer(empty))
        try await page.press("Enter")
        #expect(try await !page.takesPointer(empty))

        // Clicking the Comment button posts a componentComment request for Tilde's native panel.
        try await page.hover(inside)
        try await page.click(on: "#tilde-chip [data-menu=\"comment\"]")
        #expect(page.messages.contains { $0.hasPrefix("componentComment:") })
    }

    // MARK: - Move, resize and copy

    /// With no tool a drag on a component moves it. With a tool a drag draws, also on a
    /// component: a section in a section, a card in it; the chip still moves one. The card
    /// has no children, so it moves alone.
    @Test func aToolDrawsInAComponentAndNoToolMovesIt() async throws {
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 700, y: 500))
        try await drawComponent("section", from: CGPoint(x: 150, y: 150), to: CGPoint(x: 450, y: 400))
        try await drawComponent("card", from: CGPoint(x: 200, y: 200), to: CGPoint(x: 400, y: 300))
        let drawn = try await page.shapes()
        #expect(drawn.map(\.type) == ["section", "section", "card"])
        #expect(drawn.map(\.rect) == [[100, 100, 600, 400], [150, 150, 300, 250], [200, 200, 200, 100]])

        try await page.hover(CGPoint(x: 300, y: 250))
        let chip = try await chipCentre()
        try await page.drag(from: chip, to: CGPoint(x: chip.x + 20, y: chip.y + 10), on: Self.chip)
        #expect(try await rects().last == [220, 210, 200, 100])

        try await start(tool: "")
        try await page.drag(from: CGPoint(x: 300, y: 250), to: CGPoint(x: 360, y: 290))
        let moved = try await page.shapes()
        #expect(moved.map(\.rect) == [[100, 100, 600, 400], [150, 150, 300, 250], [280, 250, 200, 100]])
    }

    /// A move rebuilds the component as new elements; Tilde still hears of the change, so the
    /// draft keeps the new place.
    @Test func aMoveIsAChangeForTheDraft() async throws {
        try await drawComponent("card", from: CGPoint(x: 200, y: 200), to: CGPoint(x: 400, y: 300))
        try await page.hover(CGPoint(x: 300, y: 250))
        let before = page.messages.filter { $0 == "canvasChanged" }.count
        let chip = try await chipCentre()
        try await page.drag(from: chip, to: CGPoint(x: chip.x + 20, y: chip.y + 10), on: Self.chip)
        #expect(try await rects().last == [220, 210, 200, 100])
        try await page.wait { self.page.messages.filter { $0 == "canvasChanged" }.count > before }
    }

    /// A drag on a section draws in it while a tool is chosen: the section stays. Its chip
    /// moves it, with the card drawn in it, which is its child.
    @Test func aDragOnASectionDrawsInIt() async throws {
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 700, y: 500))
        try await drawComponent("card", from: CGPoint(x: 150, y: 150), to: CGPoint(x: 350, y: 250))
        var shapes = try await page.shapes()
        #expect(shapes.map(\.type) == ["section", "card"])
        #expect(shapes.map(\.rect) == [[100, 100, 600, 400], [150, 150, 200, 100]])

        try await page.hover(CGPoint(x: 600, y: 450))
        let chip = try await chipCentre()
        try await page.drag(from: chip, to: CGPoint(x: chip.x + 30, y: chip.y + 40), on: Self.chip)
        shapes = try await page.shapes()
        #expect(shapes.map(\.rect) == [[130, 140, 600, 400], [180, 190, 200, 100]])
    }

    /// The handle at the bottom right resizes a component; the top left stays, and it is never
    /// smaller than 16 × 12.
    @Test func theCornerHandleResizesAComponent() async throws {
        try await drawComponent("table")
        try await page.hover(inside)
        #expect(try await page.shows(Self.resizer))
        try await page.drag(from: oppositeCorner, to: CGPoint(x: 480, y: 300), on: Self.resizer)
        #expect(try await rects() == [[200, 150, 280, 150]])

        try await page.hover(inside)
        try await page.drag(from: CGPoint(x: 480, y: 300), to: CGPoint(x: 100, y: 100), on: Self.resizer)
        #expect(try await rects() == [[200, 150, 16, 12]])
        #expect(try await page.shapes().map(\.type) == ["table"])
    }

    /// Each corner resizes a component from that corner, with the cursor of its diagonal: the
    /// opposite corner stays, also when the pointer goes past it, and the component is never
    /// smaller than 16 × 12. The pointer finds each corner's square itself.
    @Test(arguments: [
        ("nw", CGPoint(x: 200, y: 150), CGPoint(x: 160, y: 120), [160.0, 120, 280, 150], [424.0, 258, 16, 12], "nwse-resize"),
        ("ne", CGPoint(x: 440, y: 150), CGPoint(x: 480, y: 120), [200.0, 120, 280, 150], [200.0, 258, 16, 12], "nesw-resize"),
        ("sw", CGPoint(x: 200, y: 270), CGPoint(x: 160, y: 300), [160.0, 150, 280, 150], [424.0, 150, 16, 12], "nesw-resize"),
        ("se", CGPoint(x: 440, y: 270), CGPoint(x: 480, y: 300), [200.0, 150, 280, 150], [200.0, 150, 16, 12], "nwse-resize"),
    ])
    func eachCornerResizesFromThatCorner(corner: String, from: CGPoint, to: CGPoint, grown: [Double], smallest: [Double], cursor: String) async throws {
        try await drawComponent("table")
        try await start(tool: "")
        try await page.hover(inside)
        let found = "(() => { const e = document.elementFromPoint(\(from.x), \(from.y)); return [e.dataset.corner, getComputedStyle(e).cursor].join(); })()"
        #expect(try await page.run(found) as? String == "\(corner),\(cursor)")
        try await page.drag(from: from, to: to)
        #expect(try await rects() == [grown])

        // Past the opposite corner, from the original size.
        try await page.draw("undoCanvas()")
        try await page.hover(inside)
        let opposite = CGPoint(x: 640 - from.x, y: 420 - from.y)
        try await page.drag(from: from, to: CGPoint(x: opposite.x + (opposite.x - from.x), y: opposite.y + (opposite.y - from.y)))
        #expect(try await rects() == [smallest])
        #expect(try await page.shapes().map(\.type) == ["table"])
    }

    /// The place, colour and cursor of the grip on a component's top edge.
    private func gripInfo() async throws -> String? {
        try await page.run("(() => { const e = document.getElementById('tilde-grip'); if (getComputedStyle(e).display === 'none') return null; const box = e.getBoundingClientRect(); return [box.left, box.top, box.width, box.height, getComputedStyle(e).backgroundColor, getComputedStyle(e).cursor].join(); })()") as? String
    }

    /// A grip on the middle of a component's top edge, in its kind's colour, moves it: with no
    /// tool and with one. It shows with the pointer over the component, and while it is
    /// selected.
    @Test func theTopGripMovesAComponent() async throws {
        try await page.draw("restoreWireframe({shapes: [{type: 'card', rect: [200, 150, 240, 120]}, {type: 'table', rect: [600, 150, 200, 120]}], origin: [0, 0]})")
        try await start(tool: "")
        #expect(try await gripInfo() == nil)
        try await page.hover(inside)
        // 24 × 8, from 2 points above the edge.
        #expect(try await gripInfo() == "308,148,24,8,rgb(47, 123, 246),move")
        try await page.hover(CGPoint(x: 700, y: 210))
        #expect(try await gripInfo() == "688,148,24,8,rgb(14, 147, 132),move")

        try await page.hover(inside)
        try await page.drag(from: CGPoint(x: 320, y: 152), to: CGPoint(x: 360, y: 192))
        #expect(try await rects() == [[240, 190, 240, 120], [600, 150, 200, 120]])

        // With a tool, a press on the grip moves and draws nothing.
        try await start(tool: "card")
        try await page.hover(CGPoint(x: 360, y: 250))
        try await page.drag(from: CGPoint(x: 360, y: 192), to: CGPoint(x: 340, y: 172))
        #expect(try await rects() == [[220, 170, 240, 120], [600, 150, 200, 120]])

        // A click on it selects the component: the grip stays with the pointer away.
        try await start(tool: "")
        try await page.hover(CGPoint(x: 340, y: 230))
        try await page.click(CGPoint(x: 340, y: 172))
        try await page.hover(CGPoint(x: 1000, y: 700))
        #expect(try await gripInfo() == "328,168,24,8,rgb(47, 123, 246),move")
    }

    /// On a narrow component the grip stays at the middle, and the corners win where they meet
    /// it. The grip never covers a chip above the component.
    @Test func theGripLeavesTheCornersAndTheChipFree() async throws {
        try await page.draw("restoreWireframe({shapes: [{type: 'button', rect: [500, 400, 30, 20]}], origin: [0, 0]})")
        try await start(tool: "")
        try await page.hover(CGPoint(x: 515, y: 412))
        #expect(try await gripInfo()?.hasPrefix("503,398,24,8,") == true)
        #expect(try await page.run("document.elementFromPoint(529, 401).dataset.corner") as? String == "ne")
        #expect(try await page.run("document.elementFromPoint(515, 402).id") as? String == "tilde-grip")

        // At the bottom of the screen the chip is above the component, clear of the grip.
        try await page.draw("restoreWireframe({shapes: [{type: 'card', rect: [100, 740, 300, 50]}], origin: [0, 0]})")
        try await page.hover(CGPoint(x: 250, y: 770))
        let overlap = "(() => { const a = document.getElementById('tilde-grip').getBoundingClientRect(); const b = document.getElementById('tilde-chip').getBoundingClientRect(); return a.left < b.right && a.right > b.left && a.top < b.bottom && a.bottom > b.top; })()"
        #expect(try await page.run(overlap) as? Bool == false)
        #expect(try await page.run("document.getElementById('tilde-chip').dataset.side") as? String == "above")
    }

    /// ⌥ and a drag moves a copy, also from the component's text: the first component stays, and
    /// the copy has its kind, its text and its size.
    @Test func optionAndADragCopiesAComponent() async throws {
        try await drawComponent("button")
        try await page.doubleClick(inside)
        try await page.typeLabel("Save")
        try await page.press("Enter")

        try await page.drag(from: inside, to: CGPoint(x: inside.x + 300, y: inside.y + 200), alt: true)
        let shapes = try await page.shapes()
        #expect(shapes.map(\.type) == ["button", "button"])
        #expect(shapes.map(\.text) == ["Save", "Save"])
        #expect(shapes.map(\.rect) == [[200, 150, 240, 120], [500, 350, 240, 120]])
        #expect(shapes[0].id != shapes[1].id)
    }

    /// ⌥ and a drag copies a section too, which a plain drag does not move.
    @Test func optionAndADragCopiesASection() async throws {
        try await drawComponent("section")
        try await page.drag(from: inside, to: CGPoint(x: inside.x + 300, y: inside.y + 200), alt: true)
        #expect(try await page.shapes().map(\.type) == ["section", "section"])
        #expect(try await rects() == [[200, 150, 240, 120], [500, 350, 240, 120]])
    }

    // MARK: - Snapping

    /// A new component's corners go to the lines of the layout under the pointer within 8
    /// points.
    @Test func aNewComponentSnapsToTheLayoutLines() async throws {
        try await page.draw("setSnapTargets({rects: [[400, 300, 200, 100]], containers: [], window: null, screen: null})")
        try await drawComponent("card", from: CGPoint(x: 404, y: 305), to: CGPoint(x: 595, y: 394))
        #expect(try await rects() == [[400, 300, 200, 100]])
        _ = try await page.takeShapes()

        // 9 points away is out of reach.
        try await page.drag(from: CGPoint(x: 409, y: 309), to: CGPoint(x: 591, y: 391))
        #expect(try await rects() == [[409, 309, 182, 82]])
    }

    /// ⌘ turns the snapping to the layout's lines off.
    @Test func commandDrawsWithoutSnapping() async throws {
        try await page.draw("setSnapTargets({rects: [[400, 300, 200, 100]], containers: [], window: null, screen: [0, 0, 1200, 800]})")
        try await start(tool: "card")
        try await page.drag(from: CGPoint(x: 404, y: 305), to: CGPoint(x: 595, y: 394), meta: true)
        #expect(try await rects() == [[404, 305, 191, 89]])
    }

    /// ⌘ turns all snapping off: a component drawn next to another one does not snap to it
    /// either, by Tilde's lines or by the canvas's own.
    @Test func commandDrawsWithoutSnappingToOtherComponents() async throws {
        try await drawComponent("card")
        // 4 points from the first one's left edge, right edge and bottom edge.
        try await page.drag(from: CGPoint(x: 204, y: 274), to: CGPoint(x: 436, y: 394), meta: true)
        #expect(try await rects() == [[200, 150, 240, 120], [204, 274, 232, 120]])

        // Without ⌘ the same drag snaps to them.
        try await page.draw("undoCanvas()")
        try await page.drag(from: CGPoint(x: 204, y: 274), to: CGPoint(x: 436, y: 394))
        #expect(try await rects() == [[200, 150, 240, 120], [200, 270, 240, 124]])
    }

    /// The halves and thirds of the screen, the window and the containers are lines too, and
    /// the guide says which one.
    @Test func aNewComponentSnapsToHalvesAndThirds() async throws {
        try await page.draw("setSnapTargets({rects: [], containers: [[300, 100, 600, 300]], window: [100, 50, 900, 600], screen: [0, 0, 1200, 800]})")
        try await start(tool: "card")
        // The half of the screen: x 600, y 400.
        try await page.hover(CGPoint(x: 597, y: 403))
        #expect(try await page.run("document.body.textContent.includes('½ screen')") as? Bool == true)
        // A third of the window: x 100 + 300, y 50 + 200; the container's right and bottom edges.
        try await page.drag(from: CGPoint(x: 403, y: 247), to: CGPoint(x: 896, y: 397))
        #expect(try await rects() == [[400, 250, 500, 150]])
    }

    /// Components line up with each other: a new one, a moved one and a resized one snap to
    /// the edges and centres of the others, before the layout's lines.
    @Test func componentsSnapToEachOther() async throws {
        try await drawComponent("card")
        // Its left edge is 200, its right 440, its centre 320.
        try await page.drag(from: CGPoint(x: 205, y: 400), to: CGPoint(x: 436, y: 500))
        #expect(try await rects().last == [200, 400, 240, 100])

        // Moved by 243 to the right: its left edge is 3 points from the first one's right edge.
        try await start(tool: "")
        try await page.drag(from: CGPoint(x: 320, y: 450), to: CGPoint(x: 563, y: 450))
        #expect(try await rects().last == [440, 400, 240, 100])

        // Resized: the corner snaps to the first one's bottom edge, 270.
        try await page.hover(CGPoint(x: 560, y: 450))
        try await page.drag(from: CGPoint(x: 680, y: 500), to: CGPoint(x: 800, y: 273), on: Self.resizer)
        #expect(try await rects().last == [440, 400, 360, 12])
    }

    /// Tilde finds the lines under the pointer after it got there: lines that come while the
    /// pointer rests during a drag snap the component at once, with the guide.
    @Test func linesThatComeWhileThePointerRestsSnapAtOnce() async throws {
        try await start(tool: "card")
        try await page.run("""
            fire('pointermove', 200, 150);
            window.pressed = fire('pointerdown', 200, 150);
            fire('pointermove', 300, 230, {isPressed: true, target: window.pressed});
            fire('pointermove', 403, 304, {isPressed: true, target: window.pressed});
            0
            """)
        try await page.settle()
        try await page.draw("setSnapTargets({rects: [[400, 300, 200, 100]], containers: [], window: null, screen: null})")
        let guide = "(() => [...document.querySelectorAll('div')].filter((element) => element.style.borderTopStyle === 'dashed' && element.style.display === 'block').length)()"
        #expect(try await page.run(guide) as? Int == 1)

        try await page.run("fire('pointerup', 403, 304, {target: window.pressed}); 0")
        try await page.settle()
        #expect(try await rects() == [[200, 150, 200, 150]])
    }

    /// A drag starts where it was pressed, also when new lines to snap to come before its first
    /// move. The page last saw the pointer far away, before it went to the app behind; the
    /// pointer comes back on a component and presses it at once; the lines for that place come
    /// next. The component must not jump towards the old place.
    @Test func linesThatComeAtThePressDoNotMoveAComponentToAnOldPlace() async throws {
        try await drawComponent("card")
        try await start(tool: "")
        try await page.hover(CGPoint(x: 900, y: 600))
        try await page.draw("pointerWentThrough(false)")
        try await page.run("window.pressed = fire('pointerdown', 320, 210); 0")
        try await page.draw("setSnapTargets({rects: [], containers: [], window: null, screen: null})")
        #expect(try await rects() == [[200, 150, 240, 120]])

        try await page.run("fire('pointermove', 330, 220, {isPressed: true, target: window.pressed}); fire('pointerup', 330, 220, {target: window.pressed}); 0")
        try await page.settle()
        #expect(try await rects() == [[210, 160, 240, 120]])
    }

    /// The pointer went through to the app behind and comes back on a component: the page shows
    /// the component's handles at once, before any move comes. A press on a corner right after
    /// resizes the component; it does not move it.
    @Test func aPressRightAfterThePointerCameBackResizesByTheCorner() async throws {
        try await drawComponent("card")
        try await start(tool: "")
        try await page.hover(CGPoint(x: 900, y: 600))
        try await page.draw("pointerWentThrough(false)")
        #expect(try await page.run("getComputedStyle(document.querySelector('[data-corner=se]')).display") as? String == "none")

        try await page.draw("pointerCameBack(400, 230)")
        #expect(try await page.run("document.elementFromPoint(440, 270).dataset.corner") as? String == "se")
        try await page.run("window.pressed = fire('pointerdown', 440, 270); fire('pointermove', 460, 290, {isPressed: true, target: window.pressed}); fire('pointerup', 460, 290, {target: window.pressed}); 0")
        try await page.settle()
        #expect(try await rects() == [[200, 150, 260, 140]])
    }

    /// A component being drawn grows from its press, also when new lines come before its first
    /// move: the page last saw the pointer far away, over Tilde's bar, before the press.
    @Test func linesThatComeAtThePressDoNotDrawTowardsAnOldPlace() async throws {
        try await start(tool: "card")
        try await page.hover(CGPoint(x: 900, y: 40))
        try await page.run("window.pressed = fire('pointerdown', 300, 300); 0")
        try await page.draw("setSnapTargets({rects: [], containers: [], window: null, screen: null})")
        #expect(try await rects().allSatisfy { $0[0] == 300 && $0[1] == 300 })
        try await page.run("fire('pointermove', 360, 350, {isPressed: true, target: window.pressed}); 0")
        try await page.settle()
        try await page.run("fire('pointermove', 400, 380, {isPressed: true, target: window.pressed}); fire('pointerup', 400, 380, {target: window.pressed}); 0")
        try await page.settle()
        #expect(try await rects() == [[300, 300, 100, 80]])
    }

    /// The page posts the pointer's place at most 20 times a second, and always the place
    /// where it stopped, so Tilde looks for lines there.
    @Test func theLastPlaceOfAQuickMoveIsPosted() async throws {
        try await start(tool: "card")
        try await page.hover(CGPoint(x: 100, y: 100))
        try await page.run("fire('pointermove', 110, 110); fire('pointermove', 120, 120); 0")
        try await page.wait { self.page.pointers.last == "120,120" }
    }

    /// A moved component snaps by its edges and its centre; ⌘ turns that off.
    @Test func aMovedComponentSnapsToTheLayoutLines() async throws {
        try await page.draw("setSnapTargets({rects: [[600, 400, 300, 200]], containers: [], window: null, screen: null})")
        try await drawComponent("card")
        try await start(tool: "")
        // Its right edge would be at 596 and its bottom at 396: 4 points from the lines.
        try await page.drag(from: inside, to: CGPoint(x: inside.x + 156, y: inside.y + 126))
        #expect(try await rects() == [[360, 280, 240, 120]])

        try await page.drag(from: CGPoint(x: 480, y: 340), to: CGPoint(x: 476, y: 337), meta: true)
        #expect(try await rects() == [[356, 277, 240, 120]])
    }

    // MARK: - Undo, redo and delete

    /// Undo and redo step through every change: a new component, a move, a text, a delete.
    @Test func undoAndRedoStepThroughEveryChange() async throws {
        try await drawComponent("card")
        try await start(tool: "")
        try await page.drag(from: inside, to: CGPoint(x: inside.x + 60, y: inside.y + 40))
        try await page.doubleClick(CGPoint(x: 380, y: 250))
        try await page.typeLabel("Plan")
        try await page.press("Enter")
        try await page.hover(CGPoint(x: 380, y: 250))
        try await page.press("Backspace")
        #expect(try await page.shapes().isEmpty)

        try await page.press("z", meta: true)
        #expect(try await page.shapes().map(\.text) == ["Plan"])
        try await page.press("z", meta: true)
        #expect(try await page.shapes().map(\.text) == [nil])
        #expect(try await rects() == [[260, 190, 240, 120]])
        try await page.draw("undoCanvas()")
        #expect(try await rects() == [[200, 150, 240, 120]])
        try await page.draw("undoCanvas()")
        #expect(try await page.shapes().isEmpty)
        // Nothing is left to undo.
        try await page.draw("undoCanvas()")
        #expect(try await page.shapes().isEmpty)

        try await page.press("z", meta: true, shift: true)
        try await page.press("z", meta: true, shift: true)
        try await page.draw("redoCanvas()")
        let redone = try await page.shapes()
        #expect(redone.map(\.text) == ["Plan"])
        #expect(redone.map(\.rect) == [[260, 190, 240, 120]])
        try await page.draw("redoCanvas()")
        #expect(try await page.shapes().isEmpty)
    }

    /// Delete removes the component under the pointer, or the selected one; the chip's trash
    /// can does the same.
    @Test func deleteRemovesAComponent() async throws {
        try await drawComponent("card")
        try await drawComponent("list", from: CGPoint(x: 600, y: 400), to: CGPoint(x: 800, y: 600))
        try await page.hover(inside)
        try await page.press("Delete")
        #expect(try await page.shapes().map(\.type) == ["list"])

        try await page.hover(CGPoint(x: 700, y: 500))
        try await page.click(on: "[data-action=\"delete\"]")
        #expect(try await page.shapes().isEmpty)
    }

    // MARK: - Groups

    /// How many grouped components show the group badge icon.
    private static let groupMarks = "document.querySelectorAll('#tilde-look [data-group-mark]').length"

    /// With no tool, as after Esc: a press on a component moves or selects it.
    private func putToolDown() async throws {
        try await start(tool: "")
    }

    /// A component drawn fully inside another is its child, and one that is partly outside it
    /// is not. A drag on the parent moves it with its children and theirs; a drag on a child
    /// moves the child alone, with its own children. One undo puts all back. A copy of a
    /// child has the same parent, and its own children are copied with it.
    @Test func aParentMovesWithItsChildrenAndAChildMovesAlone() async throws {
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 700, y: 500))
        try await drawComponent("card")
        try await drawComponent("button", from: CGPoint(x: 220, y: 170), to: CGPoint(x: 320, y: 210))
        try await drawComponent("list", from: CGPoint(x: 650, y: 450), to: CGPoint(x: 800, y: 560))
        var drawn = try await page.shapes()
        #expect(drawn.map(\.type) == ["section", "card", "button", "list"])
        #expect(drawn[0].key != nil && drawn[0].parent == nil)
        #expect(drawn[1].parent == drawn[0].key)
        #expect(drawn[2].parent == drawn[1].key)
        #expect(drawn[3].parent == nil)
        // Each component in a group shows the group badge; the ungrouped list has none.
        #expect(try await page.run(Self.groupMarks) as? Int == 3)

        // A drag on the section, beside the card.
        try await putToolDown()
        try await page.drag(from: CGPoint(x: 150, y: 450), to: CGPoint(x: 200, y: 480), meta: true)
        #expect(try await rects() == [[150, 130, 600, 400], [250, 180, 240, 120], [270, 200, 100, 40], [650, 450, 150, 110]])
        // A drag on the card, beside the button: the section stays.
        try await page.drag(from: CGPoint(x: 450, y: 280), to: CGPoint(x: 430, y: 270), meta: true)
        #expect(try await rects() == [[150, 130, 600, 400], [230, 170, 240, 120], [250, 190, 100, 40], [650, 450, 150, 110]])
        // A drag on the button: the card stays.
        try await page.drag(from: CGPoint(x: 300, y: 210), to: CGPoint(x: 400, y: 230), meta: true)
        #expect(try await rects() == [[150, 130, 600, 400], [230, 170, 240, 120], [350, 210, 100, 40], [650, 450, 150, 110]])
        try await page.draw("undoCanvas()")
        try await page.draw("undoCanvas()")
        #expect(try await rects() == [[150, 130, 600, 400], [250, 180, 240, 120], [270, 200, 100, 40], [650, 450, 150, 110]])

        // ⌥ and a drag on the card: its copy is a child of the section too, and the parent of
        // the button's copy. The originals stay.
        try await page.drag(from: CGPoint(x: 450, y: 280), to: CGPoint(x: 950, y: 280), alt: true, meta: true)
        drawn = try await page.shapes()
        #expect(drawn.map(\.type) == ["section", "card", "button", "list", "card", "button"])
        #expect(drawn.map(\.rect) == [
            [150, 130, 600, 400], [250, 180, 240, 120], [270, 200, 100, 40], [650, 450, 150, 110], [750, 180, 240, 120], [770, 200, 100, 40],
        ])
        #expect(drawn[4].parent == drawn[0].key)
        #expect(drawn[4].key != nil && drawn[4].key != drawn[1].key)
        #expect(drawn[5].parent == drawn[4].key)
        #expect(drawn[1].parent == drawn[0].key && drawn[2].parent == drawn[1].key)
    }

    /// ⌥ and a drag on a component of a selection of several copies them all, with their
    /// children: the copies are grouped among them as the originals are. One undo takes the
    /// copies away.
    @Test func aCopyOfASelectionKeepsItsGroups() async throws {
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 400, y: 300))
        try await drawComponent("card", from: CGPoint(x: 150, y: 150), to: CGPoint(x: 350, y: 250))
        try await drawComponent("list", from: CGPoint(x: 100, y: 400), to: CGPoint(x: 300, y: 600))
        try await putToolDown()
        let onSection = CGPoint(x: 120, y: 280)
        try await page.click(onSection)
        try await page.click(CGPoint(x: 200, y: 500), meta: true)

        try await page.drag(from: onSection, to: CGPoint(x: 620, y: 280), alt: true, meta: true)
        let drawn = try await page.shapes()
        #expect(drawn.map(\.type) == ["section", "card", "list", "section", "card", "list"])
        #expect(drawn.suffix(3).map(\.rect) == [[600, 100, 300, 200], [650, 150, 200, 100], [600, 400, 200, 200]])
        #expect(drawn.prefix(3).map(\.rect) == [[100, 100, 300, 200], [150, 150, 200, 100], [100, 400, 200, 200]])
        #expect(drawn[3].key != nil && drawn[3].key != drawn[0].key)
        #expect(drawn[4].parent == drawn[3].key)
        #expect(drawn[5].parent == nil && drawn[3].parent == nil)
        #expect(drawn[1].parent == drawn[0].key)

        try await page.draw("undoCanvas()")
        #expect(try await page.shapes().count == 3)
    }

    /// Delete on a child removes the child alone. Delete on a parent removes it with its
    /// children and theirs, by the key, the chip's trash can or the context menu; one undo
    /// brings all back.
    @Test func aParentIsDeletedWithItsChildren() async throws {
        let onSection = CGPoint(x: 150, y: 450)
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 700, y: 500))
        try await drawComponent("card")
        try await drawComponent("button", from: CGPoint(x: 220, y: 170), to: CGPoint(x: 320, y: 210))
        try await drawComponent("card", from: CGPoint(x: 460, y: 150), to: CGPoint(x: 680, y: 270))
        try await drawComponent("list", from: CGPoint(x: 650, y: 450), to: CGPoint(x: 800, y: 560))

        try await page.hover(CGPoint(x: 570, y: 210))
        try await page.press("Delete")
        #expect(try await page.shapes().map(\.type) == ["section", "card", "button", "list"])

        try await page.hover(onSection)
        try await page.press("Delete")
        #expect(try await page.shapes().map(\.type) == ["list"])
        try await page.draw("undoCanvas()")
        #expect(try await page.shapes().map(\.type) == ["section", "card", "button", "list"])

        try await page.hover(onSection)
        try await page.click(on: "[data-action=\"delete\"]")
        #expect(try await page.shapes().map(\.type) == ["list"])
        try await page.draw("undoCanvas()")

        #expect(try await page.openContextMenu(at: onSection).contains("deleteSelectedElements"))
        try await page.click(on: "#tilde-context-menu [data-item=\"deleteSelectedElements\"]")
        #expect(try await page.shapes().map(\.type) == ["list"])
    }

    /// ⌘ or ⌃ and a click adds a component to the selection, and takes it out again. The
    /// context menu on a selection of several has Group: the enclosing component or largest by
    /// area becomes the parent regardless of which selected component was right-clicked. On a
    /// parent or a child the menu has Ungroup, after which each moves alone.
    @Test func groupAndUngroupAreInTheContextMenu() async throws {
        let first = CGPoint(x: 200, y: 150)
        let second = CGPoint(x: 600, y: 150)
        try await drawComponent("card", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 300, y: 200))
        try await drawComponent("list", from: CGPoint(x: 500, y: 100), to: CGPoint(x: 700, y: 300))
        try await putToolDown()
        let outlines = "document.querySelectorAll('#tilde-outlines > div').length"
        // The squares on the corners of each selected component that does not have the handles.
        let squares = "document.querySelectorAll('#tilde-outlines [data-selected-corner]').length"

        // One selected component has nothing to group.
        try await page.click(first)
        #expect(try await page.openContextMenu(at: first).contains("group") == false)
        // Esc closes the menu, and the card stays selected, with the handles.
        try await page.press("Escape")
        #expect(try await page.run(squares) as? Int == 0)
        #expect(try await page.shows("[data-corner=\"nw\"]"))
        try await page.click(second, control: true)
        #expect(try await page.run(outlines) as? Int == 1)
        #expect(try await page.run(squares) as? Int == 4)
        try await page.click(second, meta: true)
        #expect(try await page.run(outlines) as? Int == 0)
        // The pointer is on the list, which has the handles: the card shows as selected.
        #expect(try await page.run(squares) as? Int == 4)
        try await page.click(second, meta: true)
        #expect(try await page.run(outlines) as? Int == 1)
        #expect(try await page.run(squares) as? Int == 4)

        // Right-clicking the smaller card still makes the larger list the parent.
        var items = try await page.openContextMenu(at: first)
        #expect(items.contains("group"))
        #expect(!items.contains("ungroup"))
        try await page.click(on: "#tilde-context-menu [data-item=\"group\"]")
        var drawn = try await page.shapes()
        #expect(drawn[1].key != nil && drawn[1].parent == nil)
        #expect(drawn[0].parent == drawn[1].key)
        #expect(try await page.run(Self.groupMarks) as? Int == 2)

        // Dragging the larger parent moves both; dragging the smaller child moves only the child.
        try await page.drag(from: second, to: CGPoint(x: 640, y: 170), meta: true)
        #expect(try await rects() == [[140, 120, 200, 100], [540, 120, 200, 200]])
        try await page.drag(from: CGPoint(x: 240, y: 170), to: CGPoint(x: 240, y: 250), meta: true)
        #expect(try await rects() == [[140, 200, 200, 100], [540, 120, 200, 200]])

        // Edit Wireframe gives the components back as the report has them, parent and child.
        let report = DrawingPanel.json(try await page.rawShapes())
        try await page.draw("clear()")
        try await start(tool: "")
        try await page.draw("restoreWireframe({shapes: \(report), origin: [0, 0]})")
        try await page.settle()
        drawn = try await page.shapes()
        #expect(drawn.count == 2)
        #expect(drawn[1].key != nil)
        #expect(drawn[0].parent == drawn[1].key)

        // Ungroup on the child: the parent then moves alone.
        let child = CGPoint(x: 240, y: 250)
        items = try await page.openContextMenu(at: child)
        #expect(items.contains("ungroup"))
        #expect(!items.contains("group"))
        try await page.click(on: "#tilde-context-menu [data-item=\"ungroup\"]")
        #expect(try await page.shapes().map(\.parent) == [nil, nil])
        #expect(try await page.run(Self.groupMarks) as? Int == 0)
        #expect(try await page.openContextMenu(at: child).contains("ungroup") == false)
        try await page.press("Escape")

        try await page.drag(from: CGPoint(x: 640, y: 170), to: second, meta: true)
        #expect(try await rects() == [[140, 200, 200, 100], [500, 100, 200, 200]])
    }

    // MARK: - The chip

    /// The chip's style menu changes the kind and stays open so options can be adjusted at once,
    /// and single-letter shortcuts (S, C, O, B, G, L, D) switch the hovered or last-drawn
    /// component's kind while keeping its place, text, and borders.
    @Test func theChipChangesTheKind() async throws {
        try await drawComponent("card")
        // Right after drawing, letter shortcuts switch the last-drawn component directly.
        #expect(try await page.press("b"))
        #expect(try await page.shapes().map(\.type) == ["button"])
        #expect(try await page.press("c"))
        #expect(try await page.shapes().map(\.type) == ["card"])

        try await page.doubleClick(inside)
        try await page.typeLabel("Compare")
        try await page.press("Enter")
        try await page.hover(inside)
        #expect(try await !page.shows("#tilde-kinds"))

        try await page.click(on: Self.chip)
        #expect(try await page.shows("#tilde-kinds"))
        try await page.click(on: "[data-kind=\"table\"]")
        let changed = try await page.shapes()
        #expect(changed.map(\.type) == ["table"])
        #expect(changed.map(\.text) == ["Compare"])
        #expect(changed.map(\.rect) == [[200, 150, 240, 120]])
        #expect(changed.map(\.borders) == [allBorders])
        // The menu stays open with Table's row/col controls visible right away.
        #expect(try await page.shows("#tilde-kinds"))
        #expect(try await page.shows("#tilde-kinds [data-action=\"rows:1\"]"))
        #expect(try await page.press("Escape"))
        #expect(try await !page.shows("#tilde-kinds"))

        // Letter shortcuts also switch a hovered component's kind.
        for (letter, expected) in [("s", "section"), ("l", "list"), ("d", "dropdown"), ("o", "ellipse"), ("g", "table")] {
            #expect(try await page.press(letter))
            #expect(try await page.shapes().map(\.type) == [expected], "\(letter)")
        }
    }

    /// The unified style menu sets borders, the rows and columns of a table, and the fill of an
    /// ellipse, which the next ellipse takes.
    @Test func theChipSetsBordersRowsAndFill() async throws {
        try await drawComponent("table")
        try await page.hover(inside)
        try await page.click(on: Self.chip)
        try await page.click(on: "#tilde-kinds [data-action=\"border:top\"]")
        #expect(try await page.shapes().map(\.borders) == [["right", "bottom", "left"]])
        try await page.click(on: "#tilde-kinds [data-action=\"border:left\"]")
        #expect(try await page.shapes().map(\.borders) == [["right", "bottom"]])
        try await page.click(on: "#tilde-kinds [data-action=\"border:all\"]")
        #expect(try await page.shapes().map(\.borders) == [allBorders])
        try await page.click(on: "#tilde-kinds [data-action=\"border:all\"]")
        #expect(try await page.shapes().map(\.borders) == [[]])

        // A table of 240 × 120 has 3 rows and 2 columns until they are set.
        try await page.click(on: "#tilde-kinds [data-action=\"rows:1\"]")
        try await page.click(on: "#tilde-kinds [data-action=\"columns:1\"]")
        try await page.click(on: "#tilde-kinds [data-action=\"columns:1\"]")
        try await page.click(on: "#tilde-kinds [data-action=\"rows:-1\"]")
        try await page.click(on: "#tilde-kinds [data-action=\"rows:-1\"]")
        let table = try await page.shapes()
        #expect(table.map(\.rows) == [2])
        #expect(table.map(\.columns) == [4])
        _ = try await page.takeShapes()

        try await drawComponent("ellipse")
        try await page.hover(inside)
        try await page.click(on: Self.chip)
        try await page.click(on: "#tilde-kinds [data-action=\"filled\"]")
        #expect(try await page.shapes().map(\.filled) == [false])
        try await drawComponent("ellipse", from: CGPoint(x: 600, y: 400), to: CGPoint(x: 800, y: 600))
        #expect(try await page.shapes().map(\.filled) == [false, false])
    }

    /// The chip's Comment button posts a native comment request for that component, and
    /// `setComponentComment` stores the comment on that component only.
    @Test func theChipsCommentButtonOpensTheComponentsComment() async throws {
        try await drawComponent("card")
        try await drawComponent("table", from: CGPoint(x: 600, y: 400), to: CGPoint(x: 800, y: 600))
        let button = "#tilde-chip [data-menu=\"comment\"]"
        try await page.hover(inside)
        try await page.click(on: button)

        let rawMessage = try #require(page.messages.last { $0.hasPrefix("componentComment:") })
        let json = String(rawMessage.dropFirst("componentComment:".count))
        let payload = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        let group = try #require(payload["group"] as? String)
        #expect(payload["chip"] as? String == "Card")
        #expect(payload["comment"] as? String == "")

        try await page.draw("setComponentComment('\(group)', 'Use the brand blue')")
        #expect(try await comments() == ["Use the brand blue", nil])

        try await page.hover(inside)
        try await page.click(on: button)
        let second = try #require(page.messages.last { $0.hasPrefix("componentComment:") })
        #expect(second.contains(#""comment":"Use the brand blue""#))

        try await page.draw("setComponentComment('\(group)', 'Narrower')")
        #expect(try await comments() == ["Narrower", nil])

        let taken = try await page.run("window.tildeDraw.takeNewShapes()") as? String ?? ""
        #expect(taken.contains(#""comment":"Narrower""#))
    }

    private func comments() async throws -> [String?] {
        try await page.rawShapes().map { $0["comment"]?.stringValue }
    }

    // MARK: - Esc

    /// Esc closes the style menu first; once no menu or click-arrow is open, it reaches Tilde
    /// directly so the first Esc puts the tool down.
    @Test func escStepsBackBeforeItReachesTilde() async throws {
        try await drawComponent("card")
        try await page.click(inside)
        try await page.click(on: Self.chip)
        #expect(try await page.shows("#tilde-kinds"))

        #expect(try await page.press("Escape"))
        #expect(try await !page.shows("#tilde-kinds"))
        #expect(!page.messages.contains("escape"))

        #expect(try await page.press("Escape"))
        #expect(page.messages.filter { $0 == "escape" }.count == 1)
        #expect(try await page.shapes().count == 1)
    }

    // MARK: - The window, a note shown again, and the end of the mode

    /// The components keep their place on their window when it moves, and so does what Undo
    /// goes back to.
    @Test func theComponentsFollowTheirWindow() async throws {
        try await drawComponent("card")
        try await page.draw("setWireframeWindow([100, 100, 800, 600])")
        #expect(try await rects() == [[200, 150, 240, 120]])
        try await start(tool: "")
        try await page.drag(from: inside, to: CGPoint(x: inside.x + 60, y: inside.y + 40))

        try await page.draw("setWireframeWindow([130, 120, 800, 600])")
        #expect(try await rects() == [[290, 210, 240, 120]])
        // A resize alone moves nothing.
        try await page.draw("setWireframeWindow([130, 120, 900, 700])")
        #expect(try await rects() == [[290, 210, 240, 120]])

        try await page.draw("undoCanvas()")
        #expect(try await rects() == [[230, 170, 240, 120]])
    }

    /// A note's components show again from its report, at their window's place now, and can
    /// be changed as new ones.
    @Test func aNotesComponentsShowAgain() async throws {
        let report = WireframeMode.report(of: Fixtures.wireframeShapes, origin: Fixtures.window.frame.origin, isOnWindow: true)
        let saved = try #require(WireframeMode.Saved(Fixtures.wireframe()))
        #expect(report.contains("\"originIs\":\"window\""))
        try await start(tool: "card")
        // The window is now at (150, 120).
        try await page.draw("restoreWireframe({shapes: \(DrawingPanel.json(saved.shapes)), origin: [150, 120]})")

        let shown = try await page.shapes()
        #expect(shown.map(\.type) == ["card", "table"])
        #expect(shown.map(\.text) == ["Plan", nil])
        #expect(shown.map(\.rect) == [[190, 180, 240, 120], [190, 320, 400, 160]])
        #expect(shown.map(\.rows) == [nil, 3])
        #expect(shown.map(\.columns) == [nil, 2])
        #expect(shown.map(\.borders) == [allBorders, ["top", "bottom"]])

        try await start(tool: "")
        try await page.drag(from: CGPoint(x: 300, y: 240), to: CGPoint(x: 700, y: 240), meta: true)
        #expect(try await rects().first == [590, 180, 240, 120])
    }

    /// Done takes the components with their text, in points from the top left of the page;
    /// the report then has them from their window. The mode's end drops what was not taken
    /// and keeps what was.
    @Test func doneTakesTheComponentsAndTheModesEndDropsTheRest() async throws {
        try await drawComponent("card")
        try await page.doubleClick(inside)
        try await page.typeLabel("Plan")
        try await page.press("Enter")
        let raw = try await page.rawShapes()
        let taken = try await page.takeShapes()
        #expect(taken.map(\.text) == ["Plan"])

        let report = WireframeMode.report(of: raw, origin: CGPoint(x: 100, y: 100), isOnWindow: true)
        let object = try #require(JSONSerialization.jsonObject(with: Data(report.utf8)) as? [String: Any])
        let shapes = try #require(object["shapes"] as? [[String: Any]])
        #expect(shapes.first?["type"] as? String == "card")
        #expect(shapes.first?["text"] as? String == "Plan")
        #expect(shapes.first?["rect"] as? [Double] == [100, 50, 240, 120])
        #expect(shapes.first?["id"] == nil)

        try await drawComponent("list", from: CGPoint(x: 600, y: 400), to: CGPoint(x: 800, y: 600))
        #expect(try await page.shapes().map(\.type) == ["list"])
        try await page.draw("setTool('arrow')")
        #expect(try await page.shapes().map(\.type) == ["list"])
        let kept = try await page.run("window.tildeDraw.shapesOf(['\(taken[0].id)'])") as? String
        #expect(kept?.contains("\"text\":\"Plan\"") == true)
    }

    // MARK: - Draw mode on the same page

    /// Draw mode still draws its shapes in its colour and says so to Tilde. With no tool, as
    /// after Esc, nothing draws until a tool is chosen.
    @Test func drawModeDrawsAndNoToolDrawsNothing() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: corner, to: oppositeCorner)
        try await page.wait { self.page.messages.contains("group") }
        let raw = try await page.rawShapes()
        #expect(raw.count == 1)
        #expect(raw.first?["type"]?.stringValue == "rectangle")
        #expect(raw.first?["color"]?.stringValue == "#FF3B30")
        #expect(raw.first?["rect"]?.doubles == [200, 150, 240, 120])
        _ = try await page.takeShapes()
        try await page.draw("endEditing()")

        try await page.draw("setNoTool()")
        #expect(page.messages.contains("noTool"))
        #expect(try await !page.takesPointer(CGPoint(x: 600, y: 400)))
        try await page.drag(from: CGPoint(x: 600, y: 400), to: CGPoint(x: 800, y: 600))
        #expect(try await page.shapes().isEmpty)
        #expect(page.messages.filter { $0 == "group" }.count == 1)

        try await page.draw("setTool('ellipse')")
        try await page.drag(from: CGPoint(x: 600, y: 400), to: CGPoint(x: 800, y: 600))
        try await page.wait { self.page.messages.filter { $0 == "group" }.count == 2 }
        #expect(try await page.rawShapes().first?["type"]?.stringValue == "ellipse")
    }

    /// The chip goes just above the component, right-aligned with its right edge.
    @Test func theChipIsAboveTheComponent() async throws {
        try await restore("[{type: 'card', rect: [200, 150, 240, 120]}]")
        try await page.hover(inside)
        let width = try await chipWidth()
        // The chip is 22 high and 4 above the component.
        #expect(try await chipBox() == [440 - width, 124, width])

        try await page.hover(CGPoint(x: 430, y: 147))
        #expect(try await page.shows("#tilde-chip"))
        try await page.hover(CGPoint(x: 430, y: 133))
        #expect(try await page.shows("#tilde-chip"))
    }

    /// At the top of the screen the chip goes just below the component, still right-aligned.
    @Test func atTheTopTheChipIsBelowTheComponent() async throws {
        try await restore("[{type: 'card', rect: [300, 10, 200, 60]}]")
        try await page.hover(CGPoint(x: 400, y: 40))
        let width = try await chipWidth()
        #expect(try await chipBox() == [500 - width, 74, width])

        try await page.hover(CGPoint(x: 490, y: 73))
        #expect(try await page.shows("#tilde-chip"))
    }

    /// The chip stays on the screen at its left and right edges, right-aligned with the component.
    @Test func theChipStaysOnTheScreen() async throws {
        try await restore("[{type: 'card', rect: [-60, 100, 200, 80]}, {type: 'table', rect: [1100, 300, 90, 80]}, {type: 'button', rect: [600, 500, 20, 40]}]")
        try await page.hover(CGPoint(x: 50, y: 140))
        var width = try await chipWidth()
        #expect(try await chipBox() == [max(140 - width, 0), 74, width])

        try await page.hover(CGPoint(x: 1150, y: 340))
        width = try await chipWidth()
        #expect(try await chipBox() == [1190 - width, 274, width])

        try await page.hover(CGPoint(x: 610, y: 520))
        width = try await chipWidth()
        #expect(try await chipBox() == [620 - width, 474, width])
        #expect(width > 20)
    }

    /// The style menu includes a row of 5 border toggles (All, Top, Right, Bottom, Left) that
    /// stays open while borders change, and closes on a second click on the chip, on Esc, and on
    /// a click elsewhere. Near the screen's corner it stays on the screen.
    @Test func theBordersMenuSetsEachSide() async throws {
        try await drawComponent("card")
        try await page.hover(inside)
        #expect(try await !page.shows("#tilde-kinds"))

        try await page.click(on: Self.chip)
        #expect(try await page.shows("#tilde-kinds"))
        #expect(try await checked() == ["All borders": true, "Top border": true, "Right border": true, "Bottom border": true, "Left border": true])
        try await page.click(on: "#tilde-kinds [data-action=\"border:top\"]")
        #expect(try await page.shapes().map(\.borders) == [["right", "bottom", "left"]])
        #expect(try await checked() == ["All borders": false, "Top border": false, "Right border": true, "Bottom border": true, "Left border": true])
        try await page.click(on: "#tilde-kinds [data-action=\"border:all\"]")
        #expect(try await page.shapes().map(\.borders) == [allBorders])
        #expect(try await page.shows("#tilde-kinds"))

        try await page.click(on: Self.chip)
        #expect(try await !page.shows("#tilde-kinds"))
        try await page.click(on: Self.chip)
        try await page.press("Escape")
        #expect(try await !page.shows("#tilde-kinds"))
        #expect(!page.messages.contains("escape"))
        try await page.click(on: Self.chip)
        try await page.click(CGPoint(x: 900, y: 100))
        #expect(try await !page.shows("#tilde-kinds"))

        try await restore("[{type: 'card', rect: [1080, 740, 110, 50]}]")
        try await page.hover(CGPoint(x: 1130, y: 760))
        try await page.click(on: Self.chip)
        let menu = try await box(of: "#tilde-kinds")
        #expect(menu[0] >= 0 && menu[0] + menu[2] <= CanvasPage.size.width)
        #expect(menu[1] >= 0 && menu[1] + menu[3] <= CanvasPage.size.height)
    }

    /// Restoring a mixed wireframe note with freehand pen strokes produces valid elements with
    /// distinct IDs, zero page errors, and clean removal.
    @Test func restoringAMixedNoteWithFreehandStrokesKeepsEveryShapeValid() async throws {
        try await restore("""
        [
            {type: 'card', rect: [100, 100, 200, 120]},
            {type: 'arrow', from: [120, 120], to: [260, 180], color: '#2F76FF'},
            {type: 'freehand', points: [[150, 250], [190, 270], [230, 260]], color: '#FF3B30'},
            {type: 'freehand', points: [[300, 250], [340, 290]], color: '#34C759'}
        ]
        """)
        let restored = try await page.shapes()
        #expect(restored.map(\.type) == ["card", "arrow", "freehand", "freehand"])
        let ids = restored.map(\.id)
        #expect(ids.allSatisfy { !$0.isEmpty })
        #expect(Set(ids).count == 4)
        #expect(page.messages.filter { $0.hasPrefix("error:") }.isEmpty)

        let idsJSON = ids.map { "'\($0)'" }.joined(separator: ", ")
        try await page.draw("remove([\(idsJSON)])")
        #expect(try await page.shapes().isEmpty)
    }

    /// Switching from Wireframe to Arrow right after releasing a drag still converts the drag
    /// into a wireframe component rather than leaving an invisible Excalidraw rectangle behind.
    @Test func switchingToArrowRightAfterWireframeReleaseStillConvertsTheComponent() async throws {
        try await start(tool: "card")
        try await page.run("fire('pointermove', 200, 150); window.pressed = fire('pointerdown', 200, 150); 0")
        for point in ["320, 210", "440, 270"] {
            try await page.run("fire('pointermove', \(point), {isPressed: true, target: window.pressed}); 0")
            try await page.settle()
        }
        try await page.run("fire('pointerup', 440, 270, {target: window.pressed}); window.tildeDraw.setTool('arrow'); 0")
        try await page.settle()
        #expect(try await page.shapes().map(\.type) == ["card"])
    }

    /// Restoring and re-describing a freehand stroke keeps all points without 4x decimation.
    @Test func freehandRoundTripPreservesAllPoints() async throws {
        let points = (0..<12).map { i in "[\(150 + i * 10), \(250 + (i % 3) * 8)]" }.joined(separator: ", ")
        try await restore("[{type: 'freehand', points: [\(points)], color: '#FF3B30'}]")
        let round1 = try await page.rawShapes()
        let pts1 = try #require(round1.first?["points"]?.arrayValue)
        #expect(pts1.count == 12)
    }

    /// With no tool, a hollow Draw rectangle takes the pointer on its border and lets its interior
    /// pass through to windows behind.
    @Test func noToolLetsHollowDrawRectangleInteriorPassThrough() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 200, y: 150), to: CGPoint(x: 440, y: 310))
        try await page.draw("setNoTool()")

        // Border takes the pointer; hollow centre passes through.
        #expect(try await page.takesPointer(CGPoint(x: 200, y: 230)))
        #expect(try await !page.takesPointer(CGPoint(x: 320, y: 230)))
    }

    /// Adding Draw text next to an existing Draw rectangle selects only the new text so Delete
    /// removes only the text and leaves the rectangle untouched.
    @Test func addingDrawTextDoesNotSelectExistingDrawShapes() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 150, y: 150), to: CGPoint(x: 350, y: 260))

        try await page.draw("setTool('text')")
        try await page.hover(CGPoint(x: 500, y: 200))
        // Allow React to commit Excalidraw's newElement between pointerdown and pointerup so the
        // text editor opens on pointerup (just like a real mouse click).
        try await page.run("window.pressed = fire('pointerdown', 500, 200); 0")
        try await page.settle()
        try await page.run("fire('pointerup', 500, 200, {target: window.pressed}); 0")
        try await page.settle()
        #expect(try await page.shows(".excalidraw-wysiwyg"))
        try await page.run("""
            (() => {
              const field = document.querySelector('.excalidraw-wysiwyg');
              field.focus();
              field.value = 'Note';
              field.dispatchEvent(new Event('input', { bubbles: true }));
              field.dispatchEvent(new FocusEvent('focusout', { bubbles: true }));
              field.dispatchEvent(new FocusEvent('blur'));
              field.blur();
              return 0;
            })()
        """)
        try await page.settle()
        try await page.settle()
        #expect(try await !page.shows(".excalidraw-wysiwyg"))
        #expect(try await page.rawShapes().map { $0["type"]?.stringValue } == ["rectangle", "text"])

        #expect(try await page.press("Backspace"))
        #expect(try await page.rawShapes().map { $0["type"]?.stringValue } == ["rectangle"])
    }

    /// Pressing Delete while hovering a wireframe component removes only that wireframe component
    /// and does not also delete a currently selected Draw shape.
    @Test func deleteOnHoveredWireframeDoesNotDeleteSelectedDrawShape() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 120, y: 150), to: CGPoint(x: 280, y: 270))
        try await drawComponent("card", from: CGPoint(x: 420, y: 150), to: CGPoint(x: 620, y: 270))

        try await putToolDown()
        // Select the Draw rectangle on its border, then hover the wireframe card and press Delete.
        try await page.click(CGPoint(x: 120, y: 210))
        try await page.hover(CGPoint(x: 520, y: 210))
        try await page.press("Delete")

        let remaining = try await page.rawShapes().compactMap { $0["type"]?.stringValue }
        #expect(remaining == ["rectangle"])
    }

    /// Draw strokes paint above wireframe components regardless of creation order, so clicking a
    /// Draw arrow drawn before a wireframe card hits the arrow rather than the card beneath it.
    @Test func drawArrowDrawnBeforeWireframeCardHitsAboveCard() async throws {
        try await page.draw("setTool('arrow')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 220, y: 210), to: CGPoint(x: 460, y: 210))
        try await drawComponent("card", from: CGPoint(x: 180, y: 140), to: CGPoint(x: 500, y: 280))

        try await putToolDown()
        try await page.click(CGPoint(x: 340, y: 210))
        try await page.press("Backspace")

        let remaining = try await page.rawShapes().compactMap { $0["type"]?.stringValue }
        #expect(remaining == ["card"])
    }

    /// An open context menu in no-tool mode keeps pointer events on the canvas even outside the
    /// underlying shape's bounds, and releases them once closed.
    @Test func contextMenuKeepsTakesPointerTrueInNoToolMode() async throws {
        try await drawComponent("card", from: CGPoint(x: 150, y: 150), to: CGPoint(x: 310, y: 240))
        try await putToolDown()
        let outside = CGPoint(x: 420, y: 260)
        #expect(try await !page.takesPointer(outside))

        _ = try await page.openContextMenu(at: CGPoint(x: 300, y: 230))
        #expect(try await page.takesPointer(outside))

        try await page.press("Escape")
        #expect(try await !page.takesPointer(outside))
    }

    /// Clicking inside a wireframe ellipse's bounding-box corner (outside the ellipse curve) hits a
    /// wireframe card behind it instead of the ellipse.
    @Test func ellipseCornerHitsUnderlyingCard() async throws {
        // Card overlaps the ellipse's top-left corner without enclosing it (so they are not parent/child).
        try await drawComponent("card", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 300, y: 300))
        try await drawComponent("ellipse", from: CGPoint(x: 160, y: 160), to: CGPoint(x: 360, y: 360))
        try await putToolDown()

        // (166, 166) is inside the ellipse's bounding rect (160..360) but outside the inscribed circle.
        try await page.hover(CGPoint(x: 166, y: 166))
        try await page.press("Delete")

        #expect(try await page.shapes().map(\.type) == ["ellipse"])
    }

    /// Dragging over the position of an occluded lower card's centre text moves the visible top card
    /// rather than detaching the hidden lower text.
    @Test func occludedWireframeTextIsNotDetachedThroughTopCard() async throws {
        try await drawComponent("card", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 400, y: 300))
        try await page.doubleClick(CGPoint(x: 250, y: 200))
        try await page.typeLabel("Hidden")
        try await page.press("Enter")

        try await drawComponent("card", from: CGPoint(x: 150, y: 140), to: CGPoint(x: 350, y: 260))
        try await putToolDown()

        try await page.drag(from: CGPoint(x: 250, y: 200), to: CGPoint(x: 310, y: 230), meta: true)
        let drawn = try await page.shapes()
        #expect(drawn.map(\.type) == ["card", "card"])
        #expect(drawn[0].text == "Hidden")
        #expect(drawn[1].rect == [210, 170, 200, 120])
    }

    /// Restoring and re-describing Draw text preserves its explicit fontSize and recovers a scaled
    /// size for legacy text shapes saved without `fontSize`.
    @Test func drawTextFontSizeSurvivesRestoreRoundTrip() async throws {
        try await restore("[{type: 'text', rect: [200, 200, 120, 44], text: 'Title', color: '#FF3B30', fontSize: 36}]")
        let round1 = try await page.rawShapes()
        #expect(round1.first?["fontSize"]?.doubleValue == 36)

        try await restore("[{type: 'text', rect: [200, 200, 120, 44], text: 'Legacy', color: '#FF3B30'}]")
        let legacy = try await page.rawShapes()
        let recovered = try #require(legacy.first?["fontSize"]?.doubleValue)
        #expect(recovered > 30)
    }

    /// Right-clicking a Draw stroke painted over a wireframe card and choosing Delete removes the
    /// Draw shape rather than the wireframe card underneath.
    @Test func contextMenuDeleteOnDrawStrokeOverWireframeDeletesDrawShape() async throws {
        try await page.draw("setTool('arrow')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 220, y: 210), to: CGPoint(x: 460, y: 210))
        try await drawComponent("card", from: CGPoint(x: 180, y: 140), to: CGPoint(x: 500, y: 280))

        try await putToolDown()
        let items = try await page.openContextMenu(at: CGPoint(x: 340, y: 210))
        #expect(items.contains("deleteSelectedElements"))
        try await page.click(on: "#tilde-context-menu [data-item=\"deleteSelectedElements\"]")

        let remaining = try await page.rawShapes().compactMap { $0["type"]?.stringValue }
        #expect(remaining == ["card"])
    }

    /// Pressing Delete while a wireframe card is selected and a separate Draw shape is hovered
    /// removes the hovered Draw shape instead of the retained wireframe card.
    @Test func deleteWhileHoveringDrawStrokeDoesNotDeleteSelectedWireframe() async throws {
        try await drawComponent("card", from: CGPoint(x: 100, y: 150), to: CGPoint(x: 260, y: 270))
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 420, y: 150), to: CGPoint(x: 580, y: 270))

        try await putToolDown()
        try await page.click(CGPoint(x: 180, y: 210))
        try await page.hover(CGPoint(x: 420, y: 210))
        try await page.press("Delete")

        let remaining = try await page.rawShapes().compactMap { $0["type"]?.stringValue }
        #expect(remaining == ["card"])
    }

    /// Restoring and re-describing a bent multi-point Draw arrow keeps all intermediate points.
    @Test func bentArrowRoundTripPreservesAllPoints() async throws {
        try await restore("[{type: 'arrow', from: [150, 200], to: [350, 200], points: [[150, 200], [250, 120], [350, 200]], color: '#FF3B30'}]")
        let round1 = try await page.rawShapes()
        let pts = try #require(round1.first?["points"]?.arrayValue)
        #expect(pts.count == 3)
        let mid = pts[1].doubles
        #expect(mid == [250, 120])
    }

    /// A higher wireframe card occluding long text that protrudes outside a narrow card's frame
    /// blocks detaching that occluded text when dragging on the higher card.
    @Test func occludedExtendedTextBeyondNarrowCardIsNotPicked() async throws {
        try await drawComponent("card", from: CGPoint(x: 100, y: 150), to: CGPoint(x: 150, y: 230))
        try await page.doubleClick(CGPoint(x: 125, y: 190))
        try await page.typeLabel("VeryLongProtrudingLabelText")
        try await page.press("Enter")

        // Second card does not overlap the narrow card's frame (x=100..150), only its protruding text (x~180..220).
        try await drawComponent("card", from: CGPoint(x: 170, y: 150), to: CGPoint(x: 310, y: 230))
        try await putToolDown()

        try await page.drag(from: CGPoint(x: 190, y: 190), to: CGPoint(x: 240, y: 220), meta: true)
        let drawn = try await page.shapes()
        #expect(drawn.map(\.type) == ["card", "card"])
        #expect(drawn[0].text == "VeryLongProtrudingLabelText")
        #expect(drawn[1].rect == [220, 180, 140, 80])
    }

    /// Restoring and re-describing Draw `diamond` and `line` shapes preserves them cleanly.
    @Test func diamondAndLineRoundTripThroughRestoreWireframe() async throws {
        try await restore("[{type: 'diamond', rect: [150, 150, 120, 80], color: '#FF3B30'}, {type: 'line', points: [[150, 280], [270, 320]], color: '#FF3B30'}]")
        let shapes = try await page.rawShapes()
        #expect(shapes.map { $0["type"]?.stringValue } == ["diamond", "line"])
        #expect(shapes[0]["rect"]?.doubles == [150, 150, 120, 80])
        #expect(shapes[1]["points"]?.arrayValue?.count == 2)
    }

    /// Editing an existing Draw text element in no-tool mode keeps `takesPointer` true while the
    /// editor is open, and clearing the text to empty records an undo entry so Cmd-Z restores it.
    @Test func editingExistingDrawTextToEmptyTakesPointerAndIsUndoable() async throws {
        try await restore("[{type: 'text', rect: [220, 200, 100, 28], text: 'Title', color: '#FF3B30', fontSize: 20}]")
        try await putToolDown()

        // Compute the restored text's real centre and deliver a native click + dblclick to open Excalidraw's text editor.
        let rect = try #require(try await page.rawShapes().first?["rect"]?.doubles)
        let center = CGPoint(x: rect[0] + rect[2] / 2, y: rect[1] + rect[3] / 2)
        try await page.click(center)
        try await page.run("""
            (() => {
              const target = document.elementFromPoint(\(center.x), \(center.y));
              target.dispatchEvent(new MouseEvent('dblclick', {
                clientX: \(center.x), clientY: \(center.y), bubbles: true, cancelable: true, detail: 2
              }));
              return 0;
            })()
        """)
        try await page.settle()
        #expect(try await page.shows(".excalidraw-wysiwyg"))
        // While editing Draw text in no-tool mode, pointer events stay on the canvas.
        #expect(try await page.takesPointer(center))

        try await page.run("""
            (() => {
              const field = document.querySelector('.excalidraw-wysiwyg');
              field.focus();
              field.value = '';
              field.dispatchEvent(new Event('input', { bubbles: true }));
              field.dispatchEvent(new FocusEvent('focusout', { bubbles: true }));
              field.dispatchEvent(new FocusEvent('blur'));
              field.blur();
              return 0;
            })()
        """)
        try await page.settle()
        try await page.settle()
        #expect(try await page.rawShapes().isEmpty)

        try await page.draw("undoCanvas()")
        let restored = try await page.rawShapes()
        #expect(restored.map { $0["text"]?.stringValue } == ["Title"])
    }

    /// A newer unrelated card stacks above an earlier nested child rather than losing to global
    /// nesting depth sorting.
    @Test func newerUnrelatedCardStacksAboveEarlierNestedChild() async throws {
        try await drawComponent("section", from: CGPoint(x: 100, y: 100), to: CGPoint(x: 400, y: 300))
        try await drawComponent("button", from: CGPoint(x: 150, y: 150), to: CGPoint(x: 260, y: 210))
        try await drawComponent("card", from: CGPoint(x: 180, y: 130), to: CGPoint(x: 460, y: 260))
        try await putToolDown()

        // (220, 180) overlaps both the earlier nested child button and the newer unrelated card.
        try await page.hover(CGPoint(x: 220, y: 180))
        try await page.press("Delete")

        #expect(try await page.shapes().map(\.type) == ["section", "button"])
    }

    /// Right-clicking a Draw stroke painted over a wireframe card and choosing Add comment opens
    /// a comment on that Draw stroke rather than the card underneath or submitting the whole group.
    @Test func contextMenuAddCommentOnDrawStrokeOverWireframeTargetsDrawShape() async throws {
        try await page.draw("setTool('arrow')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 220, y: 210), to: CGPoint(x: 460, y: 210))
        try await drawComponent("card", from: CGPoint(x: 180, y: 140), to: CGPoint(x: 500, y: 280))

        try await putToolDown()
        let items = try await page.openContextMenu(at: CGPoint(x: 340, y: 210))
        #expect(items.contains("addComment"))
        try await page.click(on: "#tilde-context-menu [data-item=\"addComment\"]")

        let rawMessage = try #require(page.messages.last { $0.hasPrefix("componentComment:") })
        let json = String(rawMessage.dropFirst("componentComment:".count))
        let payload = try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
        #expect(payload["chip"] as? String == "Arrow")
    }

    /// Arrow-key nudging of a selected Draw shape records a custom undo snapshot so Cmd-Z undoes
    /// the nudge instead of deleting the shape.
    @Test func arrowKeyNudgeOnDrawShapeIsUndoableWithoutDeletingShape() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 200, y: 180), to: CGPoint(x: 340, y: 280))
        try await putToolDown()
        try await page.click(CGPoint(x: 200, y: 230))
        let before = try #require(try await page.rawShapes().first?["rect"]?.doubles)

        // Dispatch ArrowRight on `.excalidraw` (matching a focused canvas) so both Tilde's
        // capture listener (`nudgeKey`) and Excalidraw's keydown handler receive it.
        try await page.run("""
            (() => {
              const container = document.querySelector('.excalidraw');
              container.focus();
              container.dispatchEvent(new KeyboardEvent('keydown', {
                key: 'ArrowRight', code: 'ArrowRight', shiftKey: true, bubbles: true, cancelable: true, composed: true
              }));
              return 0;
            })()
        """)
        try await page.settle()
        let nudged = try #require(try await page.rawShapes().first?["rect"]?.doubles)
        #expect(nudged[0] > before[0])

        try await page.draw("undoCanvas()")
        let afterUndo = try await page.rawShapes()
        #expect(afterUndo.count == 1)
        #expect(afterUndo.first?["rect"]?.doubles == before)
    }

    /// Undoing a move on a Draw shape while its comment box is open (`editShapes`) restores the
    /// shape's prior position and posts `"edited"` so the native comment box follows it.
    @Test func undoRestoresShapeEditedBesideOpenCommentAndPostsEdited() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 200, y: 180), to: CGPoint(x: 340, y: 280))
        let taken = try await page.takeShapes()
        let shape = try #require(taken.first)
        let id = shape.id
        let initialRect = shape.rect

        try await page.draw("editShapes(['\(id)'])")
        // Drag the border of the edited rectangle by (+60, +40).
        try await page.drag(from: CGPoint(x: 200, y: 230), to: CGPoint(x: 260, y: 270))
        let movedRect = (try await page.run("JSON.parse(window.tildeDraw.shapesOf(['\(id)']))[0].rect") as? [NSNumber] ?? []).map(\.doubleValue)
        #expect(movedRect.count == 4 && movedRect[0] > initialRect[0] + 20)

        let beforeMessages = page.messages.count
        try await page.draw("undoCanvas()")
        let restoredRect = (try await page.run("JSON.parse(window.tildeDraw.shapesOf(['\(id)']))[0].rect") as? [NSNumber] ?? []).map(\.doubleValue)
        #expect(restoredRect == initialRect)
        #expect(page.messages.dropFirst(beforeMessages).contains("edited"))
    }

    /// Taking new shapes while an Excalidraw text editor is open commits the text edit rather than
    /// returning an empty scene.
    @Test func takeNewShapesCommitsActiveTextEditorInsteadOfReturningEmpty() async throws {
        try await restore("[{type: 'text', rect: [220, 200, 100, 28], text: 'Title', color: '#FF3B30', fontSize: 20}]")
        try await putToolDown()

        let rect = try #require(try await page.rawShapes().first?["rect"]?.doubles)
        let center = CGPoint(x: rect[0] + rect[2] / 2, y: rect[1] + rect[3] / 2)
        try await page.click(center)
        try await page.run("""
            (() => {
              const target = document.elementFromPoint(\(center.x), \(center.y));
              target.dispatchEvent(new MouseEvent('dblclick', {
                clientX: \(center.x), clientY: \(center.y), bubbles: true, cancelable: true, detail: 2
              }));
              return 0;
            })()
        """)
        try await page.settle()
        #expect(try await page.shows(".excalidraw-wysiwyg"))

        let taken = try await page.takeShapes()
        #expect(taken.count == 1)
    }

    /// After submitting or removing a shape edited beside a comment box, Undo never resurrects
    /// that taken shape as a ghost element.
    @Test func undoAfterEndingCommentEditDoesNotResurrectTakenGhostShape() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 200, y: 180), to: CGPoint(x: 340, y: 280))
        let taken = try await page.takeShapes()
        let id = try #require(taken.first?.id)

        try await page.draw("editShapes(['\(id)'])")
        try await page.drag(from: CGPoint(x: 200, y: 230), to: CGPoint(x: 260, y: 270))
        try await page.draw("endEditing()")
        try await page.draw("remove(['\(id)'])")

        try await page.draw("undoCanvas()")
        let ghostCount = try await page.run("JSON.parse(window.tildeDraw.shapesOf(['\(id)'])).length") as? Int
        #expect(ghostCount == 0)
    }

    /// Visible wireframe text protruding outside a narrow component's frame still takes pointer
    /// events in no-tool mode instead of passing clicks through.
    @Test func exposedWireframeTextBeyondNarrowComponentTakesPointerInNoToolMode() async throws {
        try await drawComponent("card", from: CGPoint(x: 100, y: 150), to: CGPoint(x: 140, y: 220))
        try await page.doubleClick(CGPoint(x: 120, y: 185))
        try await page.typeLabel("WideLabelOutsideCard")
        try await page.press("Enter")
        try await putToolDown()

        // (165, 185) is outside the card's x=100..140 frame but over the protruding text label.
        #expect(try await page.takesPointer(CGPoint(x: 165, y: 185)))
    }

    /// Right-clicking a Draw shape in no-tool mode to open the context menu does not leave
    /// `noToolDragging` stuck true after closing the menu.
    @Test func rightClickContextMenuDoesNotLeaveNoToolDraggingStuck() async throws {
        try await page.draw("setTool('rectangle')")
        try await page.draw("setColor('#FF3B30')")
        try await page.drag(from: CGPoint(x: 200, y: 180), to: CGPoint(x: 340, y: 280))
        try await putToolDown()

        _ = try await page.openContextMenu(at: CGPoint(x: 200, y: 230))
        try await page.press("Escape")
        #expect(try await !page.takesPointer(CGPoint(x: 50, y: 50)))
    }

    /// Hovering a wireframe card inside a diagonal Draw arrow's empty bounding-box corner (away
    /// from the arrow stroke and handles) hovers the card rather than the arrow.
    @Test func diagonalArrowBboxCornerYieldsHoverToUnderlyingWireframeCard() async throws {
        try await drawComponent("card", from: CGPoint(x: 340, y: 120), to: CGPoint(x: 480, y: 220))
        try await page.draw("setTool('arrow')")
        try await page.draw("setColor('#FF3B30')")
        // Diagonal arrow from bottom-left (180, 340) to top-right (520, 100); top-left corner
        // (410, 170) is on the card and far from the diagonal stroke.
        try await page.drag(from: CGPoint(x: 180, y: 340), to: CGPoint(x: 520, y: 100))
        try await putToolDown()

        // Hover on the card away from the diagonal arrow line (stroke at x=410 is y ≈ 178; use (360, 140) where stroke y ≈ 213).
        try await page.hover(CGPoint(x: 360, y: 140))
        #expect(try await page.shows("#tilde-chip"))
        #expect(try await !page.shows("#tilde-draw-chip"))
    }

    private func restore(_ shapes: String) async throws {
        try await start(tool: "card")
        try await page.draw("restoreWireframe({shapes: \(shapes), origin: [0, 0]})")
    }

    /// x, y, width and height of an element of the page.
    private func box(of selector: String) async throws -> [Double] {
        let script = "(() => { const box = document.querySelector('\(selector)').getBoundingClientRect(); return [box.left, box.top, box.width, box.height]; })()"
        return (try await page.run(script) as? [NSNumber] ?? []).map(\.doubleValue)
    }

    /// The chip's left, top and width.
    private func chipBox() async throws -> [Double] {
        let box = try await box(of: "#tilde-chip")
        #expect(box.count == 4 && box[3] == 22)
        return Array(box.prefix(3))
    }

    private func chipWidth() async throws -> Double {
        try await box(of: "#tilde-chip")[2]
    }

    private func chipCentre() async throws -> CGPoint {
        let box = try await box(of: "#tilde-chip")
        return CGPoint(x: box[0] + box[2] / 2, y: box[1] + box[3] / 2)
    }

    /// Each border toggle in the style menu, and whether it is checked.
    private func checked() async throws -> [String: Bool] {
        let script = "JSON.stringify(Object.fromEntries([...document.querySelectorAll('#tilde-kinds [role=menuitemcheckbox]')].map((row) => [row.getAttribute('aria-label'), row.getAttribute('aria-checked') === 'true'])))"
        let text = try await page.run(script) as? String ?? "{}"
        return (try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Bool]) ?? [:]
    }

    /// The handles of a component: the chip above it, the square at each corner, and the grip.
    private static let chip = "#tilde-chip"
    private static let resizer = "[data-corner=\"se\"]"
}
