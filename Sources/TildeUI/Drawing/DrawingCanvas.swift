import AppKit
import TildeCore
import WebKit
import os

/// The canvas of one screen. It tells its panel what happens on its page.
@MainActor
final class DrawingCanvas: NSObject, WKScriptMessageHandler {
    private let log = Logger(subsystem: "dev.tilde.app", category: "drawing")
    let frame: CGRect
    private weak var owner: DrawingPanel?
    private var panel: FloatingPanel?
    private var webView: WKWebView?
    private var underBlur: UnderBlurView?
    private var underCapture: Task<Void, Never>?
    private enum PageState {
        case unloaded, loading, ready
    }

    private var openedAt: Date?
    private var pageState = PageState.unloaded
    private var pendingTool = "arrow"
    private var pendingColor: String?
    private let passThrough = PointerPassThrough()
    /// The page has no tool, and takes a press only on what it shows, such as a component.
    private var hasNoTool = false {
        didSet {
            passThrough.update()
        }
    }
    /// Wireframe kind-menu icons sent once when the page readies.
    var wireframeIconsJSON = "{}"
    /// A wireframe note's components to show again once the page is ready.
    var restoredWireframe: String? {
        didSet {
            if pageState == .ready, let restoredWireframe {
                run("restoreWireframe(\(restoredWireframe))")
                self.restoredWireframe = nil
            }
        }
    }

    init(frame: CGRect, owner: DrawingPanel) {
        self.frame = frame
        self.owner = owner
        super.init()
        passThrough.takesPointerSync = { [weak self] point in
            self?.takesPointerSync(at: point)
        }
        passThrough.takesPointer = { [weak self] point in
            await self?.takesPointer(at: point) ?? false
        }
        passThrough.onWentThrough = { [weak self] isPress in
            self?.run("pointerWentThrough(\(isPress))")
        }
        // The page shows what is under the pointer before the next move or press comes.
        passThrough.onCameBack = { [weak self] point in
            guard let self else {
                return
            }
            let origin = frame.flipped.origin
            run("pointerCameBack(\(point.x - origin.x), \(point.y - origin.y))")
        }
    }

    /// Draw has shapes or wireframe components that no comment has taken yet.
    private(set) var hasGroup = false {
        didSet {
            if !hasGroup {
                untakenShapeCount = 0
            }
            if hasGroup != oldValue {
                owner?.onGroupChanged()
            }
        }
    }
    /// Draw currently has untaken wireframe components on screen.
    private(set) var hasWireframes = false {
        didSet {
            if hasWireframes != oldValue {
                owner?.onWireframesChanged(hasWireframes)
                owner?.onGroupChanged()
            }
        }
    }
    /// Untaken shape count synced from JS on every scene change, matching `DrawingShapes.count(of:)`.
    private(set) var untakenShapeCount = 0

    var windowNumber: Int? {
        panel?.windowNumber
    }

    func prepare() {
        guard panel == nil, pageState == .unloaded, Self.hasPageResources() else {
            return
        }
        makePanel()
        load()
    }

    func startDrawing(tool: String, color: String) {
        pendingTool = tool
        pendingColor = color
        if panel == nil {
            makePanel()
        }
        if pageState == .unloaded, Self.hasPageResources() {
            load()
        }
        passThrough.isActive = true
        panel?.orderFrontRegardless()
        panel?.makeKey()
        if pageState == .ready {
            setTool(tool)
            setColor(color)
        }
        captureUnder()
    }

    func stopDrawing() {
        passThrough.isActive = false
    }

    func hide() {
        underCapture?.cancel()
        underCapture = nil
        passThrough.isActive = false
        panel?.orderOut(nil)
        underBlur?.forget()
    }

    func focus() {
        panel?.makeKey()
    }

    func resumeDrawing() {
        passThrough.isActive = true
        panel?.makeKey()
        captureUnder()
    }

    func shapes(_ ids: [String]) async -> [JSONObject] {
        guard let webView, !ids.isEmpty,
              let text = try? await webView.evaluateJavaScript("window.tildeDraw ? window.tildeDraw.shapesOf(\(DrawingPanel.json(ids))) : \"\"") as? String,
              let shapes = JSONValue.decodeObjects(Data(text.utf8))
        else {
            return []
        }
        let origin = frame.flipped.origin
        return shapes.map { DrawingShapes.moved($0, by: CGVector(dx: origin.x, dy: origin.y)) }
    }

    func reset() {
        underCapture?.cancel()
        underCapture = nil
        panel?.orderOut(nil)
        passThrough.isActive = false
        hasGroup = false
        hasWireframes = false
        untakenShapeCount = 0
        run("clear()")
        underBlur?.forget()
    }

    func close() {
        underCapture?.cancel()
        underCapture = nil
        passThrough.isActive = false
        hasNoTool = false
        panel?.orderOut(nil)
        panel = nil
        webView?.configuration.userContentController.removeAllScriptMessageHandlers()
        webView = nil
        underBlur = nil
        pageState = .unloaded
        openedAt = nil
        hasGroup = false
        hasWireframes = false
        untakenShapeCount = 0
    }

    func setTool(_ tool: String) {
        pendingTool = tool
        panel?.makeKey()
        run("setTool(\"\(tool)\")")
    }

    func setColor(_ color: String) {
        pendingColor = color
        panel?.makeKey()
        run("setColor(\"\(color)\")")
    }

    func run(_ call: String) {
        webView?.evaluateJavaScript("window.tildeDraw && window.tildeDraw.\(call); 0")
    }

    /// The shapes not taken yet, which stay on the canvas. The call goes to the page at once,
    /// before any later call.
    func newShapes(_ done: @escaping (DrawingPanel.Drawing?) -> Void) {
        guard let webView else {
            done(nil)
            return
        }
        let origin = frame.flipped.origin
        webView.evaluateJavaScript("window.tildeDraw ? window.tildeDraw.newShapes() : \"\"") { result, _ in
            guard let drawing = Self.drawing(from: result, origin: origin), !drawing.shapes.isEmpty else {
                done(nil)
                return
            }
            done(drawing)
        }
    }

    func takeNewShapes(_ done: @escaping (DrawingPanel.TakeResult) -> Void) {
        guard let webView else {
            done(.unavailable)
            return
        }
        let origin = frame.flipped.origin
        webView.evaluateJavaScript("window.tildeDraw ? window.tildeDraw.takeNewShapes() : \"\"") { result, error in
            guard error == nil, let drawing = Self.drawing(from: result, origin: origin) else {
                done(.unavailable)
                return
            }
            done(drawing.shapes.isEmpty ? .empty : .shapes(drawing))
        }
    }

    func takeNewShapes() async -> DrawingPanel.TakeResult {
        guard let webView else {
            return .unavailable
        }
        guard let result = try? await webView.evaluateJavaScript("window.tildeDraw ? window.tildeDraw.takeNewShapes() : \"\""),
              let drawing = Self.drawing(from: result, origin: frame.flipped.origin)
        else {
            return .unavailable
        }
        return drawing.shapes.isEmpty ? .empty : .shapes(drawing)
    }

    /// The page's shapes, as the JSON text of `result`, moved from the canvas at `origin` onto
    /// the screen. Nil when `result` is not that text.
    private static func drawing(from result: Any?, origin: CGPoint) -> DrawingPanel.Drawing? {
        guard let text = result as? String, let shapes = JSONValue.decodeObjects(Data(text.utf8)) else {
            return nil
        }
        let moved = shapes.map { DrawingShapes.moved($0, by: CGVector(dx: origin.x, dy: origin.y)) }
        return DrawingPanel.Drawing(shapes: moved, ids: shapes.compactMap { $0["id"]?.stringValue }, bounds: DrawingShapes.bounds(of: moved))
    }

    /// A wireframe component whose chip's Comment button was clicked, in Quartz screen coordinates.
    struct ComponentCommentTarget {
        let group: String
        let chip: String
        let comment: String
        let rect: CGRect
    }

    private enum CanvasEvent {
        case ready, escape, group(Bool), wireframes(Bool), shapeCount(Int), edited, canvasChanged, addComment, clickAway, typing(Bool), noTool(Bool)
        case componentComment(ComponentCommentTarget)
        case pointer(CGPoint), under(Substring), error(String)

        private struct ComponentCommentPayload: Decodable {
            let group: String
            let chip: String
            let comment: String
            let rect: [Double]
        }

        init?(_ text: String) {
            switch text {
            case "ready": self = .ready
            case "escape": self = .escape
            case "group": self = .group(true)
            case "noGroup": self = .group(false)
            case "hasWireframes": self = .wireframes(true)
            case "noWireframes": self = .wireframes(false)
            case "edited": self = .edited
            case "canvasChanged": self = .canvasChanged
            case "addComment": self = .addComment
            case "clickAway": self = .clickAway
            case "typing": self = .typing(true)
            case "notTyping": self = .typing(false)
            case "noTool": self = .noTool(true)
            case "tool": self = .noTool(false)
            case _ where text.hasPrefix("shapeCount:"):
                guard let count = Int(text.dropFirst("shapeCount:".count)) else { return nil }
                self = .shapeCount(max(0, count))
            case _ where text.hasPrefix("componentComment:"):
                let json = String(text.dropFirst("componentComment:".count))
                guard let payload = try? JSONDecoder().decode(ComponentCommentPayload.self, from: Data(json.utf8)),
                      payload.rect.count == 4 else { return nil }
                let rect = CGRect(x: payload.rect[0], y: payload.rect[1], width: payload.rect[2], height: payload.rect[3])
                self = .componentComment(ComponentCommentTarget(group: payload.group, chip: payload.chip, comment: payload.comment, rect: rect))
            case _ where text.hasPrefix("pointer:"):
                let values = text.dropFirst(8).split(separator: ",").compactMap { Double($0) }
                guard values.count == 2 else { return nil }
                self = .pointer(CGPoint(x: values[0], y: values[1]))
            case _ where text.hasPrefix("under:"):
                self = .under(text.dropFirst("under:".count))
            case _ where text.hasPrefix("error: "):
                self = .error(text)
            default:
                return nil
            }
        }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let text = message.body as? String, let event = CanvasEvent(text) else {
            return
        }
        switch event {
        case .ready:
            pageState = .ready
            let took = openedAt.map { Date().timeIntervalSince($0) } ?? 0
            log.notice("drawing canvas ready after \(Int(took * 1000), privacy: .public) ms")
            run("setWireframeIcons(\(wireframeIconsJSON))")
            setTool(pendingTool)
            if let pendingColor {
                setColor(pendingColor)
            }
            if let restoredWireframe {
                run("restoreWireframe(\(restoredWireframe))")
                self.restoredWireframe = nil
            }
        case .escape:
            owner?.onEscape()
        case .group(let hasGroup):
            self.hasGroup = hasGroup
        case .wireframes(let hasWireframes):
            self.hasWireframes = hasWireframes
        case .shapeCount(let count):
            self.untakenShapeCount = count
        case .edited:
            owner?.onEdited()
        case .canvasChanged:
            owner?.onCanvasChanged()
        case .addComment:
            owner?.onAddComment()
        case .componentComment(let target):
            let origin = frame.flipped.origin
            let screenRect = target.rect.offsetBy(dx: origin.x, dy: origin.y)
            owner?.onComponentComment(ComponentCommentTarget(group: target.group, chip: target.chip, comment: target.comment, rect: screenRect))
        case .clickAway:
            owner?.onClickAway()
        case .typing(let isTyping):
            (panel as? CanvasPanel)?.isTyping = isTyping
        case .noTool(let isNoTool):
            hasNoTool = isNoTool
        case .pointer(let point):
            let origin = frame.flipped.origin
            owner?.onPointer(CGPoint(x: origin.x + point.x, y: origin.y + point.y))
        case .under(let payload):
            underChanged(payload)
        case .error(let detail):
            log.error("drawing canvas \(detail, privacy: .public)")
        }
    }

    /// Synchronous answer when no JS hit test is needed: lower Tilde windows always pass through,
    /// and an active tool, note label, or open comment box always takes the pointer.
    private func takesPointerSync(at point: CGPoint) -> Bool? {
        if owner?.isOverTildeWindow(point) == true {
            return false
        }
        if !hasNoTool || owner?.isOnLabel(point) == true || owner?.isCommentOpen() == true {
            return true
        }
        return nil
    }

    /// Synchronous answer for right-clicks: true over Tilde chrome/windows/note markers or open
    /// canvas typing/context menu, false when the canvas has no items, nil when JS must hit-test.
    private func takesRightClickSync(at point: CGPoint) -> Bool? {
        let isTyping = (panel as? CanvasPanel)?.isTyping == true
        if owner?.takesRightClick(point, isTyping) == true {
            return true
        }
        if !hasGroup && !hasWireframes {
            return false
        }
        return nil
    }

    private func takesRightClickAsync(at point: CGPoint) async -> Bool {
        if let sync = takesRightClickSync(at: point) {
            return sync
        }
        guard let webView else {
            return false
        }
        let origin = frame.flipped.origin
        let call = "window.tildeDraw && window.tildeDraw.hasCanvasItem ? window.tildeDraw.hasCanvasItem(\(point.x - origin.x), \(point.y - origin.y)) : false"
        let hasItem = (try? await webView.evaluateJavaScript(call) as? Bool) ?? false
        return owner?.takesRightClick(point, hasItem) ?? hasItem
    }

    /// Whether a press at a Quartz point is for the canvas: never over one of Tilde's lower
    /// windows; else with a tool every press, and with none a press on a note's label or on what
    /// the page takes a press on.
    private func takesPointer(at point: CGPoint) async -> Bool {
        if let sync = takesPointerSync(at: point) {
            return sync
        }
        guard let webView else {
            return false
        }
        let origin = frame.flipped.origin
        let call = "window.tildeDraw ? window.tildeDraw.takesPointer(\(point.x - origin.x), \(point.y - origin.y)) : true"
        return (try? await webView.evaluateJavaScript(call) as? Bool) ?? true
    }

    // MARK: - Blur under wireframe components

    /// The page's components moved, came or went: the blur follows their shapes. The first
    /// ones take a picture of the screen under the canvas.
    private func underChanged(_ json: Substring) {
        guard let underBlur, let values = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [[Double]] else {
            return
        }
        underBlur.shapes = values.filter { $0.count == 5 }.map {
            UnderBlurView.Shape(rect: CGRect(x: $0[0], y: $0[1], width: $0[2], height: $0[3]), isEllipse: $0[4] == 1)
        }
        if underBlur.shapes.isEmpty {
            underBlur.forget()
        } else if underBlur.picture == nil {
            captureUnder()
        }
    }

    /// A new picture of the screen under the canvas, when the blur shows: one capture, without
    /// Tilde's windows, which the shapes then only mask.
    private func captureUnder() {
        guard let underBlur, WireframeLook.blur > 0, !underBlur.shapes.isEmpty, panel?.isVisible == true else {
            return
        }
        underCapture?.cancel()
        let keeps = owner?.underKeeps() ?? []
        let size = underBlur.bounds.size
        let radius = WireframeLook.blur
        underCapture = Task { [weak self, frame] in
            let capture = await ScreenCapture.image(of: frame.flipped, keeping: keeps, scaleOverride: 1)
            guard !Task.isCancelled, let capture else {
                return
            }
            let result = await Task.detached(priority: .userInitiated) { () -> (CGImage, CGImage?)? in
                guard let blurred = UnderBlurView.scaledBlurred(of: capture.image, size: size, radius: radius) else {
                    return nil
                }
                return (capture.image, blurred)
            }.value
            guard let self, !Task.isCancelled, let (picture, blurred) = result else {
                return
            }
            self.underBlur?.show(picture: picture, blurred: blurred)
        }
    }

    /// The screen under the canvas changed, such as a window that moved: a new picture once it
    /// has rested for a moment.
    func captureUnderSoon() {
        underCapture?.cancel()
        underCapture = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled {
                self?.captureUnder()
            }
        }
    }

    private func load() {
        openedAt = Date()
        pageState = .loading
        // Custom scheme serves draw.html/css/js without 8 MB string copies while keeping script error messages.
        webView?.load(URLRequest(url: URL(string: "tilde-draw://local/draw.html")!))
    }

    private static func hasPageResources(in folder: URL? = Bundle.main.resourceURL) -> Bool {
        guard let folder else {
            return false
        }
        return FileManager.default.fileExists(atPath: folder.appendingPathComponent("draw.html").path)
            && FileManager.default.fileExists(atPath: folder.appendingPathComponent("draw.js").path)
    }

    /// The canvas's page as one document, from the files in `folder`: the app's resources.
    nonisolated static func page(in folder: URL? = Bundle.main.resourceURL) -> String? {
        func resource(_ name: String) -> String? {
            folder.flatMap { try? String(contentsOf: $0.appendingPathComponent(name), encoding: .utf8) }
        }
        guard let html = resource("draw.html"), let script = resource("draw.js"), let style = resource("draw.css") else {
            return nil
        }
        return html
            .replacingOccurrences(of: "<link rel=\"stylesheet\" href=\"draw.css\">", with: "<style>\(style)</style>")
            .replacingOccurrences(of: "<script src=\"draw.js\"></script>", with: "<script>\(script.replacingOccurrences(of: "</script", with: "<\\/script"))</script>")
    }

    private func makePanel() {
        let panel = CanvasPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        panel.level = NSWindow.Level(rawValue: OverlayWindow.overlayLevel.rawValue + 1)
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.isReleasedWhenClosed = false
        panel.ignoresMouseEvents = true
        panel.setFrame(frame, display: false)
        passThrough.window = panel
        panel.onPress = { [weak self] in self?.owner?.onPress($0) ?? false }
        panel.onKey = { [weak self] in self?.owner?.onKey($0) ?? false }
        panel.takesRightClickSync = { [weak self] point in self?.takesRightClickSync(at: point) }
        panel.takesRightClickAsync = { [weak self] point in await self?.takesRightClickAsync(at: point) ?? false }
        panel.modeLabel = { [weak self] in self?.owner?.modeLabel() ?? "draw" }

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.userContentController.add(self, name: "tilde")
        if let resources = Bundle.main.resourceURL {
            configuration.setURLSchemeHandler(DrawingSchemeHandler(folder: resources), forURLScheme: "tilde-draw")
        }
        let web = CanvasWebView(frame: panel.contentLayoutRect, configuration: configuration)
        web.setValue(false, forKey: "drawsBackground")
        web.autoresizingMask = [.width, .height]
        // The blurred screen under the components, under the page.
        let blur = UnderBlurView(frame: panel.contentLayoutRect)
        blur.autoresizingMask = [.width, .height]
        blur.radius = WireframeLook.blur
        let content = NSView(frame: panel.contentLayoutRect)
        content.addSubview(blur)
        content.addSubview(web)
        panel.contentView = content
        panel.initialFirstResponder = web
        panel.makeFirstResponder(web)
        self.panel = panel
        webView = web
        underBlur = blur
    }
}

/// Excalidraw ignores a press on a page without focus, so a press first gives the canvas the
/// keyboard, and reaches the page once the page has focus. The comment box gets the keyboard
/// back when the press ends.
class CanvasPanel: FloatingPanel, AnnotationSurface {
    private enum PointerState {
        case idle
        case takenByOverlay
        case holdingForKey(events: [NSEvent], observer: NSObjectProtocol?, timeout: Countdown)
    }

    private struct PendingRightClick {
        let task: Task<Void, Never>
        var events: [NSEvent]
    }

    var onPress: (CGPoint) -> Bool = { _ in false }
    /// Tilde's keys come before the page's, unless a text field on the page has the keyboard.
    var onKey: (NSEvent) -> Bool = { _ in false }
    /// Synchronous right-click hit check; returning `nil` falls back to `takesRightClickAsync`.
    var takesRightClickSync: (CGPoint) -> Bool? = { _ in false }
    var takesRightClickAsync: (CGPoint) async -> Bool = { _ in false }
    var modeLabel: () -> String = { "draw" }
    /// Optional delivery seam for unit tests; defaults to `super.sendEvent`.
    var onDeliverEvent: ((NSEvent) -> Void)?
    var holdTimeoutDuration: TimeInterval = 0.06
    var isTyping = false
    nonisolated(unsafe) private var pointerState = PointerState.idle
    private var isTakingRightClick = false
    nonisolated(unsafe) private var pendingRightClick: PendingRightClick?

    var isHoldingForKey: Bool {
        if case .holdingForKey = pointerState {
            return true
        }
        return false
    }

    var isTakenByOverlay: Bool {
        if case .takenByOverlay = pointerState {
            return true
        }
        return false
    }

    deinit {
        if case .holdingForKey(_, let observer, _) = pointerState, let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        pendingRightClick?.task.cancel()
    }

    override func orderOut(_ sender: Any?) {
        resetPointerState()
        super.orderOut(sender)
    }

    override func close() {
        resetPointerState()
        super.close()
    }

    override func sessionDidDeactivate() {
        resetPointerState()
    }

    override func resignKey() {
        super.resignKey()
        cancelPendingRightClick()
        isTakingRightClick = false
        switch pointerState {
        case .idle:
            break
        case .takenByOverlay:
            pointerState = .idle
        case .holdingForKey:
            sendHeldEvents()
        }
    }

    /// ⌘ keys come here before the main menu, whose Undo would go to the page.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), !isTyping, onKey(event) {
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, !isTyping, onKey(event) {
            return
        }
        switch event.type {
        case .rightMouseDown:
            handleRightMouseDown(event)
            return
        case .rightMouseDragged:
            if pendingRightClick != nil {
                pendingRightClick?.events.append(event)
            } else if isTakingRightClick {
                deliver(event)
            }
            return
        case .rightMouseUp:
            if pendingRightClick != nil {
                pendingRightClick?.events.append(event)
            } else if isTakingRightClick {
                isTakingRightClick = false
                deliver(event)
            }
            return
        default:
            break
        }

        switch pointerState {
        case .takenByOverlay:
            switch event.type {
            case .leftMouseUp:
                pointerState = .idle
                return
            case .leftMouseDragged:
                return
            case .leftMouseDown:
                pointerState = .idle
            default:
                if event.type == .otherMouseDown {
                    InputLog.clickTaken(window: "canvas", event: event, mode: modeLabel())
                }
                deliver(event)
                return
            }
        case .holdingForKey(var events, let observer, let timeout):
            switch event.type {
            case .leftMouseDragged, .leftMouseUp:
                events.append(event)
                pointerState = .holdingForKey(events: events, observer: observer, timeout: timeout)
                return
            case .leftMouseDown:
                // Flush the prior held click before starting a new one so no click is dropped.
                sendHeldEvents()
            default:
                if event.type == .otherMouseDown {
                    InputLog.clickTaken(window: "canvas", event: event, mode: modeLabel())
                }
                deliver(event)
                return
            }
        case .idle:
            break
        }

        guard event.type == .leftMouseDown else {
            if event.type == .otherMouseDown {
                InputLog.clickTaken(window: "canvas", event: event, mode: modeLabel())
            }
            deliver(event)
            return
        }

        InputLog.clickTaken(window: "canvas", event: event, mode: modeLabel())
        if onPress(eventPoint(event)) {
            pointerState = .takenByOverlay
            return
        }
        guard !isKeyWindow, canBecomeKey else {
            deliver(event)
            return
        }
        makeKey()
        let timeout = Countdown()
        if isKeyWindow {
            pointerState = .holdingForKey(events: [event], observer: nil, timeout: timeout)
            DispatchQueue.main.async { [weak self] in
                self?.sendHeldEvents()
            }
            return
        }
        let observer = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: self, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.sendHeldEvents()
            }
        }
        timeout.start(holdTimeoutDuration) { [weak self] in
            self?.sendHeldEvents()
        }
        pointerState = .holdingForKey(events: [event], observer: observer, timeout: timeout)
    }

    private func handleRightMouseDown(_ event: NSEvent) {
        if PointerPassThrough.isRepostedRightClick(event) {
            return
        }
        cancelPendingRightClick()
        let point = eventPoint(event)
        if let sync = takesRightClickSync(point) {
            if sync {
                isTakingRightClick = true
                InputLog.clickTaken(window: "canvas", event: event, mode: modeLabel())
                deliver(event)
            } else {
                isTakingRightClick = false
                PointerPassThrough.passThroughRightClick(event, at: point)
            }
            return
        }
        let task = Task { [weak self] in
            let takes = await self?.takesRightClickAsync(point) ?? false
            guard let self, !Task.isCancelled else {
                return
            }
            let events = self.pendingRightClick?.events ?? [event]
            self.pendingRightClick = nil
            if takes, self.isVisible {
                InputLog.clickTaken(window: "canvas", event: event, mode: self.modeLabel())
                self.isTakingRightClick = !events.contains { $0.type == .rightMouseUp }
                for buffered in events {
                    self.deliver(buffered)
                }
            } else if !takes {
                self.isTakingRightClick = false
                PointerPassThrough.passThroughRightClick(event, at: point)
            }
        }
        pendingRightClick = PendingRightClick(task: task, events: [event])
    }

    private func eventPoint(_ event: NSEvent) -> CGPoint {
        if event.window === self {
            return convertPoint(toScreen: event.locationInWindow).flipped
        }
        return NSEvent.mouseLocation.flipped
    }

    private func deliver(_ event: NSEvent) {
        if let onDeliverEvent {
            onDeliverEvent(event)
        } else {
            super.sendEvent(event)
        }
    }

    private func cancelPendingRightClick() {
        pendingRightClick?.task.cancel()
        pendingRightClick = nil
    }

    private func resetPointerState() {
        cancelPendingRightClick()
        isTakingRightClick = false
        if case .holdingForKey(_, let observer, let timeout) = pointerState {
            if let observer {
                NotificationCenter.default.removeObserver(observer)
            }
            timeout.cancel()
        }
        pointerState = .idle
    }

    private func sendHeldEvents() {
        guard case .holdingForKey(let events, let observer, let timeout) = pointerState else {
            return
        }
        if let observer {
            NotificationCenter.default.removeObserver(observer)
        }
        timeout.cancel()
        pointerState = .idle
        guard isVisible else {
            return
        }
        for event in events {
            deliver(event)
        }
    }
}

/// Serves bundled drawing assets directly from disk so WebKit caches draw.js bytecode and avoids
/// copying the 8 MB script into an inline HTML string on every load.
private final class DrawingSchemeHandler: NSObject, WKURLSchemeHandler {
    private let folder: URL
    private static let mimeTypes = [
        "draw.html": "text/html; charset=utf-8",
        "draw.js": "application/javascript; charset=utf-8",
        "draw.css": "text/css; charset=utf-8",
    ]

    init(folder: URL) {
        self.folder = folder
    }

    func webView(_ webView: WKWebView, start urlSchemeTask: any WKURLSchemeTask) {
        guard let url = urlSchemeTask.request.url else {
            urlSchemeTask.didFailWithError(URLError(.badURL))
            return
        }
        let name = url.lastPathComponent
        if let mime = Self.mimeTypes[name],
           let data = try? Data(contentsOf: folder.appendingPathComponent(name), options: .mappedIfSafe),
           let response = HTTPURLResponse(
               url: url, statusCode: 200, httpVersion: "HTTP/1.1",
               headerFields: [
                   "Content-Type": mime,
                   "Content-Length": "\(data.count)",
                   "Cache-Control": "public, max-age=31536000",
               ]
           )
        {
            urlSchemeTask.didReceive(response)
            urlSchemeTask.didReceive(data)
            urlSchemeTask.didFinish()
            return
        }
        let response = HTTPURLResponse(url: url, statusCode: 404, httpVersion: "HTTP/1.1", headerFields: ["Content-Length": "0"])!
        urlSchemeTask.didReceive(response)
        urlSchemeTask.didFinish()
    }

    func webView(_ webView: WKWebView, stop urlSchemeTask: any WKURLSchemeTask) {}
}

/// The first drag after a click on the HUD draws, instead of only taking the keyboard back.
private final class CanvasWebView: WKWebView {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        true
    }
}
