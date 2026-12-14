import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Owns the per-screen dimmed cutout panels and floating action pill for selecting and recording
/// a screen area. All windows belong to Tilde's process and are excluded from ScreenCaptureKit.
@MainActor
final class AreaSelectionController {
    enum ClipPhase: Equatable {
        case starting
        case recording
        case paused
        case finishing
    }

    enum Presentation: Equatable {
        /// Explicit area-picking mode ("Select screen area"): full-screen drag creation across all
        /// displays while still letting the user move/resize any seeded selection.
        case selecting(ScreenArea?)
        /// Record-ready mode on an `.area` source: dimmed cutout, 8 resize handles, W×H badge,
        /// draggable Record / Cancel pill. Once a selection exists, clicks inside and outside pass
        /// through to apps behind.
        case adjustable(ScreenArea?)
        /// Click-through dimmed cutout while recording/paused with Pause/Resume + Stop pill.
        case recording(ScreenArea, ClipPhase)

        var isInteractive: Bool {
            switch self {
            case .selecting, .adjustable: true
            case .recording: false
            }
        }

        var allowsCreateAnywhere: Bool {
            if case .selecting = self {
                return true
            }
            return false
        }
    }

    fileprivate enum ActionBarPlacement: Equatable {
        case hidden
        case above
        case below
        case insideTop
    }

    private(set) var state = AreaSelectionState()
    private(set) var presentation: Presentation = .adjustable(nil)
    fileprivate private(set) var actionBarPlacement: ActionBarPlacement = .hidden

    private var panels: [AreaSelectionPanel] = []
    private var actionBarPanel: AreaActionBarPanel?

    /// Starts recording the selected area from `.adjustable` mode.
    var onRecord: (ScreenArea) -> Void = { _ in }
    /// Called on mouse-up after a drag/move/resize commits a valid selection so callers persist immediately.
    var onAreaChanged: (ScreenArea) -> Void = { _ in }
    /// Pauses or resumes an active recording.
    var onTogglePause: () -> Void = {}
    /// Stops and saves an active recording.
    var onStop: () -> Void = {}
    /// Leaves area mode / cancels selection.
    var onCancel: () -> Void = {}
    var onKey: (NSEvent) -> Bool = { _ in false }
    /// Whether `event` matches the user's configured Record / Pause-or-resume shortcut.
    var matchesRecordShortcut: (NSEvent) -> Bool = { event in
        Int(event.keyCode) == kVK_Space && event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty
    }
    /// Called when leaving interactive mode (e.g. starting recording) so another Tilde window takes key focus.
    var onRelinquishKey: () -> Void = {}
    var isOverPanel: (CGPoint) -> Bool = { _ in false }
    /// Preferred display for the empty-state hint (typically the HUD's or pointer's display).
    var hintDisplayID: () -> CGDirectDisplayID? = { nil }

    var isOpen: Bool {
        !panels.isEmpty
    }

    var isInteractive: Bool {
        isOpen && presentation.isInteractive
    }

    /// Presents or updates the dimmed cutout overlay and floating action pill in place.
    func present(_ next: Presentation) {
        let wasOpen = isOpen
        let wasInteractive = presentation.isInteractive
        let wasSelecting = presentation.allowsCreateAnywhere
        presentation = next

        switch next {
        case .selecting(let seed):
            // Seed only when entering `.selecting`; later syncs must not overwrite a user's
            // newly dragged replacement selection with the old committed source.
            if !wasOpen || !wasSelecting {
                state = AreaSelectionState(selection: seed.flatMap { ScreenArea.resolve($0) })
            }
        case .adjustable(let seed):
            if !wasOpen || !wasInteractive || wasSelecting {
                state = AreaSelectionState(selection: seed.flatMap { ScreenArea.resolve($0) })
            } else if state.drag == nil, let seed, state.selection != seed {
                state.selection = ScreenArea.resolve(seed) ?? seed
            }
        case .recording(let area, _):
            state = AreaSelectionState(selection: ScreenArea.resolve(area) ?? area)
        }

        if panels.isEmpty {
            buildPanels()
        }

        let interactive = next.isInteractive
        for panel in panels {
            panel.setInteractive(interactive)
        }

        refreshPanels()

        if interactive {
            if !wasOpen || !wasInteractive {
                makeKey()
            }
        } else {
            NSCursor.arrow.set()
            if wasInteractive {
                onRelinquishKey()
            }
        }
    }

    func close() {
        let wasOpen = isOpen || actionBarPanel != nil
        actionBarPanel?.close()
        actionBarPanel = nil
        actionBarPlacement = .hidden
        for panel in panels {
            panel.close()
        }
        panels = []
        state.drag = nil
        state.draftRect = nil
        if wasOpen {
            NSCursor.arrow.set()
        }
    }

    func makeKey() {
        guard isInteractive else {
            return
        }
        let pointer = NSEvent.mouseLocation
        let target = panels.first(where: { $0.frame.contains(pointer) }) ?? panels.first
        target?.makeKey()
    }

    /// Rebuilds panels and translates any live selection once across a display change, driven by
    /// `AnnotationController.screensChanged()` so display-local translation never runs twice.
    func screensChanged(from previousDisplays: [DisplayBounds], to displays: [DisplayBounds]) {
        guard isOpen else {
            return
        }
        let previous = previousDisplays.isEmpty ? panels.map(\.display) : previousDisplays
        state.revalidate(from: previous, to: displays)
        for panel in panels {
            panel.close()
        }
        panels = []
        buildPanels()
        let interactive = presentation.isInteractive
        for panel in panels {
            panel.setInteractive(interactive)
        }
        refreshPanels()
        if interactive {
            makeKey()
        }
    }

    /// Whether `AreaSelectionPanel` on `displayID` takes pointer events at `point` (Quartz global
    /// points): always in explicit `.selecting` mode, during an active drag, or before an area
    /// exists; in `.adjustable` record-ready mode, only on resize handles so clicks inside and
    /// outside pass straight through to apps behind.
    fileprivate func takesPointer(at point: CGPoint, on displayID: CGDirectDisplayID) -> Bool {
        guard presentation.isInteractive else {
            return false
        }
        if presentation.allowsCreateAnywhere {
            return true
        }
        if let drag = state.drag {
            return drag.displayID == displayID
        }
        guard let selection = state.selection else {
            return true
        }
        guard selection.displayID == displayID else {
            return false
        }
        if case .handle = state.hitTest(at: point, on: displayID) {
            return true
        }
        return false
    }

    func mouseDown(at point: CGPoint, on display: DisplayBounds) {
        guard presentation.isInteractive else {
            return
        }
        state.mouseDown(at: point, display: display)
        refreshPanels()
    }

    func mouseDragged(to point: CGPoint, on display: DisplayBounds) {
        guard presentation.isInteractive else {
            return
        }
        state.mouseDragged(to: point, display: display)
        refreshPanels()
    }

    func mouseUp(on display: DisplayBounds) {
        guard presentation.isInteractive else {
            return
        }
        state.mouseUp(display: display)
        refreshPanels()
        if let selection = state.selection {
            onAreaChanged(selection)
        }
    }

    fileprivate func pillMoveChanged(to point: CGPoint) {
        guard presentation.isInteractive,
              let selection = state.selection,
              let display = panels.first(where: { $0.display.displayID == selection.displayID })?.display
        else {
            return
        }
        if state.drag == nil {
            state.beginMoving(at: point, display: display)
            NSCursor.closedHand.set()
        }
        state.mouseDragged(to: point, display: display)
        refreshPanels()
    }

    fileprivate func pillMoveEnded() {
        guard presentation.isInteractive,
              case .moving(let displayID, _, _) = state.drag,
              let display = panels.first(where: { $0.display.displayID == displayID })?.display
        else {
            return
        }
        state.mouseUp(display: display)
        NSCursor.arrow.set()
        refreshPanels()
        if let selection = state.selection {
            onAreaChanged(selection)
        }
    }

    fileprivate func record() {
        guard presentation.isInteractive, state.canConfirm, let selection = state.selection else {
            return
        }
        onRecord(selection)
    }

    fileprivate func cancel() {
        onCancel()
    }

    fileprivate func showsHint(on displayID: CGDirectDisplayID) -> Bool {
        guard presentation.isInteractive, state.displayed == nil else {
            return false
        }
        let preferred = hintDisplayID() ?? NSScreen.main?.displayID ?? DisplayBounds.active.first?.displayID
        return preferred == displayID
    }

    private func buildPanels() {
        panels = NSScreen.screens.compactMap { screen in
            guard let displayID = screen.displayID else {
                return nil
            }
            let bounds = DisplayBounds(displayID: displayID, frame: screen.frame.flipped)
            return AreaSelectionPanel(frame: screen.frame, display: bounds, controller: self)
        }
        for panel in panels {
            panel.orderFrontRegardless()
        }
        if actionBarPanel == nil {
            let panel = AreaActionBarPanel()
            panel.callbacks.onRecord = { [weak self] in
                guard let self else { return }
                switch self.presentation {
                case .selecting, .adjustable: self.record()
                case .recording: self.onTogglePause()
                }
            }
            panel.callbacks.onSecondary = { [weak self] in
                guard let self else { return }
                switch self.presentation {
                case .selecting, .adjustable: self.cancel()
                case .recording: self.onStop()
                }
            }
            panel.callbacks.onDragChanged = { [weak self] in
                self?.pillMoveChanged(to: NSEvent.mouseLocation.flipped)
            }
            panel.callbacks.onDragEnded = { [weak self] in
                self?.pillMoveEnded()
            }
            panel.callbacks.isDragging = { [weak self] in
                if case .moving = self?.state.drag {
                    return true
                }
                return false
            }
            actionBarPanel = panel
        }
    }

    private func refreshPanels() {
        syncActionBarPanel()
        for panel in panels {
            panel.syncPassThrough()
            panel.selectionView.needsDisplay = true
        }
    }

    private func syncActionBarPanel() {
        guard let actionBarPanel else {
            actionBarPlacement = .hidden
            return
        }
        let activeSelection: ScreenArea?
        let barMode: AreaActionBar.Mode
        switch presentation {
        case .selecting, .adjustable:
            if case .moving = state.drag {
                activeSelection = state.selection
            } else {
                activeSelection = state.canConfirm ? state.selection : nil
            }
            barMode = .adjustable
        case .recording(let area, let phase):
            activeSelection = state.selection ?? area
            switch phase {
            case .starting: barMode = .starting
            case .recording: barMode = .recording
            case .paused: barMode = .paused
            case .finishing: barMode = .finishing
            }
        }

        guard let selection = activeSelection,
              let display = panels.first(where: { $0.display.displayID == selection.displayID })?.display
        else {
            actionBarPlacement = .hidden
            actionBarPanel.orderOut(nil)
            return
        }

        let size = actionBarPanel.setMode(barMode)
        let pad = AreaActionBar.shadowInset
        let pillWidth = size.width - 2 * pad
        let pillHeight = size.height - 2 * pad
        let gap = HUDAccessory.gap
        let margin: CGFloat = 12

        let minPillX = display.frame.minX + margin
        let maxPillX = max(minPillX, display.frame.maxX - pillWidth - margin)
        let pillX = min(max(selection.rect.midX - pillWidth / 2, minPillX), maxPillX)

        let pillY: CGFloat
        if selection.rect.minY - gap - pillHeight >= display.frame.minY + margin {
            pillY = selection.rect.minY - gap - pillHeight
            actionBarPlacement = .above
        } else if selection.rect.maxY + gap + pillHeight <= display.frame.maxY - margin {
            pillY = selection.rect.maxY + gap
            actionBarPlacement = .below
        } else {
            let minPillY = display.frame.minY + margin
            let maxPillY = max(minPillY, display.frame.maxY - pillHeight - margin)
            pillY = min(max(selection.rect.minY + 14, minPillY), maxPillY)
            actionBarPlacement = .insideTop
        }

        let quartzFrame = CGRect(x: pillX - pad, y: pillY - pad, width: size.width, height: size.height)
        actionBarPanel.setFrame(quartzFrame.flipped, display: true)
        actionBarPanel.orderFrontRegardless()
        actionBarPanel.syncPassThrough()
    }
}

/// Full-screen non-activating panel for the dimmed cutout. Uses `PointerPassThrough` so once an
/// area is selected, clicks inside and outside pass through to apps behind while resize handles
/// stay interactive; during recording the entire panel is click-through.
private final class AreaSelectionPanel: FloatingPanel, AnnotationSurface {
    let display: DisplayBounds
    let selectionView: AreaSelectionView
    private let passThrough = PointerPassThrough()

    init(frame: CGRect, display: DisplayBounds, controller: AreaSelectionController) {
        self.display = display
        selectionView = AreaSelectionView(display: display, controller: controller)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureBorderlessChrome(level: OverlayWindow.overlayLevel, collectionBehavior: NSPanel.chromeCollectionBehavior)
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        setFrame(frame, display: false)
        contentView = selectionView
        makeFirstResponder(selectionView)

        passThrough.window = self
        passThrough.takesPointerSync = { [weak controller, displayID = display.displayID] point in
            controller?.takesPointer(at: point, on: displayID) == true
        }
        passThrough.onCameBack = { [weak self] point in
            self?.selectionView.updateCursor(at: point)
        }
        passThrough.onWentThrough = { [weak controller] _ in
            if controller?.state.drag == nil {
                NSCursor.arrow.set()
            }
        }
    }

    func setInteractive(_ interactive: Bool) {
        acceptsMouseMovedEvents = interactive
        passThrough.isActive = interactive
        selectionView.updateTrackingAreas()
    }

    func syncPassThrough() {
        passThrough.update()
    }

    override func orderOut(_ sender: Any?) {
        passThrough.isActive = false
        super.orderOut(sender)
    }

    override func close() {
        passThrough.isActive = false
        super.close()
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Stable callback holder so `AreaActionBar` never replaces its root view mid-drag.
@MainActor
private final class AreaActionBarCallbacks {
    var onRecord: () -> Void = {}
    var onSecondary: () -> Void = {}
    var onDragChanged: () -> Void = {}
    var onDragEnded: () -> Void = {}
    var isDragging: () -> Bool = { false }
}

/// Separate floating panel for the compact area action pill so it remains clickable even while
/// the full-screen dimmed cutout panels pass clicks through. Uses `PointerPassThrough` so
/// transparent shadow padding never blocks clicks or resize handles behind it.
private final class AreaActionBarPanel: FloatingPanel, TildeChromeWindow {
    static let level = NSWindow.Level(rawValue: OverlayWindow.overlayLevel.rawValue + 1)

    let callbacks = AreaActionBarCallbacks()
    private let hosting: AreaActionBarHostingView
    private let passThrough = PointerPassThrough()
    private var currentMode: AreaActionBar.Mode?
    private var cachedSize: CGSize = .zero

    init() {
        hosting = AreaActionBarHostingView(rootView: AreaActionBar(mode: .adjustable, callbacks: callbacks))
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureBorderlessChrome(level: Self.level, collectionBehavior: NSPanel.chromeCollectionBehavior)
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        contentView = hosting
        passThrough.window = self
        passThrough.takesPointerSync = { [weak self] point in
            guard let self else { return false }
            return self.callbacks.isDragging() || self.containsChrome(point.flipped)
        }
    }

    override var canBecomeKey: Bool { false }

    override func orderFrontRegardless() {
        super.orderFrontRegardless()
        passThrough.isActive = true
    }

    override func orderOut(_ sender: Any?) {
        passThrough.isActive = false
        super.orderOut(sender)
    }

    override func close() {
        passThrough.isActive = false
        super.close()
    }

    func setMode(_ mode: AreaActionBar.Mode) -> CGSize {
        if currentMode != mode || cachedSize == .zero {
            currentMode = mode
            hosting.rootView = AreaActionBar(mode: mode, callbacks: callbacks)
            hosting.layoutSubtreeIfNeeded()
            cachedSize = hosting.fittingSize
        }
        return cachedSize
    }

    func syncPassThrough() {
        passThrough.update()
    }

    func containsChrome(_ point: NSPoint) -> Bool {
        isVisible && frame.insetBy(dx: AreaActionBar.shadowInset, dy: AreaActionBar.shadowInset).contains(point)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

private final class AreaActionBarHostingView: NSHostingView<AreaActionBar> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.insetBy(dx: AreaActionBar.shadowInset, dy: AreaActionBar.shadowInset).contains(local) else {
            return nil
        }
        return super.hitTest(point)
    }
}

/// Draws the dimmed cutout, selection border, resize handles (when adjustable) and live W×H badge.
private final class AreaSelectionView: NSView {
    private let display: DisplayBounds
    private unowned let controller: AreaSelectionController

    init(display: DisplayBounds, controller: AreaSelectionController) {
        self.display = display
        self.controller = controller
        super.init(frame: .zero)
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
        guard controller.presentation.isInteractive else {
            return
        }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self
        ))
    }

    private var localDisplayedRect: CGRect? {
        guard let displayed = controller.state.displayed, displayed.displayID == display.displayID else {
            return nil
        }
        return displayed.rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    }

    // MARK: - Input

    private func screenPoint(_ event: NSEvent) -> CGPoint {
        guard let window = event.window ?? window else {
            return .zero
        }
        return window.convertPoint(toScreen: event.locationInWindow).flipped
    }

    override func cursorUpdate(with event: NSEvent) {
        guard controller.presentation.isInteractive else {
            return
        }
        updateCursor(at: NSEvent.mouseLocation.flipped)
    }

    override func mouseEntered(with event: NSEvent) {
        guard controller.presentation.isInteractive else {
            return
        }
        if controller.state.selection == nil {
            window?.makeKey()
        }
        updateCursor(at: screenPoint(event))
    }

    override func mouseMoved(with event: NSEvent) {
        guard controller.presentation.isInteractive else {
            return
        }
        updateCursor(at: screenPoint(event))
    }

    override func mouseDown(with event: NSEvent) {
        guard controller.presentation.isInteractive else {
            return
        }
        let point = screenPoint(event)
        controller.mouseDown(at: point, on: display)
        updateCursor(at: point)
    }

    override func mouseDragged(with event: NSEvent) {
        guard controller.presentation.isInteractive else {
            return
        }
        let point = screenPoint(event)
        controller.mouseDragged(to: point, on: display)
        updateCursor(at: point)
    }

    override func mouseUp(with event: NSEvent) {
        guard controller.presentation.isInteractive else {
            return
        }
        let point = screenPoint(event)
        if controller.state.drag != nil {
            controller.mouseDragged(to: point, on: display)
        }
        controller.mouseUp(on: display)
        updateCursor(at: point)
    }

    override func keyDown(with event: NSEvent) {
        guard controller.presentation.isInteractive else {
            if !controller.onKey(event) {
                super.keyDown(with: event)
            }
            return
        }
        let key = Int(event.keyCode)
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if key == kVK_Escape {
            controller.cancel()
            return
        }
        if modifiers.isEmpty, key == kVK_Return || key == kVK_ANSI_KeypadEnter {
            if controller.state.canConfirm {
                controller.record()
            }
            return
        }
        // Configured Record shortcut confirms and starts recording when idle, and is consumed
        // while a drag/resize is in progress so it never starts capture with a stale rect.
        if controller.matchesRecordShortcut(event) {
            if controller.state.canConfirm {
                controller.record()
            }
            return
        }
        if !controller.onKey(event) {
            super.keyDown(with: event)
        }
    }

    fileprivate func updateCursor(at point: CGPoint) {
        let desired: NSCursor
        if controller.isOverPanel(point) {
            desired = .arrow
        } else if let drag = controller.state.drag {
            switch drag {
            case .creating: desired = .crosshair
            case .moving: desired = .closedHand
            case .resizing(_, let handle, _, _): desired = cursor(for: handle)
            }
        } else if controller.state.selection == nil {
            desired = .crosshair
        } else {
            switch controller.state.hitTest(at: point, on: display.displayID) {
            case .handle(let handle): desired = cursor(for: handle)
            case .interior: desired = controller.presentation.allowsCreateAnywhere ? .openHand : .arrow
            case .outside: desired = controller.presentation.allowsCreateAnywhere ? .crosshair : .arrow
            }
        }
        if NSCursor.current != desired {
            desired.set()
        }
    }

    private func cursor(for handle: AreaSelectionState.Handle) -> NSCursor {
        switch handle {
        case .left, .right:
            return .resizeLeftRight
        case .top, .bottom:
            return .resizeUpDown
        case .topLeft:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topLeft, directions: .all)
            }
            return .crosshair
        case .topRight:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .topRight, directions: .all)
            }
            return .crosshair
        case .bottomLeft:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .bottomLeft, directions: .all)
            }
            return .crosshair
        case .bottomRight:
            if #available(macOS 15.0, *) {
                return .frameResize(position: .bottomRight, directions: .all)
            }
            return .crosshair
        }
    }

    // MARK: - Drawing

    override func draw(_ dirtyRect: NSRect) {
        let localRect = localDisplayedRect

        let dim = NSBezierPath(rect: bounds)
        if let localRect, localRect.width >= 1, localRect.height >= 1 {
            dim.appendRect(localRect)
            dim.windingRule = .evenOdd
        }
        NSColor.black.withAlphaComponent(0.45).setFill()
        dim.fill()

        guard let localRect else {
            if controller.showsHint(on: display.displayID) {
                drawEmptyHint()
            }
            return
        }

        switch controller.presentation {
        case .selecting, .adjustable:
            let isValid = localRect.width >= ScreenArea.minSize.width && localRect.height >= ScreenArea.minSize.height
            if isValid {
                drawSelectionFrame(localRect)
                drawHandles(for: localRect)
            } else if localRect.width >= 2 || localRect.height >= 2 {
                let outline = NSBezierPath(rect: localRect.insetBy(dx: -0.75, dy: -0.75))
                outline.lineWidth = 1.5
                outline.setLineDash([5, 3], count: 2, phase: 0)
                NSColor.white.withAlphaComponent(0.6).setStroke()
                outline.stroke()
            }
            if localRect.width >= 2 && localRect.height >= 2 {
                drawDimensionsBadge(for: localRect)
            }

        case .recording(_, let phase):
            let frame = localRect.insetBy(dx: -1, dy: -1)
            let border = NSBezierPath(rect: frame)
            border.lineWidth = 1.5
            let dash: [CGFloat] = [6, 4]
            border.setLineDash(dash, count: dash.count, phase: 0)
            let color = phase == .recording ? NSColor.systemRed.withAlphaComponent(0.8) : NSColor.tildeBlue.withAlphaComponent(0.65)
            color.setStroke()
            border.stroke()
        }
    }

    private func drawSelectionFrame(_ rect: CGRect) {
        let contrast = NSBezierPath(rect: rect.insetBy(dx: -1.5, dy: -1.5))
        contrast.lineWidth = 1
        NSColor.white.withAlphaComponent(0.35).setStroke()
        contrast.stroke()

        let border = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
        border.lineWidth = 2
        NSColor.tildeBlue.setStroke()
        border.stroke()
    }

    private func drawHandles(for rect: CGRect) {
        let corners = [
            CGPoint(x: rect.minX, y: rect.minY),
            CGPoint(x: rect.maxX, y: rect.minY),
            CGPoint(x: rect.minX, y: rect.maxY),
            CGPoint(x: rect.maxX, y: rect.maxY),
        ]
        for center in corners {
            let circle = NSBezierPath(ovalIn: CGRect(x: center.x - 4, y: center.y - 4, width: 8, height: 8))
            drawHandleShape(circle)
        }

        let horizontalEdges = [
            CGRect(x: rect.midX - 8, y: rect.minY - 2.5, width: 16, height: 5),
            CGRect(x: rect.midX - 8, y: rect.maxY - 2.5, width: 16, height: 5),
        ]
        for bar in horizontalEdges {
            drawHandleShape(NSBezierPath(roundedRect: bar, xRadius: 2.5, yRadius: 2.5))
        }

        let verticalEdges = [
            CGRect(x: rect.minX - 2.5, y: rect.midY - 8, width: 5, height: 16),
            CGRect(x: rect.maxX - 2.5, y: rect.midY - 8, width: 5, height: 16),
        ]
        for bar in verticalEdges {
            drawHandleShape(NSBezierPath(roundedRect: bar, xRadius: 2.5, yRadius: 2.5))
        }
    }

    private func drawHandleShape(_ path: NSBezierPath) {
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.set()
        NSColor.white.setFill()
        path.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.tildeBlue.setStroke()
        path.lineWidth = 1.5
        path.stroke()
    }

    private func drawDimensionsBadge(for rect: CGRect) {
        let label = "\(Int(rect.width.rounded())) × \(Int(rect.height.rounded()))"
        let text = NSAttributedString(string: label, attributes: [
            .font: NSFont.monospacedSystemFont(ofSize: 11, weight: .semibold),
            .foregroundColor: NSColor.white,
        ])
        let size = text.size()
        let boxWidth = ceil(size.width) + 16
        let boxHeight = ceil(size.height) + 8
        let gap = HUDAccessory.gap

        var x = rect.midX - boxWidth / 2
        var y: CGFloat
        switch controller.actionBarPlacement {
        case .above:
            if rect.maxY + gap + boxHeight <= bounds.height - 8 {
                y = rect.maxY + gap
            } else {
                x = rect.minX + 8
                y = rect.maxY - boxHeight - 8
            }
        case .below, .hidden:
            if rect.minY - gap - boxHeight >= 8 {
                y = rect.minY - gap - boxHeight
            } else {
                x = rect.minX + 8
                y = rect.minY + 8
            }
        case .insideTop:
            x = rect.minX + 8
            y = rect.maxY - boxHeight - 8
        }
        x = min(max(x, 8), max(8, bounds.width - boxWidth - 8))
        y = min(max(y, 8), max(8, bounds.height - boxHeight - 8))

        let box = NSRect(x: x, y: y, width: boxWidth, height: boxHeight)
        NSColor.tildeInk.setFill()
        NSBezierPath(roundedRect: box, xRadius: 6, yRadius: 6).fill()
        text.draw(at: NSPoint(x: box.minX + 8, y: box.minY + 4))
    }

    private func drawEmptyHint() {
        let text = NSAttributedString(string: "Drag to select screen area · Esc to cancel", attributes: [
            .font: NSFont.systemFont(ofSize: 13, weight: .medium),
            .foregroundColor: NSColor.white.withAlphaComponent(0.92),
        ])
        let size = text.size()
        let boxWidth = ceil(size.width) + 28
        let boxHeight = ceil(size.height) + 16
        let box = NSRect(
            x: (bounds.width - boxWidth) / 2,
            y: (bounds.height - boxHeight) / 2,
            width: boxWidth,
            height: boxHeight
        )
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 16
        shadow.shadowOffset = NSSize(width: 0, height: -4)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.3)
        shadow.set()
        NSColor.tildeInk.setFill()
        NSBezierPath(roundedRect: box, xRadius: boxHeight / 2, yRadius: boxHeight / 2).fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.12).setStroke()
        let border = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: boxHeight / 2, yRadius: boxHeight / 2)
        border.lineWidth = 1
        border.stroke()
        text.draw(at: NSPoint(x: box.minX + 14, y: box.minY + 8))
    }
}

/// Compact floating pill above a selected area: draggable move grip + Record + Cancel when
/// adjustable, and Pause/Resume + Stop while recording.
private struct AreaActionBar: View {
    enum Mode: Equatable {
        case adjustable
        case starting
        case recording
        case paused
        case finishing
    }

    static let shadowInset: CGFloat = 12

    let mode: Mode
    let callbacks: AreaActionBarCallbacks

    var body: some View {
        let size = HUDAccessory.size
        HStack(spacing: size.scaled(6)) {
            switch mode {
            case .adjustable:
                AreaMoveGrip()
                AreaPillButton(
                    symbol: "record.circle",
                    symbolTint: .red,
                    title: "Record",
                    reserveTitles: ["Record"],
                    isHighlighted: true,
                    help: "Record selected area",
                    action: { callbacks.onRecord() }
                )
                PillTextButton(title: "Cancel", key: "esc", isDestructive: false, action: { callbacks.onSecondary() })
                    .help("Cancel area selection")
                    .accessibilityHint("Cancel area selection")

            case .starting, .recording, .paused, .finishing:
                let isPaused = mode == .paused
                let isBusy = mode == .starting || mode == .finishing
                AreaPillButton(
                    symbol: isPaused ? "play.fill" : "pause.fill",
                    symbolTint: .white.opacity(0.9),
                    title: isPaused ? "Resume" : "Pause",
                    reserveTitles: ["Pause", "Resume"],
                    isHighlighted: false,
                    help: isPaused ? "Resume recording" : "Pause recording",
                    action: { callbacks.onRecord() }
                )
                .disabled(isBusy)

                AreaPillButton(
                    symbol: "stop.fill",
                    symbolTint: .red,
                    title: "Stop",
                    reserveTitles: ["Stop"],
                    isHighlighted: true,
                    help: "Stop recording",
                    action: { callbacks.onSecondary() }
                )
                .disabled(isBusy)
            }
        }
        .pillInsets(size)
        .pill()
        .gesture(
            DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { _ in
                    if mode == .adjustable {
                        callbacks.onDragChanged()
                    }
                }
                .onEnded { _ in
                    if mode == .adjustable {
                        callbacks.onDragEnded()
                    }
                }
        )
        .padding(Self.shadowInset)
        .environment(\.colorScheme, .dark)
    }
}

/// Six-dot move grip at the leading end of the adjustable area pill.
private struct AreaMoveGrip: View {
    @State private var isHovered = false

    var body: some View {
        VStack(spacing: 2.5) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 2.5) {
                    Circle().frame(width: 2.5, height: 2.5)
                    Circle().frame(width: 2.5, height: 2.5)
                }
            }
        }
        .foregroundStyle(.white.opacity(isHovered ? 0.85 : 0.45))
        .padding(.horizontal, 4)
        .frame(height: 24)
        .contentShape(Rectangle())
        .onHover { hovering in
            isHovered = hovering
            if hovering {
                NSCursor.openHand.set()
            } else {
                NSCursor.arrow.set()
            }
        }
        .help("Drag to move area")
        .accessibilityLabel("Move area")
    }
}

private struct AreaPillButton: View {
    let symbol: String
    let symbolTint: Color
    let title: String
    let reserveTitles: [String]
    let isHighlighted: Bool
    let help: String
    let action: () -> Void

    @Environment(\.pillSize) private var pillSize
    @Environment(\.isEnabled) private var isEnabled
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            ZStack {
                ForEach(reserveTitles, id: \.self) { reserved in
                    label(symbol: symbol, title: reserved).hidden()
                }
                label(symbol: symbol, title: title)
            }
            .padding(.horizontal, pillSize.scaled(12))
            .frame(height: pillSize.scaled(28))
            .background(Capsule().fill(background))
            .opacity(isEnabled ? 1 : 0.45)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(title)
        .accessibilityHint(help)
    }

    private func label(symbol: String, title: String) -> some View {
        HStack(spacing: pillSize.scaled(5)) {
            Image(systemName: symbol)
                .font(.system(size: pillSize.font(12), weight: .semibold))
                .foregroundStyle(symbolTint)
            Text(title)
                .font(.system(size: pillSize.font(12.5), weight: .semibold))
                .foregroundStyle(.white.opacity(0.95))
        }
    }

    private var background: Color {
        if isHighlighted {
            return Color.red.opacity(isHovered && isEnabled ? 0.28 : 0.18)
        }
        return .white.opacity(isHovered && isEnabled ? 0.16 : 0.09)
    }
}
