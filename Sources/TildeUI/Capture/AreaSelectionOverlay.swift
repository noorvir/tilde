import AppKit
import Carbon.HIToolbox

/// Owns the per-screen dimmed cutout panels for selecting and recording a screen area.
/// All windows belong to Tilde's process and are excluded from ScreenCaptureKit.
@MainActor
final class AreaSelectionController {
    enum Presentation: Equatable {
        /// Overlay panels are closed.
        case closed
        /// Explicit area-picking mode ("Select screen area"): full-screen drag creation across all
        /// displays while still letting the user move/resize any seeded selection.
        case selecting(ScreenArea?)
        /// Record-ready mode on an `.area` source: dimmed cutout, 8 resize handles, edge move grip,
        /// and W×H badge. Once a selection exists, clicks inside and outside pass through to apps behind.
        case adjustable(ScreenArea?)
        /// Click-through dimmed cutout while recording or paused.
        case recording(ScreenArea, isRecording: Bool)

        var isOpen: Bool {
            self != .closed
        }

        var isInteractive: Bool {
            switch self {
            case .selecting, .adjustable: true
            case .closed, .recording: false
            }
        }

        var allowsCreateAnywhere: Bool {
            if case .selecting = self {
                return true
            }
            return false
        }
    }

    private(set) var state = AreaSelectionState()
    private(set) var presentation: Presentation = .closed

    private var panels: [AreaSelectionPanel] = []

    /// Starts recording the selected area on Return / Record shortcut while the panel is key.
    var onRecord: (ScreenArea) -> Void = { _ in }
    /// Called on mouse-up after a drag/move/resize commits a valid selection so callers persist immediately.
    var onAreaChanged: (ScreenArea) -> Void = { _ in }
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
    var takesRightClick: (CGPoint) -> Bool = { _ in false }
    var modeLabel: () -> String = { "area" }
    /// Preferred display for the empty-state hint (typically the HUD's or pointer's display).
    var hintDisplayID: () -> CGDirectDisplayID? = { nil }

    var isOpen: Bool {
        presentation.isOpen
    }

    var isInteractive: Bool {
        presentation.isInteractive
    }

    /// Presents or updates the dimmed cutout overlay and floating action pill in place.
    func present(_ next: Presentation) {
        if case .closed = next {
            close()
            return
        }
        let previous = presentation
        if previous == next, !panels.isEmpty {
            return
        }
        presentation = next

        switch (previous, next) {
        case (.selecting, .selecting):
            // Keep any in-progress replacement drag while staying in `.selecting`.
            break
        case (_, .selecting(let seed)):
            state = AreaSelectionState(selection: seed.flatMap { ScreenArea.resolve($0) })
        case (.adjustable, .adjustable(let seed)):
            if state.drag == nil, let seed, state.selection != seed {
                state.selection = ScreenArea.resolve(seed) ?? seed
            }
        case (_, .adjustable(let seed)):
            state = AreaSelectionState(selection: seed.flatMap { ScreenArea.resolve($0) })
        case (_, .recording(let area, _)):
            state = AreaSelectionState(selection: ScreenArea.resolve(area) ?? area)
        case (_, .closed):
            return
        }

        if panels.isEmpty {
            buildPanels()
        }

        let interactive = next.isInteractive
        if !previous.isOpen || previous.isInteractive != interactive {
            for panel in panels {
                panel.setInteractive(interactive)
            }
        }

        refreshPanels()

        if interactive {
            if !previous.isInteractive {
                makeKey()
            }
        } else {
            NSCursor.arrow.set()
            if previous.isInteractive {
                onRelinquishKey()
            }
        }
    }

    func close() {
        let wasOpen = presentation.isOpen || !panels.isEmpty
        presentation = .closed
        for panel in panels {
            panel.close()
        }
        panels = []
        state.drag = nil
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
        let currentPanels = panels.map(\.display)
        if currentPanels == displays {
            return
        }
        let previous = previousDisplays.isEmpty ? currentPanels : previousDisplays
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
        switch state.hitTest(at: point, on: displayID) {
        case .handle, .move:
            return true
        case .interior, .outside:
            return false
        }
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

    func record() {
        guard presentation.isInteractive, state.canConfirm, let selection = state.selection else {
            return
        }
        onRecord(selection)
    }

    func cancel() {
        onCancel()
    }

    func cancelDrag() {
        guard state.drag != nil else {
            return
        }
        state.drag = nil
        refreshPanels()
    }

    func showsHint(on displayID: CGDirectDisplayID) -> Bool {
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
    }

    private func refreshPanels() {
        for panel in panels {
            panel.syncPassThrough()
            panel.selectionView.needsDisplay = true
        }
    }
}

/// Full-screen non-activating panel for the dimmed cutout. Uses `PointerPassThrough` so once an
/// area is selected, clicks inside and outside pass through to apps behind while resize handles
/// stay interactive; during recording the entire panel is click-through.
private final class AreaSelectionPanel: FloatingPanel, AnnotationSurface {
    let display: DisplayBounds
    let selectionView: AreaSelectionView
    private weak var areaController: AreaSelectionController?
    private let passThrough = PointerPassThrough()
    private var isTakingRightClick = false

    init(frame: CGRect, display: DisplayBounds, controller: AreaSelectionController) {
        self.display = display
        self.areaController = controller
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

    override func sendEvent(_ event: NSEvent) {
        switch event.type {
        case .rightMouseDown:
            if PointerPassThrough.isRepostedRightClick(event) {
                return
            }
            let point = convertPoint(toScreen: event.locationInWindow).flipped
            if areaController?.takesRightClick(point) == true {
                isTakingRightClick = true
                InputLog.clickTaken(window: "area", event: event, mode: areaController?.modeLabel() ?? "area")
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
            InputLog.clickTaken(window: "area", event: event, mode: areaController?.modeLabel() ?? "area")
        default:
            break
        }
        super.sendEvent(event)
    }

    override func orderOut(_ sender: Any?) {
        isTakingRightClick = false
        passThrough.isActive = false
        areaController?.cancelDrag()
        super.orderOut(sender)
    }

    override func sessionDidDeactivate() {
        isTakingRightClick = false
        passThrough.isActive = false
        areaController?.cancelDrag()
    }

    override func close() {
        isTakingRightClick = false
        passThrough.isActive = false
        areaController?.cancelDrag()
        super.close()
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}
