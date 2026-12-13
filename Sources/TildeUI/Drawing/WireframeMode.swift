import AppKit
import TildeCore

/// Wireframe mode: skeletons of components drawn over the screen in the drawing canvas, each
/// with an optional label, sent together as one note with the screen under them. The flow says
/// when the mode is on; this has its tool, the window that its components are on, the lines
/// they snap to, and the note that Done makes of them.
@MainActor
final class WireframeMode: ObservableObject {
    /// The tool that draws. Nil after Esc put it down: nothing draws, and the components can
    /// still be selected, moved, resized, copied and changed.
    @Published private(set) var tool: String?
    /// The window that the session is limited to.
    var scope: () -> ElementPicker.WindowInfo? = { nil }
    /// Done's pictures are being made.
    private(set) var isTaking = false
    /// The wireframe bar: its tools, or the controls of the look in their place.
    @Published var bar = WireframeBar()

    private let canvas: DrawingPanel
    private let picker: ElementPicker
    /// Where the tool chosen last is kept, for the next start of the mode.
    private let defaults: UserDefaults
    private let browser: BrowserController
    /// The window of the first press: the components keep their place on it when it moves.
    private var window: ElementPicker.WindowInfo?
    private let follower = ScopeFollower()
    /// The note of the components on the canvas: one shown again, or the draft that their first
    /// change made. Done updates it instead of making a new one.
    var shownNote: Draft.ID? {
        didSet {
            onShownNote(shownNote)
        }
    }
    var onShownNote: (Draft.ID?) -> Void = { _ in }
    /// The lookup under way of the lines under the pointer.
    private var snaps: Task<Void, Never>?
    /// The newest point that came during the lookup, to look up next.
    private var nextPoint: CGPoint?
    /// The lines that the canvas has, so the same ones are not sent again at pointer rate.
    private var sentSnaps: Snaps?
    /// The pictures of an area of the screen as it is with the wireframe on it, and as it is
    /// under it.
    var pictures: (CGRect) async -> Captures
    /// Reads the components that no note has taken, as `DrawingPanel.newShapes` does.
    var newShapes: (@escaping (DrawingPanel.Drawing?) -> Void) -> Void

    private struct Snaps: Equatable {
        let lines: WireframeLayout.Lines
        let window: CGRect?
        let screen: CGRect?
    }

    /// Card and Circle stand in for any component not in the list. Text draws no component:
    /// its click types text on a component, or free text elsewhere.
    nonisolated static let tools = [
        (tool: "section", symbol: "rectangle.split.3x1", key: "s", help: "Section"),
        (tool: "card", symbol: "square.text.square", key: "c", help: "Card / Rectangle"),
        (tool: "ellipse", symbol: "circle", key: "o", help: "Circle"),
        (tool: "button", symbol: "capsule", key: "b", help: "Button"),
        (tool: "table", symbol: "tablecells", key: "g", help: "Table"),
        (tool: "list", symbol: "list.bullet.rectangle", key: "l", help: "List"),
        (tool: "dropdown", symbol: "chevron.down.square", key: "d", help: "Dropdown"),
        (tool: "text", symbol: "textformat", key: "t", help: "Text"),
    ]
    /// Other keys of the tools: Rectangle's R chooses Card, which is the same tool.
    nonisolated static let otherKeys = ["r": "card"]
    /// The tool of the first start, before one was chosen.
    nonisolated static let firstTool = "card"
    /// The chip of a wireframe's note.
    nonisolated static let chip = "Wireframe"

    init(canvas: DrawingPanel, picker: ElementPicker, browser: BrowserController, defaults: UserDefaults) {
        self.canvas = canvas
        self.picker = picker
        self.browser = browser
        self.defaults = defaults
        pictures = { [canvas, browser] area in
            let canvasWindows = Set(canvas.windowNumbers.map { CGWindowID($0) })
            let page = Set(browser.windowNumber.map { [CGWindowID($0)] } ?? [])
            return await NoteCaptures.ofWireframe(area: area, canvas: canvasWindows, page: page)
        }
        newShapes = { [canvas] done in canvas.newShapes(done) }
        tool = lastTool
        // The blurred screen under the components shows Tilde's browser, as Done's pictures do.
        canvas.underKeeps = { [weak browser] in Set(browser?.windowNumber.map { [CGWindowID($0)] } ?? []) }
    }

    // MARK: - The mode and its tool

    /// The tool chosen last, in this session or an earlier one.
    private var lastTool: String {
        defaults.string(forKey: "WireframeTool").flatMap { saved in Self.tools.first { $0.tool == saved }?.tool } ?? Self.firstTool
    }

    /// The canvas goes to wireframe mode, with the tool chosen last and no window.
    func start() {
        reset()
        tool = lastTool
        sendTool()
    }

    /// The canvas leaves wireframe mode: the components that Done did not take go.
    func end() {
        reset()
        _ = bar.handle(.modeEnded)
        canvas.setWireframe("null")
    }

    func setTool(_ tool: String) {
        self.tool = tool
        defaults.set(tool, forKey: "WireframeTool")
        sendTool()
    }

    func putToolDown() {
        tool = nil
        sendTool()
    }

    /// Applies a change from the bar to the look at once: the canvas and Settings follow the
    /// defaults.
    func change(_ change: WireframeLook.Change) {
        var look = WireframeLook.saved(in: defaults)
        look.apply(change)
        switch change {
        case .style:
            defaults.set(look.style.rawValue, forKey: WireframeLook.Key.style)
        case .colours:
            defaults.set(look.colours.rawValue, forKey: WireframeLook.Key.colours)
        case .strength(let strength, _):
            defaults.set(look[strength], forKey: strength.key)
        }
    }

    private func reset() {
        follower.stop()
        window = nil
        shownNote = nil
        snaps?.cancel()
        snaps = nil
        nextPoint = nil
        sentSnaps = nil
    }

    private struct WireframeConfig: Encodable {
        let tool: String
        let icons: [String: String]
    }

    private func sendTool() {
        canvas.setWireframe(DrawingPanel.json(WireframeConfig(tool: tool ?? "", icons: Self.icons)))
    }

    /// Each tool's symbol as a white PNG, for the kind menu in a component's chip, so that it
    /// shows the same icons as the bar.
    private static let icons: [String: String] = Dictionary(uniqueKeysWithValues: tools.compactMap { entry in
        let configuration = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular).applying(.init(paletteColors: [.white]))
        guard let image = NSImage(systemSymbolName: entry.symbol, accessibilityDescription: nil)?.withSymbolConfiguration(configuration),
              let bitmap = NSBitmapImageRep(
                  bitmapDataPlanes: nil, pixelsWide: Int(image.size.width * 2), pixelsHigh: Int(image.size.height * 2), bitsPerSample: 8,
                  samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
              )
        else {
            return nil
        }
        bitmap.size = image.size
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        image.draw(in: NSRect(origin: .zero, size: image.size))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            return nil
        }
        return (entry.tool, "data:image/png;base64,\(png.base64EncodedString())")
    })

    // MARK: - The window

    /// A press on the canvas: the first one chooses the wireframe's window, which the
    /// components then follow while it moves, until the mode ends.
    func pressed(at point: CGPoint) {
        guard window == nil, let pressed = picker.window(at: point, in: scope()) else {
            return
        }
        follow(pressed)
    }

    /// The window list was read: also for windows that send no move notifications.
    func windowsRead() {
        checkWindow(frame: follower.frame)
    }

    private func follow(_ window: ElementPicker.WindowInfo) {
        self.window = window
        canvas.setWireframeWindow(window.frame)
        follower.onCheck = { [weak self] frame in self?.checkWindow(frame: frame) }
        follower.start(window, page: nil)
    }

    /// Takes the window's new frame. `frame`: its frame as the window itself reported it,
    /// which can be ahead of the window list. A window that is gone leaves the components
    /// where they are.
    private func checkWindow(frame: CGRect? = nil) {
        guard let window else {
            return
        }
        let current: ElementPicker.WindowInfo
        if let frame {
            guard frame != window.frame else {
                return
            }
            current = ElementPicker.WindowInfo(number: window.number, pid: window.pid, app: window.app, title: window.title, frame: frame)
        } else if let found = picker.windows.windows.first(where: { $0.number == window.number }) ?? picker.currentWindow(number: window.number) {
            current = found
            guard current.frame != window.frame else {
                return
            }
        } else {
            return
        }
        self.window = current
        // The canvas drops the lines it has: they were where the window was.
        sentSnaps = nil
        canvas.setWireframeWindow(current.frame)
    }

    // MARK: - Snapping

    /// The pointer moved on the canvas: finds the lines under it to snap to, from
    /// Accessibility, or in Tilde's own windows the element that the page reports. One lookup
    /// runs at a time; of the points that come meanwhile, the newest is looked up next, so the
    /// lines are those where the pointer stopped.
    func pointerMoved(to point: CGPoint) {
        guard snaps == nil else {
            nextPoint = point
            return
        }
        let scope = scope()
        let window = window ?? scope ?? picker.window(at: point)
        let screen = NSScreen.screens.first { $0.frame.flipped.contains(point) }?.frame.flipped
        let isOwn = window?.number == browser.windowNumber || window?.pid == ProcessInfo.processInfo.processIdentifier
        snaps = Task {
            var lines = WireframeLayout.Lines()
            if isOwn {
                if let picked = await picker.pick(at: point, isMoving: true, in: scope) {
                    lines.rects = [picked.frame]
                }
            } else if let pid = window?.pid, AXIsProcessTrusted() {
                lines = await Task.detached(priority: .userInitiated) { WireframeLayout.lines(at: point, pid: pid) }.value
            }
            // The mode ended meanwhile.
            if Task.isCancelled {
                return
            }
            snaps = nil
            let found = Snaps(lines: lines, window: window?.frame, screen: screen)
            if found != sentSnaps {
                sentSnaps = found
                canvas.setSnapTargets(rects: lines.rects, containers: lines.containers, window: window?.frame, screen: screen)
            }
            if let next = nextPoint {
                nextPoint = nil
                pointerMoved(to: next)
            }
        }
    }

    // MARK: - The note

    /// What Done makes of the components.
    struct Taken {
        let note: NewNote
        /// The note whose components were shown again, which this one replaces.
        let replaces: Draft.ID?
    }

    /// Takes the components off the canvas's list of new shapes, as one note with the screen
    /// as it is with the wireframe on it and as it is under it. Nil when nothing was drawn.
    func take(replacing replaces: Draft.ID? = nil) async -> Taken? {
        let targetNote = replaces ?? shownNote
        isTaking = true
        defer {
            isTaking = false
        }
        guard let drawn = await canvas.takeNewShapes(), !drawn.ids.isEmpty else {
            return nil
        }
        // The pictures show the wireframe without the handles of a selected component.
        canvas.deselect()
        try? await Task.sleep(for: .milliseconds(100))

        let chosen = window.flatMap { picker.currentWindow(number: $0.number) }
        let place = place(of: drawn.bounds, chosen: chosen, scope: scope())

        let captures = await pictures(place.area)
        let note = Self.note(of: drawn, chosen: chosen, place: place, captures: captures, ids: drawn.ids)
        return Taken(note: note, replaces: targetNote)
    }

    /// The components as they are, as a note; nil when there are none. The page gets the calls
    /// at once, so `end()` right after loses nothing. `taking`: the mode ends, so the note has
    /// the pictures of the components, which leave the canvas's list of new shapes and lose
    /// their handles; they stay on the canvas for the pictures, until the note's `drawingIDs`
    /// go. Else the note has no pictures: to make them takes the processor from the canvas,
    /// while the user moves the components or their window.
    func readDraft(taking: Bool = false, _ done: @escaping (NewNote?) -> Void) {
        let chosen = window.flatMap { picker.currentWindow(number: $0.number) }
        let scope = scope()
        newShapes { [weak self] drawn in
            guard let self, let drawn else {
                done(nil)
                return
            }
            let place = place(of: drawn.bounds, chosen: chosen, scope: scope)
            guard taking else {
                done(Self.note(of: drawn, chosen: chosen, place: place, captures: nil, ids: []))
                return
            }
            Task {
                // The canvas has to paint without the handles first.
                try? await Task.sleep(for: .milliseconds(100))
                let captures = await self.pictures(place.area)
                done(Self.note(of: drawn, chosen: chosen, place: place, captures: captures, ids: drawn.ids))
            }
        }
        if taking {
            canvas.holdNewShapes()
        }
    }

    /// The wireframe's window; else the window when the wireframe is in it, else the whole
    /// screen. `window`: the window the note belongs to.
    private func place(of bounds: CGRect, chosen: ElementPicker.WindowInfo?, scope: ElementPicker.WindowInfo?) -> (window: ElementPicker.WindowInfo?, area: CGRect) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let window = chosen ?? scope ?? picker.window(at: center)
        let screen = NSScreen.screens.first { $0.frame.flipped.contains(center) }?.frame.flipped ?? bounds
        let inside = window.map(\.frame).flatMap { NoteCaptures.isMostlyInside(bounds, $0) ? $0 : nil }
        return (window, chosen?.frame ?? inside ?? screen)
    }

    private static func note(
        of drawn: DrawingPanel.Drawing, chosen: ElementPicker.WindowInfo?, place: (window: ElementPicker.WindowInfo?, area: CGRect), captures: Captures?, ids: [String]
    ) -> NewNote {
        let bounds = drawn.bounds
        let target = Target.drawing(shapes: report(of: drawn.shapes, origin: place.area.origin, isOnWindow: chosen != nil))
        return NewNote(
            target: target, frame: bounds, marker: CGPoint(x: bounds.maxX, y: bounds.minY), chip: chip, window: place.window,
            captures: captures, drawingIDs: ids
        )
    }

    /// The components for the report: relative to `origin`, the top left of their window or
    /// of the screen, with what the pictures show.
    nonisolated static func report(of shapes: [JSONObject], origin: CGPoint, isOnWindow: Bool) -> String {
        let relative = shapes.map { shape -> JSONObject in
            var moved = DrawingShapes.moved(shape, by: CGVector(dx: -origin.x, dy: -origin.y))
            moved["id"] = nil
            return moved
        }
        let payload = DrawingShapes.ReportPayload(
            origin: [origin.x, origin.y],
            shapes: relative,
            wireframe: "A wireframe of the change: the image shows it drawn over the screen, the context image the screen under it. A component's comment, where it has one, is what the user said about it.",
            originIs: isOnWindow ? "window" : "screen"
        )
        return DrawingPanel.json(payload)
    }

    /// A wireframe note's components, as its report has them.
    struct Saved {
        let shapes: [JSONObject]
        /// The top left of the window or the screen that the components are from.
        let origin: CGPoint
        let isOnWindow: Bool

        /// Nil when the note is not of a wireframe.
        init?(_ draft: Draft) {
            guard case .drawing(let json) = draft.annotation.target,
                  let report = try? JSONDecoder().decode(DrawingShapes.ReportPayload.self, from: Data(json.utf8)),
                  report.wireframe != nil,
                  report.origin.count == 2
            else {
                return nil
            }
            shapes = report.shapes
            origin = CGPoint(x: report.origin[0], y: report.origin[1])
            isOnWindow = report.originIs == "window"
        }
    }

    /// Shows a note's components again, on its window where they were on one, to edit them:
    /// Done then replaces that note.
    func show(_ saved: Saved, of draft: Draft) {
        shownNote = draft.id
        // Components on a window are from its top left, which may have moved since.
        var window: ElementPicker.WindowInfo?
        if saved.isOnWindow {
            window = draft.sourceWindow.flatMap { picker.currentWindow(number: $0) }
        }
        canvas.restoreWireframe(shapes: saved.shapes, origin: window?.frame.origin ?? saved.origin)
        if let window {
            follow(window)
        }
    }
}

/// The wireframe bar's two groups, which take the same place: the tools, or the controls of
/// the look (the style and colours menus and the Adjust popover). The palette button switches
/// them; Done stays.
struct WireframeBar: Equatable, Codable {
    /// The controls of the look are in the place of the tools.
    var isStyling = false
    /// The Adjust popover is open, under its button.
    var isAdjusting = false

    enum Event: String, Codable {
        case palette
        /// The Adjust button.
        case adjust
        case escape
        /// A press on the canvas.
        case canvasPress
        /// Wireframe mode ended, such as after Done: the next start shows the tools.
        case modeEnded
    }

    /// True when the bar took the event, which then does nothing more: Esc and a press on
    /// the canvas close the popover first, then the controls of the look.
    mutating func handle(_ event: Event) -> Bool {
        switch event {
        case .palette:
            isStyling.toggle()
            isAdjusting = false
            return true
        case .adjust:
            isAdjusting = isStyling && !isAdjusting
            return true
        case .escape, .canvasPress:
            if isAdjusting {
                isAdjusting = false
                return true
            }
            if isStyling {
                isStyling = false
                return true
            }
            return false
        case .modeEnded:
            self = WireframeBar()
            return false
        }
    }
}

extension Draft {
    var isWireframe: Bool {
        chip == WireframeMode.chip
    }

    /// The note with its wireframe drawn again: the new components and their pictures, and
    /// the comment it had.
    func redrawn(as note: NewNote) -> Draft {
        let captures = note.captures ?? Captures(image: annotation.image, contextImage: annotation.contextImage)
        let annotation = Annotation(
            id: id, comment: annotation.comment, target: note.target, frame: note.frame, image: captures.image, contextImage: captures.contextImage
        )
        var fingerprint = fingerprint
        if let window = note.window {
            let frame = note.frame
            fingerprint = Task { await NoteFingerprint.capture(window: CGWindowID(window.number), area: frame) }
        }
        return Draft(
            annotation: annotation, marker: note.marker, chip: chip, capture: Task { captures }, anchor: anchor,
            sourceWindow: note.window?.number ?? sourceWindow, fingerprint: fingerprint, page: page, sourcePID: note.window?.pid ?? sourcePID,
            pictureArea: pictureArea
        )
    }
}
