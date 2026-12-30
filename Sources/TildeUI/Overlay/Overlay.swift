import AppKit
import Combine
import QuartzCore

/// Transparent window that receives hover, click and drag while annotating: one per screen
/// above everything, or, for a session limited to one window, one the size of that window
/// ordered just above it, so windows brought in front of it cover it too.
final class OverlayWindow: FloatingPanel, AnnotationSurface {
    static let overlayLevel = NSWindow.Level(rawValue: NSWindow.Level.popUpMenu.rawValue + 1)

    /// On one window, ordered just above it, instead of on a whole screen.
    let isWindowSized: Bool
    private weak var controller: AnnotationController?
    private var isTakingRightClick = false

    override var staysWhileInactive: Bool { true }

    /// Whether the overlay takes the pointer; without it, clicks and moves go to the windows
    /// under it, and it only draws. With it, the pointer still goes to Tilde's own windows, such
    /// as Settings, where they are the topmost window.
    var takesInput = true {
        didSet {
            guard takesInput != oldValue else {
                return
            }
            passThrough.isActive = takesInput
            acceptsMouseMovedEvents = takesInput
            if !takesInput {
                let overlay = contentView as? OverlayView
                overlay?.resetInteraction()
            }
            contentView?.updateTrackingAreas()
        }
    }
    private let passThrough = PointerPassThrough()

    /// `frame` in AppKit screen coordinates.
    init(frame: CGRect, level: NSWindow.Level, isWindowSized: Bool, controller: AnnotationController) {
        self.isWindowSized = isWindowSized
        self.controller = controller
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        // A window's overlay stays on that window's Space; screen overlays show on every Space.
        configureBorderlessChrome(
            level: level,
            collectionBehavior: isWindowSized ? [.fullScreenAuxiliary, .ignoresCycle] : NSPanel.chromeCollectionBehavior
        )
        acceptsMouseMovedEvents = true
        // Fully transparent windows let clicks through unless this is set explicitly.
        ignoresMouseEvents = false
        setFrame(frame, display: false)
        let view = OverlayView(controller: controller)
        contentView = view
        // Esc and ⌘↩ reach the view only when it is the first responder.
        makeFirstResponder(view)

        passThrough.window = self
        passThrough.takesPointerSync = { [weak controller] point in
            controller?.picker.windows.isOverTildeWindow(point) != true
        }
        passThrough.onWentThrough = { [weak controller] _ in
            controller?.mouseExited()
        }
        passThrough.isActive = true
    }

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .rightMouseDown:
            if PointerPassThrough.isRepostedRightClick(event) {
                return
            }
            let point = convertPoint(toScreen: event.locationInWindow).flipped
            let overNoteCard = (contentView as? OverlayView)?.isOverNoteCard(at: point) == true
            if controller?.takesRightClick(at: point, isOverNoteCard: overNoteCard) == true {
                isTakingRightClick = true
                InputLog.clickTaken(window: "overlay", event: event, mode: controller?.mode.logLabel ?? "unknown")
                super.sendEvent(event)
            } else {
                isTakingRightClick = false
                PointerPassThrough.passThroughRightClick(event, at: point)
            }
            return
        case .rightMouseDragged:
            if isTakingRightClick {
                super.sendEvent(event)
            }
            return
        case .rightMouseUp:
            if isTakingRightClick {
                isTakingRightClick = false
                super.sendEvent(event)
            }
            return
        case .leftMouseDown, .otherMouseDown:
            InputLog.clickTaken(window: "overlay", event: event, mode: controller?.mode.logLabel ?? "unknown")
        default:
            break
        }
        super.sendEvent(event)
    }

    override func orderOut(_ sender: Any?) {
        isTakingRightClick = false
        (contentView as? OverlayView)?.resetInteraction()
        super.orderOut(sender)
    }

    override func sessionDidDeactivate() {
        isTakingRightClick = false
        (contentView as? OverlayView)?.resetInteraction()
    }

    override func close() {
        isTakingRightClick = false
        passThrough.isActive = false
        (contentView as? OverlayView)?.resetInteraction()
        super.close()
    }

    /// Close (⌘W) acts on the key window. On Tilde's browser that is often this overlay, a
    /// child window with no close button, so Close goes to the browser.
    override func performClose(_ sender: Any?) {
        guard let parent else {
            super.performClose(sender)
            return
        }
        parent.performClose(sender)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        if item.action == #selector(performClose(_:)), let parent {
            return parent.validateUserInterfaceItem(item)
        }
        return super.validateUserInterfaceItem(item)
    }

    /// Covers exactly the frame it is given, also under the menu bar, like the window it is on.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Draws the hover highlight, drafts with numbered markers, the pending target and the drag
/// rectangle. Uses a flipped coordinate space so Quartz rects map by a plain offset.
final class OverlayView: NSView {
    private enum DragState {
        case idle
        case pending(start: CGPoint)
        case dragging(start: CGPoint, rect: CGRect)

        var rect: CGRect? {
            if case .dragging(_, let rect) = self { return rect }
            return nil
        }
    }

    private let controller: AnnotationController
    private var subscriptions: [AnyCancellable] = []
    private var dragState: DragState = .idle
    /// The part of the view that the highlight covered when the view was last drawn.
    private var drawnHighlight: CGRect?
    private var hoveredMarker: Draft.ID?
    private var handCursorTimer: Timer?
    /// Where the comment cards of the browser's page notes are, in view coordinates, for clicks.
    private var noteCards: [(id: Draft.ID, rect: CGRect)] = []
    private struct HighlightCache {
        let rect: CGRect
        let lines: [String]
        let isDrag: Bool
        let bounds: CGRect
        let region: CGRect
    }
    private var cachedHighlight: HighlightCache?
    private struct HighlightMotion {
        static let duration: CFTimeInterval = 0.14
        let from: CGRect
        let to: CGRect
        let startedAt: CFTimeInterval

        func rect(at now: CFTimeInterval) -> (rect: CGRect, isDone: Bool) {
            let progress = min(1, max(0, (now - startedAt) / Self.duration))
            let eased = 1 - pow(1 - progress, 3)
            let rect = CGRect(
                x: from.minX + (to.minX - from.minX) * eased,
                y: from.minY + (to.minY - from.minY) * eased,
                width: from.width + (to.width - from.width) * eased,
                height: from.height + (to.height - from.height) * eased
            )
            return (rect, progress >= 1)
        }
    }
    private struct CachedLabel {
        let lines: [String]
        let text: NSAttributedString
        let size: CGSize
    }
    private var cachedLabel: CachedLabel?
    private static let labelAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 10.5, weight: .medium),
        .foregroundColor: NSColor.white,
    ]
    private static let markerAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 11, weight: .bold),
        .foregroundColor: NSColor.white,
    ]
    private static let markerShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 6
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        return shadow
    }()
    private static let whiteCardShadow: NSShadow = {
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 12
        shadow.shadowOffset = NSSize(width: 0, height: -2)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.18)
        return shadow
    }()
    private static let commentCardFont = NSFont.systemFont(ofSize: 12, weight: .medium)
    private static let commentCardAttributes: [NSAttributedString.Key: Any] = {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byWordWrapping
        return [
            .font: commentCardFont,
            .foregroundColor: NSColor(white: 0.12, alpha: 1),
            .paragraphStyle: paragraph,
        ]
    }()
    private static let tooltipAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.systemFont(ofSize: 12, weight: .medium),
        .foregroundColor: NSColor(white: 0.12, alpha: 1),
    ]
    private var highlightMotion: HighlightMotion?
    private var animatedHighlightRect: CGRect?
    private var highlightDisplayLink: CADisplayLink?

    init(controller: AnnotationController) {
        self.controller = controller
        super.init(frame: .zero)
        // What the overlay draws: the notes and the flow, the target of the open comment, the
        // window the session is limited to, the browser's notes, which move with its page, and
        // the notes' places, which change on their own.
        let changes = [
            controller.objectWillChange, controller.commentBox.objectWillChange, controller.scope.objectWillChange,
            controller.browser.objectWillChange, controller.tracker.objectWillChange,
        ]
        subscriptions = [
            Publishers.MergeMany(changes)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.needsDisplay = true },
            // Browser anchor/selection changes only need an overlay repaint when the notes panel is hidden or selection changed.
            controller.browser.overlay.$anchorRects
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    if let self, !self.controller.browser.showsNotes {
                        self.needsDisplay = true
                    }
                },
            controller.browser.overlay.$selectedNote
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.needsDisplay = true },
            // The hover highlight changes at the pointer's rate, on a view the size of a screen.
            controller.hoverPicker.highlight.objectWillChange
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in self?.highlightChanged() },
        ]
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas {
            removeTrackingArea(area)
        }
        // Without input the overlay only draws: no hover, cursor or enter and exit.
        guard (window as? OverlayWindow)?.takesInput == true else {
            return
        }
        addTrackingArea(NSTrackingArea(rect: bounds, options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate], owner: self))
    }

    override func cursorUpdate(with event: NSEvent) {
        let point = NSEvent.mouseLocation.flipped
        updateCursor(at: point, marker: controller.tracker.label(at: point), source: "cursorUpdate")
    }

    /// The only place that sets the cursor while annotating: an arrow over the HUD and
    /// outside a scoped window, a crosshair elsewhere. Over the comment box and the preview it sets nothing,
    /// so their text fields keep the text cursor.
    private func updateCursor(at point: CGPoint, marker: Draft.ID?, source: String) {
        let cursor: NSCursor?
        if controller.isOverTextPanel(point) {
            cursor = nil
        } else if controller.isOverPanel(point) || controller.previewCard.id != nil || !controller.allows(point) {
            cursor = .arrow
        } else if marker != nil {
            cursor = .pointingHand
        } else {
            cursor = .crosshair
        }

        if CursorDebug.isEnabled {
            let target = cursor.map(CursorDebug.name(of:)) ?? "none"
            CursorDebug.log.notice("overlay \(self.window?.windowNumber ?? 0, privacy: .public) \(source, privacy: .public) at \(Int(point.x), privacy: .public),\(Int(point.y), privacy: .public) wants \(target, privacy: .public)")
        }
        if cursor == .pointingHand {
            holdHandCursor()
        } else {
            stopHandCursor()
        }
        if let cursor, NSCursor.current != cursor {
            cursor.set()
        }
    }

    /// The app in front can set its own cursor, and `NSCursor.current` does not tell: the hand
    /// is set again for as long as the pointer is on a label.
    func stopHandCursor() {
        handCursorTimer?.invalidate()
        handCursorTimer = nil
    }

    func resetInteraction() {
        stopHandCursor()
        resetHighlightAnimation()
        if case .dragging = dragState {
            dragState = .idle
            needsDisplay = true
        } else {
            dragState = .idle
        }
    }

    func isOverNoteCard(at point: CGPoint) -> Bool {
        let viewPoint = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        return noteCards.contains { $0.rect.contains(viewPoint) }
    }

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil {
            resetInteraction()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    private func holdHandCursor() {
        NSCursor.pointingHand.set()
        guard handCursorTimer == nil else {
            return
        }
        let timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] timer in
            MainActor.assumeIsolated {
                guard let self, self.window?.isVisible == true, (self.window as? OverlayWindow)?.takesInput == true,
                      self.controller.tracker.label(at: NSEvent.mouseLocation.flipped) != nil
                else {
                    timer.invalidate()
                    self?.handCursorTimer = nil
                    return
                }
                NSCursor.pointingHand.set()
            }
        }
        timer.tolerance = 0.05
        handCursorTimer = timer
    }

    // MARK: - Events

    /// Quartz screen point of an event. Converts through the event's own window: a moved
    /// event can belong to another overlay's window, and this window would give a wrong point.
    private func screenPoint(_ event: NSEvent) -> CGPoint {
        guard let window = event.window ?? window else {
            return .zero
        }
        return window.convertPoint(toScreen: event.locationInWindow).flipped
    }

    /// Origin of this screen in Quartz coordinates; subtract it to get view coordinates.
    private var origin: CGPoint {
        window?.frame.flipped.origin ?? .zero
    }

    override func mouseMoved(with event: NSEvent) {
        let point = screenPoint(event)
        let marker = controller.tracker.label(at: point)
        updateCursor(at: point, marker: marker, source: "mouseMoved")
        if marker != hoveredMarker {
            hoveredMarker = marker
            needsDisplay = true
        }
        controller.mouseMoved(to: point)
    }

    override func scrollWheel(with event: NSEvent) {
        controller.scroll(event, at: screenPoint(event))
    }

    override func mouseEntered(with event: NSEvent) {
        controller.makeOverlayKey()
    }

    override func mouseExited(with event: NSEvent) {
        stopHandCursor()
        controller.mouseExited()
    }

    override func mouseDown(with event: NSEvent) {
        guard !controller.isDrawing else {
            return
        }
        dragState = .pending(start: screenPoint(event))
    }

    override func mouseDragged(with event: NSEvent) {
        let start: CGPoint
        let isDragging: Bool
        switch dragState {
        case .idle:
            return
        case .pending(let s):
            start = s
            isDragging = false
        case .dragging(let s, _):
            start = s
            isDragging = true
        }
        let point = screenPoint(event)
        let rect = CGRect(x: min(start.x, point.x), y: min(start.y, point.y), width: abs(point.x - start.x), height: abs(point.y - start.y))
        if isDragging || rect.width > 6 || rect.height > 6 {
            dragState = .dragging(start: start, rect: rect)
            highlightChanged()
        }
    }

    override func mouseUp(with event: NSEvent) {
        if case .idle = dragState {
            return
        }
        let finishedRect = dragState.rect
        defer {
            dragState = .idle
            resetHighlightAnimation()
            needsDisplay = true
        }

        let point = screenPoint(event)
        let viewPoint = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        if let rect = finishedRect, rect.width >= 8, rect.height >= 8 {
            controller.dragEnded(with: rect)
        } else if let id = controller.tracker.label(at: point) {
            controller.preview(id)
        } else if let card = noteCards.last(where: { $0.rect.contains(viewPoint) }) {
            controller.showNoteInPanel(card.id)
        } else {
            controller.click(at: screenPoint(event))
        }
    }

    override func keyDown(with event: NSEvent) {
        if !controller.handleKey(event, in: .overlay(hoveredNote: hoveredMarker)) {
            super.keyDown(with: event)
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let blue = NSColor.tildeBlue

        // An inactive session shows only its saved notes.
        let isActive = FloatingPanel.isSessionActive

        // A window-sized overlay outlines its window; Tilde's browser has its dark frame.
        // In recording mode, outline the chosen screen too.
        if controller.scope.window != nil, !controller.scope.isBrowser, (window as? OverlayWindow)?.isWindowSized == true {
            let outline = NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 10, yRadius: 10)
            outline.lineWidth = 2
            blue.withAlphaComponent(0.6).setStroke()
            outline.stroke()
        } else if isActive, controller.isRecordMode, !controller.isPickingWindow,
                  (window as? OverlayWindow)?.isWindowSized == false,
                  case .screen(let display) = controller.clipSource,
                  window?.screen?.displayID == display
        {
            let outline = NSBezierPath(rect: bounds.insetBy(dx: 2, dy: 2))
            outline.lineWidth = 4
            blue.withAlphaComponent(0.6).setStroke()
            outline.stroke()
        } else if isActive, controller.isRecordMode, !controller.isPickingWindow,
                  !controller.areaSelection.isOpen,
                  (window as? OverlayWindow)?.isWindowSized == false,
                  case .area(let area) = controller.clipSource,
                  (window?.screen?.displayID ?? area.displayID) == area.displayID
        {
            let local = area.rect.offsetBy(dx: -origin.x, dy: -origin.y)
            if local.intersects(bounds) {
                drawRecordedArea(local, isReady: controller.recording == .ready, isRecording: controller.recording == .recording, dimensions: area.rect.size)
            }
        }

        // Notes on a web page in Tilde's browser are drawn by the browser, attached to their
        // elements, so they scroll with the page; the overlay's marks would stay behind.
        drawNotes(in: dirtyRect)

        if isActive, let pending = controller.commentBox.pending {
            let rect = pending.frame.offsetBy(dx: -origin.x, dy: -origin.y)
            let isRegion: Bool
            if case .region = pending.target {
                isRegion = true
            } else {
                isRegion = false
            }
            if pending.drawingIDs.isEmpty {
                drawRect(rect, fill: blue.withAlphaComponent(0.08), stroke: blue, dashed: isRegion)
            }
            drawMarker(controller.drafts.count + 1, at: pending.marker)
        }

        if isActive, let highlight {
            let rect = highlight.isDrag ? highlight.rect : (animatedHighlightRect ?? highlight.rect)
            let region = region(for: rect, lines: highlight.lines, isDrag: highlight.isDrag)
            if region.intersects(dirtyRect) {
                drawRect(rect, fill: blue.withAlphaComponent(highlight.isDrag ? 0.1 : 0.08), stroke: blue, dashed: highlight.isDrag)
                drawLabel(highlight.lines, near: rect)
            }
            drawnHighlight = region
        } else {
            drawnHighlight = nil
        }

        // Page notes show their comment already.
        if isActive, let id = hoveredMarker, let draft = controller.drafts.first(where: { $0.id == id }), !controller.commentBox.isOpen,
           !controller.tracker.pageNotes.contains(where: { $0.draft.id == id })
        {
            if let marker = controller.tracker.marker(of: draft) {
                drawTooltip(Self.commentText(draft), at: marker)
            }
        }
    }

    /// The drag rectangle with its size, or else the hover highlight with its details, in view
    /// coordinates. It is the one thing on the overlay that changes at the pointer's rate.
    private var highlight: (rect: CGRect, lines: [String], isDrag: Bool)? {
        if let rect = dragState.rect {
            return (rect.offsetBy(dx: -origin.x, dy: -origin.y), ["\(Int(rect.width))×\(Int(rect.height))"], true)
        }
        if let hover = controller.hover {
            return (hover.frame.offsetBy(dx: -origin.x, dy: -origin.y), hover.details, false)
        }
        return nil
    }

    /// The part of the view that the highlight covers: its outline and its label, in whole
    /// points with 1 pt around them for the smoothing of the edges.
    var highlightRegion: CGRect? {
        guard let highlight else {
            cachedHighlight = nil
            return nil
        }
        return region(for: highlight.rect, lines: highlight.lines, isDrag: highlight.isDrag)
    }

    private func measuredLabel(for lines: [String]) -> CachedLabel {
        if let cached = cachedLabel, cached.lines == lines {
            return cached
        }
        let text = NSAttributedString(string: lines.joined(separator: "\n"), attributes: Self.labelAttributes)
        let measured = CachedLabel(lines: lines, text: text, size: text.size())
        cachedLabel = measured
        return measured
    }

    private func region(for rect: CGRect, lines: [String], isDrag: Bool) -> CGRect {
        if let cached = cachedHighlight, cached.rect == rect, cached.lines == lines,
           cached.isDrag == isDrag, cached.bounds == bounds
        {
            return cached.region
        }
        // The outline is 1 pt outside the rectangle, and half of its 1.5 pt line is outside that.
        let outline = rect.insetBy(dx: -2, dy: -2)
        let label = labelBox(size: measuredLabel(for: lines).size, near: rect)
        let region = outline.union(label).insetBy(dx: -1, dy: -1).integral
        cachedHighlight = HighlightCache(rect: rect, lines: lines, isDrag: isDrag, bounds: bounds, region: region)
        return region
    }

    func resetHighlightAnimation() {
        stopHighlightAnimation()
        animatedHighlightRect = nil
    }

    private func stopHighlightAnimation() {
        highlightMotion = nil
        highlightDisplayLink?.invalidate()
        highlightDisplayLink = nil
    }

    /// The highlight is another one: smoothly glides hover transitions over 140 ms and redraws
    /// only the old and new highlight regions.
    private func highlightChanged() {
        guard FloatingPanel.isSessionActive, let highlight else {
            resetHighlightAnimation()
            invalidateHighlight(next: nil)
            return
        }
        if highlight.isDrag {
            resetHighlightAnimation()
            invalidateHighlight(next: region(for: highlight.rect, lines: highlight.lines, isDrag: true))
            return
        }

        let target = highlight.rect
        let canAnimate = window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        guard canAnimate, let current = animatedHighlightRect, current != target else {
            stopHighlightAnimation()
            animatedHighlightRect = target
            invalidateHighlight(next: region(for: target, lines: highlight.lines, isDrag: false))
            return
        }

        if highlightMotion?.to != target {
            highlightMotion = HighlightMotion(from: current, to: target, startedAt: CACurrentMediaTime())
            if highlightDisplayLink == nil {
                let link = displayLink(target: self, selector: #selector(stepHighlightAnimation))
                link.add(to: .main, forMode: .common)
                highlightDisplayLink = link
            }
        }
        invalidateHighlight(next: region(for: current, lines: highlight.lines, isDrag: false))
    }

    @objc private func stepHighlightAnimation() {
        guard let motion = highlightMotion, window?.isVisible == true, FloatingPanel.isSessionActive,
              let highlight, !highlight.isDrag
        else {
            resetHighlightAnimation()
            invalidateHighlight(next: nil)
            return
        }
        let (rect, isDone) = motion.rect(at: CACurrentMediaTime())
        animatedHighlightRect = rect
        invalidateHighlight(next: region(for: rect, lines: highlight.lines, isDrag: false))
        if isDone {
            stopHighlightAnimation()
        }
    }

    private func invalidateHighlight(next: CGRect?) {
        for region in [drawnHighlight, next] {
            if let region, region.intersects(bounds) {
                setNeedsDisplay(region)
            }
        }
    }

    private static func commentText(_ draft: Draft) -> String {
        draft.annotation.comment.isEmpty ? "(no comment)" : draft.annotation.comment
    }

    /// Every note not on a web page in Tilde's browser (those the browser draws, unless its
    /// notes panel is hidden), back window first: a note is drawn, then cleared where windows
    /// in front of its window cover it, so a window in front hides the notes behind it.
    private func drawNotes(in dirtyRect: NSRect) {
        let drafts = controller.drafts
        guard !drafts.isEmpty else {
            noteCards.removeAll(keepingCapacity: true)
            return
        }
        struct Note {
            let number: Int
            let draft: Draft
            let frame: CGRect
            let marker: CGPoint
            let window: Int?
            let isOnPage: Bool
        }
        let viewOrigin = origin
        let hiddenWindows = controller.tracker.hiddenWindows
        let selectedNote = controller.browser.selectedNote
        var notes: [Note] = []
        notes.reserveCapacity(drafts.count)
        for (index, draft) in drafts.enumerated() where draft.anchor == nil {
            if let sourceWindow = draft.sourceWindow, hiddenWindows.contains(sourceWindow) {
                continue
            }
            // Notes on elements in other apps follow them, and hide while out of view.
            guard let frame = controller.tracker.frame(of: draft), let marker = controller.tracker.marker(of: draft) else {
                continue
            }
            let localMarker = CGRect(x: marker.x - viewOrigin.x - 24, y: marker.y - viewOrigin.y - 24, width: 48, height: 48)
            let showsBox = hoveredMarker == draft.id || selectedNote == draft.id
            if showsBox {
                let localFrame = frame.offsetBy(dx: -viewOrigin.x, dy: -viewOrigin.y)
                if !localFrame.insetBy(dx: -4, dy: -4).union(localMarker).intersects(dirtyRect) {
                    continue
                }
            } else if !localMarker.intersects(dirtyRect) {
                continue
            }
            notes.append(Note(number: index + 1, draft: draft, frame: frame, marker: marker, window: draft.sourceWindow, isOnPage: false))
        }
        let browserWindow = controller.browser.windowNumber
        if browserWindow.map({ !hiddenWindows.contains($0) }) ?? true {
            let pageNotes = controller.tracker.pageNotes
            for note in pageNotes {
                notes.append(Note(number: note.number, draft: note.draft, frame: note.frame, marker: note.marker, window: browserWindow, isOnPage: true))
            }
        }
        guard !notes.isEmpty else {
            noteCards.removeAll(keepingCapacity: true)
            return
        }
        if notes.count > 1 {
            let windowDepth = controller.tracker.windowDepth
            notes.sort { (windowDepth[$0.window ?? -1] ?? 0) > (windowDepth[$1.window ?? -1] ?? 0) }
        }

        noteCards.removeAll(keepingCapacity: true)
        for note in notes {
            let localFrame = note.frame.offsetBy(dx: -viewOrigin.x, dy: -viewOrigin.y)
            let localMarker = CGRect(x: note.marker.x - viewOrigin.x - 24, y: note.marker.y - viewOrigin.y - 24, width: 48, height: 48)
            let showsBox = hoveredMarker == note.draft.id || selectedNote == note.draft.id
            // Once made, a note is only its number; its box shows on hover or selection.
            if showsBox {
                drawNote(note.draft, frame: localFrame)
            }
            if localMarker.intersects(dirtyRect) {
                drawMarker(note.number, at: note.marker)
            }
            if note.isOnPage {
                let anchor = CGPoint(x: note.marker.x - viewOrigin.x, y: note.marker.y - viewOrigin.y)
                let card = drawCommentCard(Self.commentText(note.draft), beside: anchor, element: localFrame, avoiding: noteCards.map(\.rect), maxLines: 3)
                noteCards.append((note.draft.id, card))
            }
            for cover in note.window.flatMap({ controller.tracker.windowCovers[$0] }) ?? [] {
                let localCover = cover.offsetBy(dx: -viewOrigin.x, dy: -viewOrigin.y)
                if localCover.intersects(dirtyRect) {
                    NSColor.clear.setFill()
                    localCover.fill(using: .copy)
                }
            }
        }
    }

    /// A note's outline: dashed and lightly filled for a region, a light line for an element.
    private func drawNote(_ draft: Draft, frame rect: CGRect) {
        let blue = NSColor.tildeBlue
        if case .region = draft.annotation.target {
            drawRect(rect, fill: blue.withAlphaComponent(0.06), stroke: blue.withAlphaComponent(0.7), dashed: true)
        } else {
            drawRect(rect, fill: .clear, stroke: blue.withAlphaComponent(0.35), dashed: false)
        }
    }

    private func drawRecordedArea(_ local: CGRect, isReady: Bool, isRecording: Bool, dimensions: CGSize) {
        let frame = local.insetBy(dx: -1, dy: -1)
        let dash: [CGFloat] = [6, 4]
        if isReady {
            let halo = NSBezierPath(rect: frame.insetBy(dx: -1, dy: -1))
            halo.lineWidth = 1
            NSColor.white.withAlphaComponent(0.35).setStroke()
            halo.stroke()

            let border = NSBezierPath(rect: frame)
            border.lineWidth = 2
            border.setLineDash(dash, count: dash.count, phase: 0)
            NSColor.tildeBlue.withAlphaComponent(0.85).setStroke()
            border.stroke()

            let arm: CGFloat = 10
            let corners = NSBezierPath()
            corners.lineWidth = 2.5
            corners.lineCapStyle = .round
            corners.move(to: CGPoint(x: frame.minX, y: frame.minY + arm))
            corners.line(to: CGPoint(x: frame.minX, y: frame.minY))
            corners.line(to: CGPoint(x: frame.minX + arm, y: frame.minY))

            corners.move(to: CGPoint(x: frame.maxX - arm, y: frame.minY))
            corners.line(to: CGPoint(x: frame.maxX, y: frame.minY))
            corners.line(to: CGPoint(x: frame.maxX, y: frame.minY + arm))

            corners.move(to: CGPoint(x: frame.minX, y: frame.maxY - arm))
            corners.line(to: CGPoint(x: frame.minX, y: frame.maxY))
            corners.line(to: CGPoint(x: frame.minX + arm, y: frame.maxY))

            corners.move(to: CGPoint(x: frame.maxX - arm, y: frame.maxY))
            corners.line(to: CGPoint(x: frame.maxX, y: frame.maxY))
            corners.line(to: CGPoint(x: frame.maxX, y: frame.maxY - arm))

            NSColor.tildeBlue.setStroke()
            corners.stroke()

            drawLabel(["\(Int(dimensions.width.rounded())) × \(Int(dimensions.height.rounded()))"], near: local)
        } else {
            let border = NSBezierPath(rect: frame)
            border.lineWidth = 1.5
            border.setLineDash(dash, count: dash.count, phase: 0)
            let color = isRecording ? NSColor.systemRed.withAlphaComponent(0.75) : NSColor.tildeBlue.withAlphaComponent(0.6)
            color.setStroke()
            border.stroke()
        }
    }

    private func drawRect(_ rect: CGRect, fill: NSColor, stroke: NSColor, dashed: Bool) {
        let path = NSBezierPath(roundedRect: rect.insetBy(dx: -1, dy: -1), xRadius: 3, yRadius: 3)
        fill.setFill()
        path.fill()
        stroke.setStroke()
        path.lineWidth = 1.5
        if dashed {
            path.setLineDash([5, 3], count: 2, phase: 0)
        }
        path.stroke()
    }

    private func drawMarker(_ number: Int, at point: CGPoint) {
        let center = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        let circle = NSRect(x: center.x - 10, y: center.y - 10, width: 20, height: 20)

        NSGraphicsContext.saveGraphicsState()
        Self.markerShadow.set()
        NSColor.tildeBlue.setFill()
        NSBezierPath(ovalIn: circle).fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.setStroke()
        let ring = NSBezierPath(ovalIn: circle.insetBy(dx: 0.75, dy: 0.75))
        ring.lineWidth = 1.5
        ring.stroke()

        let text = NSAttributedString(string: "\(number)", attributes: Self.markerAttributes)
        let size = text.size()
        text.draw(at: NSPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    /// Dark monospaced label above the highlight, or below it near the top of the screen.
    private func drawLabel(_ lines: [String], near rect: CGRect) {
        let measured = measuredLabel(for: lines)
        let box = labelBox(size: measured.size, near: rect)

        NSColor.tildeInk.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        measured.text.draw(at: NSPoint(x: box.minX + 7, y: box.minY + 4))
    }

    /// Where a highlight's label goes, kept inside the view.
    private func labelBox(size: CGSize, near rect: CGRect) -> NSRect {
        var box = NSRect(x: rect.minX, y: rect.minY - size.height - 14, width: size.width + 14, height: size.height + 8)
        if box.minY < 4 {
            box.origin.y = rect.maxY + 6
        }
        box.origin.x = min(max(box.minX, 4), bounds.width - box.width - 4)
        box.origin.y = min(max(box.minY, 4), bounds.height - box.height - 4)
        return box
    }

    /// A note's comment in the tooltip's card, at most `maxLines` lines and 240 pt wide, right
    /// of its marker, or left of the element when there is no room; moved down below cards in
    /// `avoiding`. Returns where it was drawn.
    private func drawCommentCard(_ comment: String, beside anchor: CGPoint, element: CGRect, avoiding placed: [CGRect], maxLines: Int) -> CGRect {
        let font = Self.commentCardFont
        let text = NSAttributedString(string: comment, attributes: Self.commentCardAttributes)
        let lineHeight = ceil(font.ascender - font.descender + font.leading)
        let limit = NSSize(width: 240, height: lineHeight * CGFloat(maxLines))
        let size = text.boundingRect(with: limit, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine]).size
        let width = ceil(size.width) + 24
        let height = min(ceil(size.height), limit.height) + 16

        var box = NSRect(x: anchor.x + 16, y: anchor.y - height / 2, width: width, height: height)
        if box.maxX > bounds.width - 4 {
            box.origin.x = element.minX - 16 - width
        }
        box.origin.x = max(box.minX, 4)
        while let overlap = placed.first(where: { $0.insetBy(dx: 0, dy: -3).intersects(box) }) {
            box.origin.y = overlap.maxY + 6
        }

        drawWhiteCard(box)
        text.draw(with: NSRect(x: box.minX + 12, y: box.minY + 8, width: box.width - 24, height: box.height - 16), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        return box
    }

    private func drawTooltip(_ comment: String, at point: CGPoint) {
        let text = NSAttributedString(string: String(comment.prefix(140)), attributes: Self.tooltipAttributes)
        let size = text.boundingRect(with: NSSize(width: 280, height: 200), options: [.usesLineFragmentOrigin]).size
        let anchor = CGPoint(x: point.x - origin.x, y: point.y - origin.y)
        let box = NSRect(x: anchor.x + 16, y: anchor.y - size.height / 2 - 8, width: ceil(size.width) + 24, height: ceil(size.height) + 16)

        drawWhiteCard(box)
        text.draw(with: NSRect(x: box.minX + 12, y: box.minY + 8, width: ceil(size.width), height: ceil(size.height)), options: [.usesLineFragmentOrigin])
    }

    private func drawWhiteCard(_ box: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        Self.whiteCardShadow.set()
        let radius = min(12, box.height / 2)
        NSColor.white.setFill()
        NSBezierPath(roundedRect: box, xRadius: radius, yRadius: radius).fill()
        NSGraphicsContext.restoreGraphicsState()
    }
}
