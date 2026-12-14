import CoreGraphics

/// Interactive state for selecting, moving and resizing a screen area in Quartz global points.
struct AreaSelectionState: Equatable, Sendable {
    enum Handle: CaseIterable, Equatable, Sendable {
        case topLeft, top, topRight
        case left, right
        case bottomLeft, bottom, bottomRight
    }

    enum HitTarget: Equatable, Sendable {
        case handle(Handle)
        case interior
        case outside
    }

    struct DraftRect: Equatable, Sendable {
        let displayID: CGDirectDisplayID
        let rect: CGRect
    }

    enum Drag: Equatable, Sendable {
        case creating(displayID: CGDirectDisplayID, anchor: CGPoint)
        case moving(displayID: CGDirectDisplayID, startPoint: CGPoint, initialRect: CGRect)
        case resizing(displayID: CGDirectDisplayID, handle: Handle, startPoint: CGPoint, initialRect: CGRect)

        var displayID: CGDirectDisplayID {
            switch self {
            case .creating(let displayID, _), .moving(let displayID, _, _), .resizing(let displayID, _, _, _):
                displayID
            }
        }
    }

    private static let cornerHitRadius: CGFloat = 12
    private static let edgeHitBand: CGFloat = 10

    var selection: ScreenArea?
    var draftRect: DraftRect?
    var drag: Drag?
    private var previousSelection: ScreenArea?

    init(selection: ScreenArea? = nil) {
        self.selection = selection
    }

    /// The rect currently shown on screen: an in-progress create drag, or the active selection.
    var displayed: DraftRect? {
        if let draftRect {
            return draftRect
        }
        return selection.map { DraftRect(displayID: $0.displayID, rect: $0.rect) }
    }

    var canConfirm: Bool {
        selection != nil && drag == nil
    }

    /// Hit-tests `point` (Quartz global points) against the active selection on `displayID`.
    /// Priority: corners > edges > interior > outside.
    func hitTest(at point: CGPoint, on displayID: CGDirectDisplayID) -> HitTarget {
        guard let selection, selection.displayID == displayID else {
            return .outside
        }
        let rect = selection.rect
        let corners: [(Handle, CGPoint)] = [
            (.topLeft, CGPoint(x: rect.minX, y: rect.minY)),
            (.topRight, CGPoint(x: rect.maxX, y: rect.minY)),
            (.bottomLeft, CGPoint(x: rect.minX, y: rect.maxY)),
            (.bottomRight, CGPoint(x: rect.maxX, y: rect.maxY)),
        ]
        for (handle, corner) in corners {
            if abs(point.x - corner.x) <= Self.cornerHitRadius && abs(point.y - corner.y) <= Self.cornerHitRadius {
                return .handle(handle)
            }
        }

        let band = Self.edgeHitBand
        if point.x >= rect.minX - band && point.x <= rect.maxX + band {
            if abs(point.y - rect.minY) <= band {
                return .handle(.top)
            }
            if abs(point.y - rect.maxY) <= band {
                return .handle(.bottom)
            }
        }
        if point.y >= rect.minY - band && point.y <= rect.maxY + band {
            if abs(point.x - rect.minX) <= band {
                return .handle(.left)
            }
            if abs(point.x - rect.maxX) <= band {
                return .handle(.right)
            }
        }

        if rect.contains(point) {
            return .interior
        }
        return .outside
    }

    /// Begins moving the active selection from an external drag handle (such as the floating pill).
    mutating func beginMoving(at point: CGPoint, display: DisplayBounds) {
        guard let selection, selection.displayID == display.displayID else {
            return
        }
        let clampedPoint = Self.clamp(point, to: display.frame)
        drag = .moving(displayID: display.displayID, startPoint: clampedPoint, initialRect: selection.rect)
    }

    mutating func mouseDown(at point: CGPoint, display: DisplayBounds) {
        let clampedPoint = Self.clamp(point, to: display.frame)
        switch hitTest(at: point, on: display.displayID) {
        case .handle(let handle):
            guard let rect = selection?.rect else {
                return
            }
            drag = .resizing(displayID: display.displayID, handle: handle, startPoint: clampedPoint, initialRect: rect)
        case .interior:
            guard let rect = selection?.rect else {
                return
            }
            drag = .moving(displayID: display.displayID, startPoint: clampedPoint, initialRect: rect)
        case .outside:
            previousSelection = selection
            selection = nil
            let anchor = CGPoint(x: clampedPoint.x.rounded(), y: clampedPoint.y.rounded())
            draftRect = DraftRect(displayID: display.displayID, rect: CGRect(origin: anchor, size: .zero))
            drag = .creating(displayID: display.displayID, anchor: anchor)
        }
    }

    mutating func mouseDragged(to point: CGPoint, display: DisplayBounds) {
        guard let drag, drag.displayID == display.displayID else {
            return
        }
        let clampedPoint = Self.clamp(point, to: display.frame)
        let dMinX = ceil(display.frame.minX)
        let dMaxX = floor(display.frame.maxX)
        let dMinY = ceil(display.frame.minY)
        let dMaxY = floor(display.frame.maxY)
        let px = min(max(clampedPoint.x.rounded(), dMinX), dMaxX)
        let py = min(max(clampedPoint.y.rounded(), dMinY), dMaxY)

        switch drag {
        case .creating(let displayID, let anchor):
            let x1 = min(anchor.x, px)
            let x2 = max(anchor.x, px)
            let y1 = min(anchor.y, py)
            let y2 = max(anchor.y, py)
            draftRect = DraftRect(displayID: displayID, rect: CGRect(x: x1, y: y1, width: x2 - x1, height: y2 - y1))

        case .moving(let displayID, let startPoint, let initialRect):
            let dx = (clampedPoint.x - startPoint.x).rounded()
            let dy = (clampedPoint.y - startPoint.y).rounded()
            let maxX = max(dMinX, dMaxX - initialRect.width)
            let maxY = max(dMinY, dMaxY - initialRect.height)
            let x = min(max(initialRect.minX + dx, dMinX), maxX)
            let y = min(max(initialRect.minY + dy, dMinY), maxY)
            selection = ScreenArea(displayID: displayID, rect: CGRect(x: x, y: y, width: initialRect.width, height: initialRect.height))

        case .resizing(let displayID, let handle, let startPoint, let initialRect):
            let dx = (clampedPoint.x - startPoint.x).rounded()
            let dy = (clampedPoint.y - startPoint.y).rounded()
            var minX = initialRect.minX
            var maxX = initialRect.maxX
            var minY = initialRect.minY
            var maxY = initialRect.maxY

            switch handle {
            case .topLeft, .left, .bottomLeft:
                minX = min(max(initialRect.minX + dx, dMinX), maxX - ScreenArea.minSize.width)
            case .topRight, .right, .bottomRight:
                maxX = max(min(initialRect.maxX + dx, dMaxX), minX + ScreenArea.minSize.width)
            case .top, .bottom:
                break
            }

            switch handle {
            case .topLeft, .top, .topRight:
                minY = min(max(initialRect.minY + dy, dMinY), maxY - ScreenArea.minSize.height)
            case .bottomLeft, .bottom, .bottomRight:
                maxY = max(min(initialRect.maxY + dy, dMaxY), minY + ScreenArea.minSize.height)
            case .left, .right:
                break
            }

            let resized = CGRect(x: minX, y: minY, width: maxX - minX, height: maxY - minY)
            if let valid = ScreenArea.clamped(resized, to: display.frame) {
                selection = ScreenArea(displayID: displayID, rect: valid)
            }
        }
    }

    mutating func mouseUp(display: DisplayBounds) {
        guard let drag else {
            return
        }
        defer {
            self.drag = nil
            draftRect = nil
            previousSelection = nil
        }
        guard case .creating(let displayID, _) = drag else {
            return
        }
        if let draft = draftRect,
           draft.rect.width >= ScreenArea.minSize.width,
           draft.rect.height >= ScreenArea.minSize.height,
           let valid = ScreenArea.clamped(draft.rect, to: display.frame)
        {
            selection = ScreenArea(displayID: displayID, rect: valid)
        } else {
            selection = previousSelection
        }
    }

    /// Cancels any active drag and re-validates the selection against current displays.
    mutating func revalidate(in displays: [DisplayBounds]) {
        revalidate(from: [], to: displays)
    }

    /// Cancels any active drag and re-validates the selection across a display change, keeping
    /// display-local coordinates on the same display before clamping.
    mutating func revalidate(from previousDisplays: [DisplayBounds], to displays: [DisplayBounds]) {
        if case .creating = drag {
            selection = previousSelection
        }
        drag = nil
        draftRect = nil
        previousSelection = nil
        selection = selection.flatMap { ScreenArea.resolve($0, from: previousDisplays, to: displays) }
    }

    private static func clamp(_ point: CGPoint, to frame: CGRect) -> CGPoint {
        CGPoint(
            x: min(max(point.x, frame.minX), frame.maxX),
            y: min(max(point.y, frame.minY), frame.maxY)
        )
    }
}
