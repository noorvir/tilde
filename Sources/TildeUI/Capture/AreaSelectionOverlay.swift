import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Owns the per-screen dimmed cutout panels used to drag, move and resize a recording area.
@MainActor
final class AreaSelectionController {
    private(set) var state = AreaSelectionState()
    private var panels: [AreaSelectionPanel] = []
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?

    var onConfirm: (ScreenArea) -> Void = { _ in }
    var onRecord: (ScreenArea) -> Void = { _ in }
    var onCancel: () -> Void = {}
    var onKey: (NSEvent) -> Bool = { _ in false }
    var isOverPanel: (CGPoint) -> Bool = { _ in false }
    /// Preferred display for the empty-state hint (typically the HUD's or pointer's display).
    var hintDisplayID: () -> CGDirectDisplayID? = { nil }

    var isOpen: Bool {
        !panels.isEmpty
    }

    deinit {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
    }

    func open(initial: ScreenArea?) {
        close()
        state = AreaSelectionState(selection: initial.flatMap { ScreenArea.resolve($0) })
        buildPanels()
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        makeKey()
    }

    func close() {
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
            self.screenObserver = nil
        }
        for panel in panels {
            panel.close()
        }
        panels = []
        state.drag = nil
        state.draftRect = nil
        NSCursor.arrow.set()
    }

    func makeKey() {
        let pointer = NSEvent.mouseLocation
        let target = panels.first(where: { $0.frame.contains(pointer) }) ?? panels.first
        target?.makeKey()
    }

    func screensChanged() {
        guard isOpen else {
            return
        }
        state.revalidate(in: DisplayBounds.active)
        for panel in panels {
            panel.close()
        }
        panels = []
        buildPanels()
        makeKey()
    }

    fileprivate func mouseDown(at point: CGPoint, on display: DisplayBounds) {
        state.mouseDown(at: point, display: display)
        refreshPanels()
    }

    fileprivate func mouseDragged(to point: CGPoint, on display: DisplayBounds) {
        state.mouseDragged(to: point, display: display)
        refreshPanels()
    }

    fileprivate func mouseUp(on display: DisplayBounds) {
        state.mouseUp(display: display)
        refreshPanels()
    }

    fileprivate func confirm() {
        guard state.canConfirm, let selection = state.selection else {
            return
        }
        onConfirm(selection)
    }

    fileprivate func record() {
        guard state.canConfirm, let selection = state.selection else {
            return
        }
        onRecord(selection)
    }

    fileprivate func cancel() {
        onCancel()
    }

    fileprivate func showsHint(on displayID: CGDirectDisplayID) -> Bool {
        guard state.displayed == nil else {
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
        refreshPanels()
    }

    private func refreshPanels() {
        for panel in panels {
            panel.selectionView.refresh()
        }
    }
}

/// Full-screen non-activating panel for area selection. Hides automatically when session goes inactive.
private final class AreaSelectionPanel: FloatingPanel, AnnotationSurface {
    let selectionView: AreaSelectionView

    init(frame: CGRect, display: DisplayBounds, controller: AreaSelectionController) {
        selectionView = AreaSelectionView(display: display, controller: controller)
        super.init(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        configureBorderlessChrome(level: OverlayWindow.overlayLevel, collectionBehavior: NSPanel.chromeCollectionBehavior)
        acceptsMouseMovedEvents = true
        ignoresMouseEvents = false
        setFrame(frame, display: false)
        contentView = selectionView
        makeFirstResponder(selectionView)
    }

    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }
}

/// Draws the dimmed cutout, selection border, 8 resize handles, live W×H badge and floating action bar.
private final class AreaSelectionView: NSView {
    private let display: DisplayBounds
    private unowned let controller: AreaSelectionController
    private let actionBar: FirstMouseHostingView<AreaActionBar>
    private static let actionBarShadowInset: CGFloat = 14

    init(display: DisplayBounds, controller: AreaSelectionController) {
        self.display = display
        self.controller = controller
        let bar = AreaActionBar(
            onRecord: { [weak controller] in controller?.record() },
            onConfirm: { [weak controller] in controller?.confirm() },
            onCancel: { [weak controller] in controller?.cancel() }
        )
        actionBar = FirstMouseHostingView(rootView: bar)
        super.init(frame: .zero)
        actionBar.isHidden = true
        addSubview(actionBar)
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
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect, .cursorUpdate],
            owner: self
        ))
    }

    override func layout() {
        super.layout()
        syncActionBar()
    }

    func refresh() {
        syncActionBar()
        needsDisplay = true
    }

    private var localDisplayedRect: CGRect? {
        guard let displayed = controller.state.displayed, displayed.displayID == display.displayID else {
            return nil
        }
        return displayed.rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
    }

    private var actionBarPillFrame: CGRect {
        actionBar.frame.insetBy(dx: Self.actionBarShadowInset, dy: Self.actionBarShadowInset)
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        let local = convert(point, from: superview)
        guard bounds.contains(local) else {
            return nil
        }
        if !actionBar.isHidden, actionBarPillFrame.contains(local) {
            return super.hitTest(point)
        }
        return self
    }

    private func syncActionBar() {
        guard controller.state.canConfirm,
              let selection = controller.state.selection,
              selection.displayID == display.displayID
        else {
            actionBar.isHidden = true
            return
        }
        let localRect = selection.rect.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        let size = actionBar.fittingSize
        let pad = Self.actionBarShadowInset
        let pillWidth = size.width - 2 * pad
        let pillHeight = size.height - 2 * pad
        let gap: CGFloat = 12
        let margin: CGFloat = 12

        let pillX = min(max(localRect.midX - pillWidth / 2, margin), max(margin, bounds.width - pillWidth - margin))
        let pillY: CGFloat
        if localRect.maxY + gap + pillHeight <= bounds.height - margin {
            pillY = localRect.maxY + gap
        } else if localRect.minY - gap - pillHeight >= margin {
            pillY = localRect.minY - gap - pillHeight
        } else {
            pillY = min(max(localRect.maxY - pillHeight - 16, margin), max(margin, bounds.height - pillHeight - margin))
        }

        actionBar.frame = NSRect(x: pillX - pad, y: pillY - pad, width: size.width, height: size.height)
        actionBar.isHidden = false
    }

    // MARK: - Input

    private func screenPoint(_ event: NSEvent) -> CGPoint {
        guard let window = event.window ?? window else {
            return .zero
        }
        return window.convertPoint(toScreen: event.locationInWindow).flipped
    }

    override func cursorUpdate(with event: NSEvent) {
        updateCursor(at: NSEvent.mouseLocation.flipped)
    }

    override func mouseEntered(with event: NSEvent) {
        window?.makeKey()
        updateCursor(at: screenPoint(event))
    }

    override func mouseMoved(with event: NSEvent) {
        updateCursor(at: screenPoint(event))
    }

    override func mouseDown(with event: NSEvent) {
        let viewPoint = convert(event.locationInWindow, from: nil)
        if !actionBar.isHidden, actionBarPillFrame.contains(viewPoint) {
            return
        }
        let point = screenPoint(event)
        controller.mouseDown(at: point, on: display)
        updateCursor(at: point)
    }

    override func mouseDragged(with event: NSEvent) {
        let point = screenPoint(event)
        controller.mouseDragged(to: point, on: display)
        updateCursor(at: point)
    }

    override func mouseUp(with event: NSEvent) {
        controller.mouseUp(on: display)
        updateCursor(at: screenPoint(event))
    }

    override func keyDown(with event: NSEvent) {
        let key = Int(event.keyCode)
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if key == kVK_Escape {
            controller.cancel()
            return
        }
        if modifiers.isEmpty, key == kVK_Return || key == kVK_ANSI_KeypadEnter {
            if controller.state.canConfirm {
                controller.confirm()
            }
            return
        }
        if !controller.onKey(event) {
            super.keyDown(with: event)
        }
    }

    private func updateCursor(at point: CGPoint) {
        let desired: NSCursor
        let viewPoint = CGPoint(x: point.x - display.frame.minX, y: point.y - display.frame.minY)
        if controller.isOverPanel(point) {
            desired = .arrow
        } else if !actionBar.isHidden, actionBarPillFrame.contains(viewPoint) {
            desired = .arrow
        } else if let drag = controller.state.drag {
            switch drag {
            case .creating: desired = .crosshair
            case .moving: desired = .closedHand
            case .resizing(_, let handle, _): desired = cursor(for: handle)
            }
        } else {
            switch controller.state.hitTest(at: point, on: display.displayID) {
            case .handle(let handle): desired = cursor(for: handle)
            case .interior: desired = .openHand
            case .outside: desired = .crosshair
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

        if let localRect {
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
        } else if controller.showsHint(on: display.displayID) {
            drawEmptyHint()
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
        let actionBarIsAbove = !actionBar.isHidden && actionBarPillFrame.midY < rect.minY
        var x = rect.midX - boxWidth / 2
        var y = rect.minY - boxHeight - 8
        if y < 8 || actionBarIsAbove {
            x = rect.minX + 8
            y = rect.minY + 8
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

/// Compact floating pill shown below a selected area with Record, Use area and Cancel actions.
private struct AreaActionBar: View {
    let onRecord: () -> Void
    let onConfirm: () -> Void
    let onCancel: () -> Void

    var body: some View {
        let size = HUDAccessory.size
        HStack(spacing: size.scaled(6)) {
            AreaRecordButton(action: onRecord)
            PillTextButton(title: "Use area", key: "↩", isDestructive: false, action: onConfirm)
                .help("Select area")
                .accessibilityHint("Select area")
            PillTextButton(title: "Cancel", key: "esc", isDestructive: false, action: onCancel)
                .help("Cancel area selection")
                .accessibilityHint("Cancel area selection")
        }
        .pillInsets(size)
        .pill()
        .padding(14)
        .environment(\.colorScheme, .dark)
    }
}

private struct AreaRecordButton: View {
    let action: () -> Void
    @Environment(\.pillSize) private var pillSize
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: pillSize.scaled(5)) {
                Image(systemName: "record.circle")
                    .font(.system(size: pillSize.font(12), weight: .semibold))
                    .foregroundStyle(Color.red)
                Text("Record")
                    .font(.system(size: pillSize.font(12.5), weight: .semibold))
                    .foregroundStyle(.white.opacity(0.95))
            }
            .padding(.horizontal, pillSize.scaled(12))
            .frame(height: pillSize.scaled(28))
            .background(Capsule().fill(Color.red.opacity(isHovered ? 0.28 : 0.18)))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help("Record selected area")
        .accessibilityLabel("Record")
        .accessibilityHint("Record selected area")
    }
}
