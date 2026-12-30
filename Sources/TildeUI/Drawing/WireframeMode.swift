import AppKit
import TildeCore

/// Wireframe support inside Draw mode: tracks the window components sit on, finds layout
/// snap lines under the pointer, builds combined wireframe+drawing notes with clean background
/// captures, and restores saved wireframe notes back onto the canvas for editing.
@MainActor
final class WireframeMode {
    /// State of a saved drawing note restored onto the canvas for in-place editing.
    enum EditingNote: Equatable {
        case none
        case loading(Draft.ID)
        case loaded(Draft.ID)

        var id: Draft.ID? {
            switch self {
            case .none: nil
            case .loading(let id), .loaded(let id): id
            }
        }

        var isLoaded: Bool {
            if case .loaded = self { return true }
            return false
        }
    }

    /// The window that the session is limited to.
    var scope: () -> ElementPicker.WindowInfo? = { nil }
    /// The saved drawing note currently restored onto the canvas, and whether its shapes have loaded.
    var editingNote: EditingNote = .none {
        didSet {
            if editingNote.id != oldValue.id {
                onShownNote(editingNote.id)
            }
        }
    }
    /// The note whose components are currently restored on the canvas; saving updates it in place.
    var shownNote: Draft.ID? { editingNote.id }
    var onShownNote: (Draft.ID?) -> Void = { _ in }
    /// The pictures of an area of the screen as it is with the canvas on it, and as it is under it.
    var pictures: (CGRect) async -> Captures

    private let canvas: DrawingPanel
    private let picker: ElementPicker
    private let browser: BrowserController
    /// The window of the first wireframe press: components keep their place on it when it moves.
    private var window: ElementPicker.WindowInfo?
    var trackedWindow: ElementPicker.WindowInfo? { window }
    private let follower = ScopeFollower()
    private var snaps: Task<Void, Never>?
    private var nextPoint: CGPoint?
    private var sentSnaps: Snaps?

    private struct Snaps: Equatable {
        let lines: WireframeLayout.Lines
        let window: CGRect?
        let screen: CGRect?
    }

    /// Wireframe component kinds shown in a component chip's kind picker.
    nonisolated static let kinds = [
        (kind: "section", symbol: "rectangle.split.3x1", name: "Section"),
        (kind: "card", symbol: "square.text.square", name: "Card"),
        (kind: "ellipse", symbol: "circle", name: "Circle"),
        (kind: "button", symbol: "capsule", name: "Button"),
        (kind: "table", symbol: "tablecells", name: "Table"),
        (kind: "list", symbol: "list.bullet.rectangle", name: "List"),
        (kind: "dropdown", symbol: "chevron.down.square", name: "Dropdown"),
    ]
    /// The chip of a note containing wireframe components.
    nonisolated static let chip = "Wireframe"

    init(canvas: DrawingPanel, picker: ElementPicker, browser: BrowserController) {
        self.canvas = canvas
        self.picker = picker
        self.browser = browser
        pictures = { [canvas, browser] area in
            let canvasWindows = Set(canvas.windowNumbers.map { CGWindowID($0) })
            let page = Set(browser.windowNumber.map { [CGWindowID($0)] } ?? [])
            return await NoteCaptures.ofWireframe(area: area, canvas: canvasWindows, page: page)
        }
        canvas.wireframeIconsJSON = Self.iconsJSON
        canvas.underKeeps = { [weak browser] in Set(browser?.windowNumber.map { [CGWindowID($0)] } ?? []) }
    }

    /// Marks a restored drawing note as loaded once the canvas reports its shapes live.
    func markEditingNoteLoaded() {
        if case .loading(let id) = editingNote {
            editingNote = .loaded(id)
        }
    }

    /// Clears window tracking, snap lookup, and restored-note identity when Draw ends.
    func reset() {
        resetWindow()
        editingNote = .none
        canvas.cancelPendingRestore()
        canvas.resetWireframe()
    }

    /// Clears window tracking after a wireframe group is captured while Draw stays open, so the
    /// next group follows whichever window it is drawn on.
    func resetWindow() {
        follower.stop()
        window = nil
        snaps?.cancel()
        snaps = nil
        nextPoint = nil
        sentSnaps = nil
        canvas.setWireframeWindow(nil)
    }

    /// Each kind's SF Symbol as a white PNG data URL, for the kind menu in a component's chip.
    private static let icons: [String: String] = Dictionary(uniqueKeysWithValues: kinds.compactMap { entry in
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
        return (entry.kind, "data:image/png;base64,\(png.base64EncodedString())")
    })

    static let iconsJSON: String = DrawingPanel.json(icons)

    // MARK: - Window following

    /// A press on the canvas while sketching or editing wireframes: the first press chooses the
    /// window that components follow while it moves.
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
        sentSnaps = nil
        canvas.setWireframeWindow(current.frame)
    }

    // MARK: - Snapping

    /// Finds Accessibility/browser layout lines under `point` to snap wireframe components to.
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

    // MARK: - Notes and restore

    /// Builds a note for a drawing containing wireframe components, capturing both the screen
    /// with the canvas and the clean screen underneath. When `awaitCapture` is false, capture runs
    /// asynchronously in `NewNote.captureTask` so the comment box opens immediately.
    func captureNote(
        of drawn: DrawingPanel.Drawing,
        window explicitWindow: ElementPicker.WindowInfo? = nil,
        awaitCapture: Bool = true
    ) async -> NewNote {
        canvas.deselect()
        let chosen = (explicitWindow ?? window).flatMap { picker.currentWindow(number: $0.number) }
        let place = place(of: drawn.bounds, chosen: chosen, scope: scope())
        if awaitCapture {
            // Allow the canvas to repaint without selection handles before capture.
            try? await Task.sleep(for: .milliseconds(100))
            let captures = await pictures(place.area)
            return Self.note(of: drawn, chosen: chosen, place: place, captures: captures, captureTask: nil, ids: drawn.ids)
        }
        let area = place.area
        let captureTask = Task { [weak self] in
            // Allow the canvas to repaint without selection handles before capture.
            try? await Task.sleep(for: .milliseconds(100))
            guard !Task.isCancelled, let self else {
                return Captures(image: nil, contextImage: nil)
            }
            return await self.pictures(area)
        }
        return Self.note(of: drawn, chosen: chosen, place: place, captures: nil, captureTask: captureTask, ids: drawn.ids)
    }

    /// Encodes live wireframe+drawing shapes for crash-recovery autosave without taking screenshots.
    func draftRecord(of drawn: DrawingPanel.Drawing, id: UUID) -> SessionRecord.Note {
        let chosen = window.flatMap { picker.currentWindow(number: $0.number) }
        let place = place(of: drawn.bounds, chosen: chosen, scope: scope())
        let shapes = Self.report(of: drawn.shapes, origin: place.area.origin, isOnWindow: chosen != nil)
        return SessionRecord.Note(
            id: id, comment: "", target: .drawing(shapes: shapes), frame: drawn.bounds,
            marker: CGPoint(x: drawn.bounds.maxX, y: drawn.bounds.minY), chip: Self.chip, anchor: nil, isUnfinished: true
        )
    }

    private func place(of bounds: CGRect, chosen: ElementPicker.WindowInfo?, scope: ElementPicker.WindowInfo?) -> (window: ElementPicker.WindowInfo?, area: CGRect) {
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        let window = chosen ?? scope ?? picker.window(at: center)
        let screen = NSScreen.screens.first { $0.frame.flipped.contains(center) }?.frame.flipped ?? bounds
        let inside = window.map(\.frame).flatMap { NoteCaptures.isMostlyInside(bounds, $0) ? $0 : nil }
        return (window, chosen?.frame ?? inside ?? screen)
    }

    private static func note(
        of drawn: DrawingPanel.Drawing,
        chosen: ElementPicker.WindowInfo?,
        place: (window: ElementPicker.WindowInfo?, area: CGRect),
        captures: Captures?,
        captureTask: Task<Captures, Never>?,
        ids: [String]
    ) -> NewNote {
        let bounds = drawn.bounds
        let target = Target.drawing(shapes: report(of: drawn.shapes, origin: place.area.origin, isOnWindow: chosen != nil))
        return NewNote(
            target: target, frame: bounds, marker: CGPoint(x: bounds.maxX, y: bounds.minY), chip: chip, window: place.window,
            captures: captures, captureTask: captureTask, drawingIDs: ids
        )
    }

    /// Encodes shapes relative to `origin` (window or screen top-left) with wireframe metadata.
    nonisolated static func report(of shapes: [JSONObject], origin: CGPoint, isOnWindow: Bool) -> String {
        let relative = shapes.map { shape -> [String: Any] in
            var moved = DrawingShapes.moved(shape, by: CGVector(dx: -origin.x, dy: -origin.y))
            moved["id"] = nil
            return moved.mapValues(\.anyObject)
        }
        let payload: [String: Any] = [
            "origin": [origin.x, origin.y],
            "shapes": relative,
            "wireframe": "A wireframe of the change: the image shows it drawn over the screen, the context image the screen under it. A component's comment, where it has one, is what the user said about it.",
            "originIs": isOnWindow ? "window" : "screen",
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.withoutEscapingSlashes]) {
            return String(decoding: data, as: UTF8.self)
        }
        return "[]"
    }

    /// A drawing note's saved shapes and origin, for restoring back onto the canvas.
    struct Saved {
        let shapes: [JSONObject]
        let origin: CGPoint
        let isOnWindow: Bool

        private static func hasValidPoints(_ value: JSONValue?, minCount: Int) -> Bool {
            guard let array = value?.arrayValue, array.count >= minCount else {
                return false
            }
            return array.allSatisfy { $0.doubles?.count == 2 }
        }

        private static func isRestorableShape(_ shape: JSONObject) -> Bool {
            guard let type = shape["type"]?.stringValue else {
                return false
            }
            if shape["color"] == nil, DrawingShapes.wireframeKinds.contains(type) || type == "text" {
                return shape["rect"]?.doubles?.count == 4
            }
            switch type {
            case "arrow":
                return shape["from"]?.doubles?.count == 2
                    && shape["to"]?.doubles?.count == 2
                    && (shape["points"] == nil || hasValidPoints(shape["points"], minCount: 2))
            case "freehand":
                return hasValidPoints(shape["points"], minCount: 1)
            case "line":
                return hasValidPoints(shape["points"], minCount: 2)
            case "rectangle", "ellipse", "diamond":
                return shape["rect"]?.doubles?.count == 4
            case "text":
                return shape["rect"]?.doubles?.count == 4 && shape["text"]?.stringValue != nil
            default:
                return false
            }
        }

        init?(_ draft: Draft) {
            guard case .drawing(let json) = draft.annotation.target,
                  let object = JSONValue.decodeObject(Data(json.utf8)),
                  let originValues = object["origin"]?.doubles,
                  originValues.count == 2,
                  let rawShapes = object["shapes"]?.arrayValue,
                  !rawShapes.isEmpty
            else {
                return nil
            }
            var parsedShapes: [JSONObject] = []
            parsedShapes.reserveCapacity(rawShapes.count)
            for item in rawShapes {
                guard case .object(let shape) = item, Self.isRestorableShape(shape) else {
                    return nil
                }
                parsedShapes.append(shape)
            }
            shapes = parsedShapes
            origin = CGPoint(x: originValues[0], y: originValues[1])
            let originIs = object["originIs"]?.stringValue
            isOnWindow = originIs == "window" || (originIs == nil && draft.sourceWindow != nil)
        }
    }

    /// Computes a visible Quartz origin when a saved drawing's original display is disconnected.
    static func originOnScreen(for saved: Saved, of draft: Draft, picker: ElementPicker, activeScreen: CGRect) -> CGPoint {
        let baseOrigin = (saved.isOnWindow ? draft.sourceWindow.flatMap { picker.currentWindow(number: $0)?.frame.origin } : nil) ?? saved.origin
        let localBounds = DrawingShapes.bounds(of: saved.shapes)
        let globalBounds = localBounds.offsetBy(dx: baseOrigin.x, dy: baseOrigin.y)
        let testBounds = globalBounds.insetBy(dx: globalBounds.width == 0 ? -1 : 0, dy: globalBounds.height == 0 ? -1 : 0)
        guard !saved.shapes.isEmpty, !activeScreen.isEmpty, !activeScreen.intersects(testBounds) else {
            return baseOrigin
        }
        let targetX = activeScreen.minX + max(24, (activeScreen.width - globalBounds.width) / 2)
        let targetY = activeScreen.minY + max(24, (activeScreen.height - globalBounds.height) / 2)
        return CGPoint(x: baseOrigin.x + (targetX - globalBounds.minX), y: baseOrigin.y + (targetY - globalBounds.minY))
    }

    /// Restores a saved wireframe note's shapes onto the canvas so editing replaces that note.
    func show(_ saved: Saved, of draft: Draft, originOverride: CGPoint? = nil) {
        resetWindow()
        editingNote = .loading(draft.id)
        var window: ElementPicker.WindowInfo?
        if originOverride == nil, saved.isOnWindow {
            window = draft.sourceWindow.flatMap { picker.currentWindow(number: $0) }
        }
        canvas.restoreWireframe(shapes: saved.shapes, origin: originOverride ?? window?.frame.origin ?? saved.origin)
        if let window {
            follow(window)
        }
    }
}

extension Draft {
    var isWireframe: Bool {
        chip == WireframeMode.chip
    }

    var isEditableDrawing: Bool {
        WireframeMode.Saved(self) != nil
    }

    /// The note with its wireframe or drawing updated in place: rebuilds target, window, page,
    /// and fingerprint from `note` while keeping the note's id and existing comment.
    @MainActor
    func redrawn(as note: NewNote, browser: BrowserController? = nil) -> Draft {
        let captures = note.captures ?? Captures(image: annotation.image, contextImage: annotation.contextImage)
        let annotation = Annotation(
            id: id, comment: annotation.comment, target: note.target, frame: note.frame, image: captures.image, contextImage: captures.contextImage
        )
        var fingerprint: Task<NoteFingerprint?, Never>?
        var page: Task<PageIdentity?, Never>?
        if note.anchor == nil, let window = note.window {
            let windowID = CGWindowID(window.number)
            let area = note.pictureArea ?? note.frame
            fingerprint = Task { await NoteFingerprint.capture(window: windowID, area: area) }
            if window.number != browser?.windowNumber {
                page = Task.detached { PageIdentity.read(pid: window.pid, windowFrame: window.frame) }
            }
        }
        return Draft(
            annotation: annotation, marker: note.marker, chip: note.chip, capture: Task { captures }, anchor: note.anchor,
            sourceWindow: note.window?.number, fingerprint: fingerprint, page: page, sourcePID: note.window?.pid,
            pictureArea: note.pictureArea
        )
    }
}
