import AppKit
import Carbon.HIToolbox

/// Draws the dimmed cutout, selection border, resize handles (when adjustable), and live W×H badge.
@MainActor
final class AreaSelectionView: NSView {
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

    func updateCursor(at point: CGPoint) {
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
            case .move: desired = .openHand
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
        case .closed:
            break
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

        case .recording(_, let isRecording):
            let frame = localRect.insetBy(dx: -1, dy: -1)
            let border = NSBezierPath(rect: frame)
            border.lineWidth = 1.5
            let dash: [CGFloat] = [6, 4]
            border.setLineDash(dash, count: dash.count, phase: 0)
            let color = isRecording ? NSColor.systemRed.withAlphaComponent(0.8) : NSColor.tildeBlue.withAlphaComponent(0.65)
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

        if rect.width >= 96 {
            let gripWidth: CGFloat = 24
            let gripHeight: CGFloat = 8
            let gripX = rect.minX + min(40, rect.width * 0.25) - gripWidth / 2
            let gripRect = CGRect(x: gripX, y: rect.minY - gripHeight / 2, width: gripWidth, height: gripHeight)
            drawMoveGrip(in: gripRect)
        }
    }

    private func drawMoveGrip(in rect: CGRect) {
        let pill = NSBezierPath(roundedRect: rect, xRadius: rect.height / 2, yRadius: rect.height / 2)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowBlurRadius = 4
        shadow.shadowOffset = NSSize(width: 0, height: -1)
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.35)
        shadow.set()
        NSColor.tildeBlue.setFill()
        pill.fill()
        NSGraphicsContext.restoreGraphicsState()

        NSColor.white.withAlphaComponent(0.9).setStroke()
        let lines = NSBezierPath()
        lines.lineWidth = 1.2
        lines.lineCapStyle = .round
        let inset: CGFloat = 6
        lines.move(to: NSPoint(x: rect.minX + inset, y: rect.midY - 1.5))
        lines.line(to: NSPoint(x: rect.maxX - inset, y: rect.midY - 1.5))
        lines.move(to: NSPoint(x: rect.minX + inset, y: rect.midY + 1.5))
        lines.line(to: NSPoint(x: rect.maxX - inset, y: rect.midY + 1.5))
        lines.stroke()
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
        if rect.maxY + gap + boxHeight <= bounds.height - 8 {
            y = rect.maxY + gap
        } else {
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
