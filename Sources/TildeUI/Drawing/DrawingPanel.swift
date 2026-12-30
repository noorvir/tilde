import AppKit
import TildeCore

/// Drawing on the screen: a transparent canvas above the overlay, one for each screen drawn on.
/// A shape is on it only while its comment is open; the note that remains is a label on an element.
@MainActor
final class DrawingPanel {
    struct Drawing {
        /// In points from the top left of the screen of its canvas.
        let shapes: [JSONObject]
        let ids: [String]
        /// In Quartz screen coordinates.
        let bounds: CGRect
    }

    /// Outcome of taking untaken shapes from the active canvas; distinguishes an empty canvas
    /// from an unavailable or failed WKWebView evaluation so saved notes are never deleted on error.
    enum TakeResult {
        case shapes(Drawing)
        case empty
        case unavailable

        var drawing: Drawing? {
            if case .shapes(let drawing) = self, !drawing.ids.isEmpty {
                return drawing
            }
            return nil
        }
    }

    /// One for each screen frame drawn on.
    private var canvases: [DrawingCanvas] = []
    private var active: DrawingCanvas?
    private var color = "#2F76FF"
    private var releaseTask: Task<Void, Never>?
    private var isOverLabel = false
    var onEscape: () -> Void = {}
    var onEdited: () -> Void = {}
    /// The shapes or the wireframe's components changed.
    var onCanvasChanged: () -> Void = {}
    /// Whether Draw has unsubmitted shapes changed.
    var onGroupChanged: () -> Void = {}
    /// Whether Draw has untaken wireframe components changed.
    var onWireframesChanged: (Bool) -> Void = { _ in }
    var onClickAway: () -> Void = {}
    /// Add comment in the canvas's context menu.
    var onAddComment: () -> Void = {}
    /// Comment button clicked on a wireframe component's chip.
    var onComponentComment: (DrawingCanvas.ComponentCommentTarget) -> Void = { _ in }
    /// A press, in Quartz screen coordinates. True: it was for something else, such as a label.
    var onPress: (CGPoint) -> Bool = { _ in false }
    /// The pointer moved, in Quartz screen coordinates.
    var onPointer: (CGPoint) -> Void = { _ in }
    /// A key press on the canvas, outside its text fields. True: it was taken.
    var onKey: (NSEvent) -> Bool = { _ in false }
    /// Whether a note's label, which a press opens, is at a Quartz point.
    var isOnLabel: (CGPoint) -> Bool = { _ in false }
    /// Whether one of Tilde's own windows, such as Settings, is under a Quartz point: no stroke or
    /// component starts there.
    var isOverTildeWindow: (CGPoint) -> Bool = { _ in false }
    /// Whether the session's comment box is open, so clicks on the canvas dismiss it even when
    /// the tool is down.
    var isCommentOpen: () -> Bool = { false }
    /// Single shared right-click rule: true only over Tilde-owned elements.
    var takesRightClick: (_ point: CGPoint, _ isOverCanvasItem: Bool) -> Bool = { _, _ in false }
    /// Current session mode label for click diagnostics.
    var modeLabel: () -> String = { "draw" }
    /// Tilde's windows that the blurred screen under the wireframe's components shows.
    var underKeeps: () -> Set<CGWindowID> = { [] }
    /// Wireframe kind-menu icons JSON passed to each canvas once it loads.
    var wireframeIconsJSON = "{}"

    /// Draw has shapes or wireframe components that no comment has taken yet.
    var hasGroup: Bool {
        active?.hasGroup ?? false
    }

    /// Draw has untaken wireframe components on the active canvas.
    var hasWireframes: Bool {
        active?.hasWireframes ?? false
    }

    /// Cached untaken shape count on the active canvas, updated from JS without a round-trip.
    var untakenShapeCount: Int {
        active?.untakenShapeCount ?? 0
    }

    /// Windows Tilde must keep in a screenshot of what was drawn.
    var windowNumbers: [Int] {
        canvases.compactMap(\.windowNumber)
    }

    /// Loads a canvas ahead of the first drawing, without taking time from the main thread.
    /// It stays for the next sessions, and goes after some minutes with none.
    func prepare() {
        releaseTask?.cancel()
        if let screen = NSScreen.main {
            canvas(for: screen.frame).prepare()
        }
    }

    /// The frame of the screen whose canvas draws now.
    var activeScreenFrame: CGRect? {
        active?.frame
    }

    func startDrawing(on screen: NSScreen, tool: String) {
        releaseTask?.cancel()
        releaseTask = nil
        let canvas = canvas(for: screen.frame)
        // One canvas draws: the one of the screen before lets the mouse through.
        if active !== canvas {
            active?.stopDrawing()
        }
        active = canvas
        canvas.startDrawing(tool: tool, color: color)
    }

    func stopDrawing() {
        deselect()
        active?.stopDrawing()
    }

    /// No shape is selected, so none shows its handles.
    func deselect() {
        active?.run("deselect()")
    }

    /// No tool: nothing draws until `setTool`.
    func setNoTool() {
        active?.run("setNoTool()")
        active?.focus()
    }

    func setTool(_ tool: String) {
        active?.setTool(tool)
    }

    func setColor(_ color: String) {
        self.color = color
        active?.setColor(color)
    }

    /// While the comment of a shape is open, the canvas edits that shape and draws nothing new.
    func editShapes(_ ids: [String]) {
        active?.run("editShapes(\(Self.json(ids)))")
    }

    func endEditing() {
        active?.run("endEditing()")
    }

    /// Asks the page for the group's comment once its last shape has settled: it posts
    /// `addComment` when there is a group.
    func endGroup() {
        active?.run("endGroup()")
    }

    /// The hand cursor over a note's label, which a press opens.
    func setOverLabel(_ isOverLabel: Bool) {
        guard isOverLabel != self.isOverLabel else {
            return
        }
        self.isOverLabel = isOverLabel
        active?.run("setOverLabel(\(isOverLabel))")
    }

    func resumeDrawing() {
        active?.resumeDrawing()
    }

    /// The canvas takes the keyboard, and with it the pointer's moves.
    func focus() {
        active?.focus()
    }

    /// Clears wireframe interaction state (handles, window outline, snapping guides).
    func resetWireframe() {
        active?.run("resetWireframe()")
    }

    func setComponentComment(group: String, text: String) {
        active?.run("setComponentComment(\(Self.json(group)), \(Self.json(text)))")
    }

    /// Undo and redo of the canvas's changes, in Draw and Wireframe. Saved notes are not in its
    /// history.
    func undoCanvas() {
        active?.run("undoCanvas()")
    }

    func redoCanvas() {
        active?.run("redoCanvas()")
    }

    /// Lines for wireframe shapes to snap to, in Quartz screen coordinates.
    func setSnapTargets(rects: [CGRect], containers: [CGRect], window: CGRect?, screen: CGRect?) {
        guard let active else {
            return
        }
        let origin = active.frame.flipped.origin
        func values(_ rect: CGRect) -> [Double] {
            [rect.minX - origin.x, rect.minY - origin.y, rect.width, rect.height]
        }
        struct SnapTargets: Encodable {
            let rects: [[Double]]
            let containers: [[Double]]
            let window: [Double]?
            let screen: [Double]?
        }
        let targets = SnapTargets(
            rects: rects.map(values), containers: containers.map(values),
            window: window.map(values), screen: screen.map(values)
        )
        active.run("setSnapTargets(\(Self.json(targets)))")
    }

    /// The window a wireframe is on, in Quartz screen coordinates; its components move with it.
    /// Passing nil stops following any window without clearing the canvas.
    func setWireframeWindow(_ frame: CGRect?) {
        guard let active else {
            return
        }
        guard let frame else {
            active.run("setWireframeWindow(null)")
            return
        }
        let origin = active.frame.flipped.origin
        let values = [frame.minX - origin.x, frame.minY - origin.y, frame.width, frame.height]
        active.run("setWireframeWindow(\(Self.json(values)))")
        active.captureUnderSoon()
    }

    /// True while a drawing canvas WKWebView is currently active.
    var hasActiveCanvas: Bool {
        active != nil
    }

    /// True while a restored drawing is still queued waiting for its WKWebView to finish loading.
    var hasPendingRestore: Bool {
        canvases.contains { $0.restoredWireframe != nil }
    }

    /// Drops any queued `restoreWireframe` waiting for a cold canvas to finish loading.
    func cancelPendingRestore() {
        for canvas in canvases {
            canvas.restoredWireframe = nil
        }
    }

    /// A wireframe note's shapes, as its report has them, from `origin` in Quartz screen
    /// coordinates.
    func restoreWireframe(shapes: [JSONObject], origin: CGPoint) {
        guard let active else {
            return
        }
        struct RestoreState: Encodable {
            let shapes: [JSONObject]
            let origin: [Double]
        }
        let canvasOrigin = active.frame.flipped.origin
        let state = RestoreState(shapes: shapes, origin: [origin.x - canvasOrigin.x, origin.y - canvasOrigin.y])
        active.restoredWireframe = Self.json(state)
    }

    /// The shapes with these ids, wherever they are.
    func shapes(_ ids: [String]) async -> [JSONObject] {
        for canvas in canvases {
            let shapes = await canvas.shapes(ids)
            if !shapes.isEmpty {
                return shapes
            }
        }
        return []
    }

    func newShapes(_ done: @escaping (Drawing?) -> Void) {
        guard let active else {
            done(nil)
            return
        }
        active.newShapes(done)
    }

    func takeNewShapes(_ done: @escaping (TakeResult) -> Void) {
        guard let active else {
            done(.unavailable)
            return
        }
        active.takeNewShapes(done)
    }

    func takeNewShapes() async -> TakeResult {
        guard let active else {
            return .unavailable
        }
        return await active.takeNewShapes()
    }

    /// Wherever they are: shapes can stay on the canvas of a screen that Draw has left.
    func remove(_ ids: [String]) {
        canvases.forEach { $0.run("remove(\(Self.json(ids)))") }
    }

    /// The shapes that no comment has taken yet leave the canvas.
    func discardNewShapes() {
        active?.run("discardNewShapes()")
    }

    /// Off the screen, nothing can take the mouse or a scroll from the apps below.
    func hide() {
        active?.hide()
    }

    /// The session ended: its drawings go, and the canvases wait for the next one.
    func endSession() {
        active = nil
        isOverLabel = false
        canvases.forEach { $0.reset() }
        releaseTask?.cancel()
        releaseTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(60))
            if !Task.isCancelled {
                self?.canvases.forEach { $0.close() }
                self?.canvases = []
            }
        }
    }

    private func canvas(for frame: CGRect) -> DrawingCanvas {
        if let canvas = canvases.first(where: { $0.frame == frame }) {
            return canvas
        }
        let canvas = DrawingCanvas(frame: frame, owner: self)
        canvas.wireframeIconsJSON = wireframeIconsJSON
        canvases.append(canvas)
        return canvas
    }

    nonisolated static func json<T: Encodable>(_ value: T) -> String {
        let data = JSONValue.encodeData(value)
        return data.isEmpty ? "[]" : String(decoding: data, as: UTF8.self)
    }

    nonisolated static func json(_ value: [JSONObject]) -> String {
        let data = JSONValue.encodeData(value)
        return data.isEmpty ? "[]" : String(decoding: data, as: UTF8.self)
    }
}
