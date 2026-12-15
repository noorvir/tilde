import AppKit
import Carbon.HIToolbox

/// Owns the per-screen dimmed cutout panels and floating action pill for selecting and recording
/// a screen area. All windows belong to Tilde's process and are excluded from ScreenCaptureKit.
@MainActor
final class AreaSelectionController {
    enum Presentation: Equatable {
        /// Overlay panels are closed.
        case closed
        /// Explicit area-picking mode ("Select screen area"): full-screen drag creation across all
        /// displays while still letting the user move/resize any seeded selection.
        case selecting(ScreenArea?)
        /// Record-ready mode on an `.area` source: dimmed cutout, 8 resize handles, W×H badge,
        /// draggable Record / Cancel pill. Once a selection exists, clicks inside and outside pass
        /// through to apps behind.
        case adjustable(ScreenArea?)
        /// Click-through dimmed cutout while recording/paused with Pause/Resume + Stop pill.
        case recording(ScreenArea, AreaActionBar.Mode)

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

    enum ActionBarPlacement: Equatable {
        case hidden
        case above
        case below
        case insideBottom
    }

    private(set) var state = AreaSelectionState()
    private(set) var presentation: Presentation = .closed
    private(set) var actionBarPlacement: ActionBarPlacement = .hidden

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
    /// Visible HUD + accessory bar rect in Quartz screen coordinates, so the pill avoids overlapping it.
    var hudAvoidRect: () -> CGRect? = { nil }
    /// Preferred display for the empty-state hint (typically the HUD's or pointer's display).
    var hintDisplayID: () -> CGDirectDisplayID? = { nil }
    /// Notifies observers (such as onboarding tour pulse placement) when the floating pill updates.
    var onLayoutChanged: () -> Void = {}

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
        let wasOpen = presentation.isOpen || !panels.isEmpty || actionBarPanel != nil
        presentation = .closed
        actionBarPanel?.close()
        actionBarPanel = nil
        actionBarPlacement = .hidden
        for panel in panels {
            panel.close()
        }
        panels = []
        state.drag = nil
        if wasOpen {
            NSCursor.arrow.set()
            onLayoutChanged()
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

    private func pillMoveChanged(to point: CGPoint) {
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

    private func pillMoveEnded() {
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

    func record() {
        guard presentation.isInteractive, state.canConfirm, let selection = state.selection else {
            return
        }
        onRecord(selection)
    }

    func cancel() {
        onCancel()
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
        if actionBarPanel == nil {
            let panel = AreaActionBarPanel()
            panel.callbacks.onRecord = { [weak self] in self?.record() }
            panel.callbacks.onCancel = { [weak self] in self?.cancel() }
            panel.callbacks.onTogglePause = { [weak self] in self?.onTogglePause() }
            panel.callbacks.onStop = { [weak self] in self?.onStop() }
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
        onLayoutChanged()
    }

    private func syncActionBarPanel() {
        guard let actionBarPanel else {
            actionBarPlacement = .hidden
            return
        }
        let activeSelection: ScreenArea?
        let barMode: AreaActionBar.Mode
        switch presentation {
        case .closed:
            activeSelection = nil
            barMode = .adjustable
        case .selecting, .adjustable:
            if case .moving = state.drag {
                activeSelection = state.selection
            } else {
                activeSelection = state.canConfirm ? state.selection : nil
            }
            barMode = .adjustable
        case .recording(let area, let mode):
            activeSelection = state.selection ?? area
            barMode = mode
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

        let avoid = hudAvoidRect()?.insetBy(dx: -gap, dy: -gap)
        let aboveRect = CGRect(x: pillX, y: selection.rect.minY - gap - pillHeight, width: pillWidth, height: pillHeight)
        let belowRect = CGRect(x: pillX, y: selection.rect.maxY + gap, width: pillWidth, height: pillHeight)

        let pillY: CGFloat
        if aboveRect.minY >= display.frame.minY + margin, !(avoid?.intersects(aboveRect) ?? false) {
            pillY = aboveRect.minY
            actionBarPlacement = .above
        } else if belowRect.maxY <= display.frame.maxY - margin, !(avoid?.intersects(belowRect) ?? false) {
            pillY = belowRect.minY
            actionBarPlacement = .below
        } else {
            let minPillY = display.frame.minY + margin
            let maxPillY = max(minPillY, display.frame.maxY - pillHeight - margin)
            pillY = min(max(selection.rect.maxY - pillHeight - 14, minPillY), maxPillY)
            actionBarPlacement = .insideBottom
        }

        let targetFrame = CGRect(x: pillX - pad, y: pillY - pad, width: size.width, height: size.height).flipped
        if actionBarPanel.frame != targetFrame {
            actionBarPanel.setFrame(targetFrame, display: true)
        }
        if !actionBarPanel.isVisible {
            actionBarPanel.orderFrontRegardless()
        }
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
