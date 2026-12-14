@testable import TildeUI
import AppKit
import Testing

/// The construction look of wireframe components on the drawing canvas's page: dashed edges and
/// corner ticks, fill and fade, the label tag, kind colours, and the shapes that Tilde blurs the
/// screen under.
@MainActor
@Suite(.tags(.webKit), .webKitRuns)
struct WireframeLookTests {
    let page: CanvasPage

    init() async throws {
        page = CanvasPage()
        try await page.load()
    }

    /// Components as a note's report has them, from the top left of the page.
    private func restore(_ shapes: String) async throws {
        try await page.draw("restoreWireframe({shapes: \(shapes), origin: [0, 0]})")
    }

    /// How many elements of the look match a CSS selector.
    private func count(_ selector: String) async throws -> Int {
        try await page.run("document.querySelectorAll('#tilde-look \(selector)').length") as? Int ?? -1
    }

    /// The shapes in the page's last message to blur under.
    private func under() throws -> String? {
        page.messages.last { $0.hasPrefix("under:") }.map { String($0.dropFirst("under:".count)) }
    }

    /// The texts of the look, joined with commas.
    private func texts() async throws -> String? {
        try await page.run("[...document.querySelectorAll('#tilde-look text')].map((text) => text.textContent).join()") as? String
    }

    /// Wireframe components render in the default construction style: dashed borders and corner ticks.
    @Test func componentsRenderInConstructionStyle() async throws {
        try await page.draw("setTool('wireframe', 'card')")
        try await page.drag(from: CGPoint(x: 200, y: 150), to: CGPoint(x: 440, y: 270))
        #expect(try await count(##"[stroke-dasharray="5 4"]"##) == 1)
        #expect(try await count(##"path[stroke-width="1.5"]"##) == 4)
    }

    /// Default fill (0.06) and fade (0.58) apply to each component.
    @Test func defaultFillAndFadeApplyToEachComponent() async throws {
        try await restore("[{type: 'card', rect: [100, 100, 200, 80]}, {type: 'button', rect: [400, 100, 100, 40]}]")
        #expect(try await count(##"rect[fill="#2F7BF6"][fill-opacity="0.06"]"##) == 1)
        #expect(try await count(##"rect[fill="#E0660F"][fill-opacity="0.06"]"##) == 1)
        #expect(try await count(##"rect[fill="#FFFFFF"][fill-opacity="0.58"]"##) == 2)
    }

    /// The page tells Tilde the shapes to blur the screen under: each component with a fill,
    /// where it is now. An outline has no fill; a circle is an ellipse.
    @Test func theBlurFollowsTheComponentsWithAFill() async throws {
        try await page.draw("setTool('wireframe', 'card')")
        try await restore("[{type: 'card', rect: [10, 10, 100, 50]}, {type: 'rectangle', rect: [200, 10, 100, 50], filled: false}, {type: 'ellipse', rect: [400, 10, 60, 60], filled: true}]")
        #expect(try under() == "[[10,10,100,50,0],[400,10,60,60,1]]")
        // An outline has no white under it either.
        #expect(try await count(##"rect[fill="#FFFFFF"]"##) == 1)

        try await page.draw("setNoTool()")
        try await page.drag(from: CGPoint(x: 60, y: 45), to: CGPoint(x: 60, y: 145))
        #expect(try under() == "[[10,110,100,50,0],[400,10,60,60,1]]")

        try await page.draw("clear()")
        #expect(try under() == "[]")
    }

    /// The label is a tag on the component's top left edge, or inside it at the top of the
    /// screen; a click on the tag types it in place, on the tag.
    @Test func theLabelIsATagAtTheTopLeft() async throws {
        try await page.draw("setTool('wireframe', 'card')")
        try await restore("[{type: 'card', rect: [200, 150, 240, 120], label: 'Plan'}, {type: 'list', rect: [500, 5, 100, 200], label: 'Tags'}]")
        #expect(try await texts() == "Plan,Tags")
        #expect(try await count(##"rect[x="200"][y="124"][width="38"][height="22"]"##) == 1)
        #expect(try await count(##"rect[x="500"][y="9"]"##) == 1)

        try await page.click(CGPoint(x: 210, y: 135))
        #expect(try await page.shows("#tilde-label"))
        #expect(try await page.run("[getComputedStyle(document.getElementById('tilde-label')).left, getComputedStyle(document.getElementById('tilde-label')).top].join()") as? String == "200px,124px")
        // While it is typed, the tag shows only in the field.
        #expect(try await count("text") == 1)
    }

    /// While a component is drawn, it shows in the look of its tool, as it will be.
    @Test func theComponentBeingDrawnShowsAsItWillBe() async throws {
        try await page.draw("setTool('wireframe', 'list')")
        try await page.run("fire('pointermove', 200, 150); window.pressed = fire('pointerdown', 200, 150); fire('pointermove', 300, 270, {isPressed: true, target: window.pressed}); 0")
        try await page.settle()
        // The lines between its rows, and no content.
        #expect(try await count(##"line[stroke="#0E9384"]"##) >= 2)
        #expect(try await count(##"rect[height="6"]"##) == 0)
        // Construction's dashed border.
        #expect(try await count(##"rect[fill="none"][stroke-dasharray="5 4"]"##) == 1)

        try await page.run("fire('pointerup', 300, 270, {target: window.pressed}); 0")
        try await page.settle()
        #expect(try await page.shapes().map(\.type) == ["list"])
        #expect(try await count(##"line[stroke="#0E9384"]"##) >= 2)
    }

    /// No component shows content, which is not known: a card, a section, a rectangle and a
    /// circle each have one darker block a padding in (less in a small one), a dropdown one in
    /// its value's place. A table, a list and a button keep only the lines and the fill of
    /// their kind. An outline has no block.
    @Test func eachComponentHasOneInnerBlockInPlaceOfContent() async throws {
        try await restore(
            "[{type: 'card', rect: [100, 100, 240, 120]}, {type: 'card', rect: [400, 100, 60, 30]}, {type: 'dropdown', rect: [500, 100, 160, 30]}, "
                + "{type: 'ellipse', rect: [700, 100, 100, 80], filled: true}, {type: 'rectangle', rect: [850, 100, 100, 80], filled: false}, "
                + "{type: 'table', rect: [100, 300, 240, 120]}, {type: 'list', rect: [400, 300, 100, 120]}, {type: 'button', rect: [550, 300, 80, 30]}]"
        )
        let block = ##"[fill="#1D5BD8"][fill-opacity="0.036"]"##
        let orangeBlock = ##"[fill="#B34E08"][fill-opacity="0.036"]"##
        #expect(try await count(block) == 3)
        #expect(try await count(orangeBlock) == 1)
        #expect(try await count(##"rect[x="112"][y="112"][width="216"][height="96"]"## + block) == 1)
        // 30 high: a padding of 6.
        #expect(try await count(##"rect[x="406"][y="106"][width="48"][height="18"]"## + block) == 1)
        #expect(try await count(##"rect[x="506"][y="106"][width="114"][height="18"]"## + orangeBlock) == 1)
        #expect(try await count("ellipse" + block) == 1)
        #expect(try await count(##"rect[height="6"]"##) == 0)
    }

    /// Every component has a tag, also with no label: then it says "Add label" in faded text.
    /// The pointer over the component or its tag only darkens it: its size stays.
    @Test func anEmptyTagSaysAddLabelAndKeepsItsSize() async throws {
        try await page.draw("setTool('wireframe', 'card')")
        try await restore("[{type: 'card', rect: [200, 150, 240, 120]}]")
        let emptyTag = ##"rect[x="200"][y="124"][width="73"][height="22"][fill="#2F7BF6"]"##
        #expect(try await count(emptyTag) == 1)
        #expect(try await texts() == "Add label")

        try await page.hover(CGPoint(x: 320, y: 210))
        #expect(try await count(##"rect[x="200"][y="124"][width="73"][height="22"][fill="#1D5BD8"]"##) == 1)
        #expect(try await texts() == "Add label")
        try await page.hover(CGPoint(x: 260, y: 135))
        #expect(try await texts() == "Add label")

        try await page.hover(CGPoint(x: 800, y: 600))
        try await Task.sleep(for: .milliseconds(260))
        #expect(try await count(emptyTag) == 1)
    }

    /// Done takes the components for the agent's pictures: an empty tag goes, a label stays.
    @Test func doneLeavesNoEmptyTagInThePictures() async throws {
        try await page.draw("setTool('wireframe', 'card')")
        try await restore("[{type: 'card', rect: [200, 150, 240, 120]}, {type: 'card', rect: [600, 150, 240, 120], label: 'Plan'}]")
        #expect(try await count(##"rect[height="22"]"##) == 2)

        _ = try await page.takeShapes()
        #expect(try await count(##"rect[height="22"]"##) == 1)
        #expect(try await texts() == "Plan")
    }

    /// A click on a tag types the label in place, on the tag, which grows with the text. Return
    /// or a click elsewhere keeps it; Esc keeps the label as it was.
    @Test func aClickOnTheTagEditsTheLabel() async throws {
        try await page.draw("setTool('wireframe', 'card')")
        try await restore("[{type: 'card', rect: [200, 150, 240, 120]}]")
        try await page.click(CGPoint(x: 210, y: 135))
        #expect(try await page.shows("#tilde-label"))
        let place = "[getComputedStyle(document.getElementById('tilde-label')).left, getComputedStyle(document.getElementById('tilde-label')).top].join()"
        #expect(try await page.run(place) as? String == "200px,124px")
        try await page.typeLabel("The")
        let fitsShort = "(() => { const f = document.getElementById('tilde-label'); return f.scrollLeft === 0 && f.scrollWidth <= f.clientWidth; })()"
        #expect(try await page.run(fitsShort) as? Bool == true)
        try await page.typeLabel("Pricing plans")
        let fitsLong = "(() => { const f = document.getElementById('tilde-label'); return f.scrollLeft === 0 && f.scrollWidth <= f.clientWidth && parseFloat(f.style.width) >= 101; })()"
        #expect(try await page.run(fitsLong) as? Bool == true)
        try await page.press("Enter")
        #expect(try await page.shapes().map(\.label) == ["Pricing plans"])
        #expect(try await page.shapes().map(\.rect) == [[200, 150, 240, 120]])

        try await page.click(CGPoint(x: 210, y: 135))
        try await page.typeLabel("Plans")
        try await page.press("Escape")
        #expect(try await page.shapes().map(\.label) == ["Pricing plans"])

        try await page.click(CGPoint(x: 210, y: 135))
        try await page.typeLabel("Plans")
        try await page.click(CGPoint(x: 800, y: 600))
        #expect(try await page.shapes().map(\.label) == ["Plans"])
        #expect(try await texts() == "Plans")
    }

    /// The Wireframe tool draws with no colour of Excalidraw's own; Draw tools after it draw in
    /// Draw's colour again.
    @Test func drawKeepsItsColourAfterWireframeTool() async throws {
        try await page.draw("setColor('#FF3B30')")
        try await page.draw("setTool('wireframe', 'card')")
        try await page.draw("setTool('arrow')")
        try await page.drag(from: CGPoint(x: 100, y: 100), to: CGPoint(x: 300, y: 200))
        let shapes = try await page.rawShapes()
        #expect(shapes.map { $0["color"]?.stringValue } == ["#FF3B30"])
    }

    /// Each group of kinds has its colour on its border, lines, fill, tag, and the label field:
    /// blue for a card, teal for a table and a list, orange for a button and a dropdown.
    @Test func coloursFollowTheKind() async throws {
        let all = "borders: ['top', 'right', 'bottom', 'left']"
        try await restore(
            "[{type: 'card', rect: [10, 30, 100, 60], \(all)}, {type: 'table', rect: [150, 30, 100, 60], \(all)}, {type: 'list', rect: [300, 30, 100, 60], \(all)}, "
                + "{type: 'button', rect: [450, 30, 100, 40], label: 'Buy', \(all)}, {type: 'dropdown', rect: [600, 30, 120, 30], \(all)}]"
        )
        func borders(_ colour: String) async throws -> Int {
            try await count(##"rect[fill="none"][stroke="\##(colour)"]"##)
        }
        func tags(_ colour: String) async throws -> Int {
            try await count(##"rect[height="22"][fill="\##(colour)"]"##)
        }
        #expect(try await borders("#2F7BF6") == 1)
        #expect(try await borders("#0E9384") == 2)
        #expect(try await borders("#E0660F") == 2)
        #expect(try await tags("#0E9384") == 2)
        #expect(try await tags("#E0660F") == 2)
        #expect(try await count(##"line[stroke="#0E9384"]"##) == 3)

        try await page.draw("setTool('wireframe', 'card')")
        try await page.click(CGPoint(x: 470, y: 14))
        #expect(try await page.shows("#tilde-label"))
        #expect(try await page.run("getComputedStyle(document.getElementById('tilde-label')).backgroundColor") as? String == "rgb(224, 102, 15)")
    }

    /// A part inside another component has a white gap round its border; one on its own has none,
    /// and a part moved out of the other loses its gap.
    @Test func aPartHasAWhiteGapRoundItsBorder() async throws {
        let all = "borders: ['top', 'right', 'bottom', 'left']"
        try await restore("[{type: 'section', rect: [100, 100, 400, 300], \(all)}, {type: 'button', rect: [150, 150, 100, 40], \(all)}]")
        let gap = ##"[stroke="#FFFFFF"][stroke-width="2.5"]"##
        #expect(try await count("rect" + gap) == 1)
        // Just outside the button's border, which is 1.4 wide.
        #expect(try await page.run("document.querySelector('#tilde-look rect[stroke=\"#FFFFFF\"]').getAttribute('x')") as? String == "148.05")

        try await page.draw("setNoTool()")
        try await page.drag(from: CGPoint(x: 200, y: 175), to: CGPoint(x: 650, y: 175))
        try await page.settle()
        #expect(try await count(gap) == 0)
    }
}
