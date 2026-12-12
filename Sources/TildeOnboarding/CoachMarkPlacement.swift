import CoreGraphics

/// Where a coach mark goes for the control it points at, in a space whose y grows upward, as
/// on AppKit's screens.
public struct CoachMarkPlacement: Equatable, Sendable {
    /// The coach mark's frame, its arrow included.
    public let frame: CGRect
    public let arrow: CoachMarkShape.Arrow

    /// Places a coach mark of `size` under `target` with its arrow's tip at the middle of the
    /// target's bottom edge, or above it where there is no room under it. The frame stays
    /// `margin` inside `bounds`, and the arrow stays on the target while the target is inside
    /// them too. `prefersAbove`: above the target where there is room, else under it.
    public init(size: CGSize, pointingAt target: CGRect, in bounds: CGRect, prefersAbove: Bool = false, gap: CGFloat = 4, margin: CGFloat = 8) {
        let room = bounds.insetBy(dx: margin, dy: margin)
        let below = target.minY - gap - size.height
        let above = target.maxY + gap
        let fitsBelow = below >= room.minY
        let fitsAbove = above + size.height <= room.maxY
        // With room on neither side, the side with more of it.
        let isBelow = prefersAbove && fitsAbove ? false : fitsBelow || (!fitsAbove && target.minY - room.minY >= room.maxY - target.maxY)

        let x = min(max(target.midX - size.width / 2, room.minX), max(room.maxX - size.width, room.minX))
        let y = min(max(isBelow ? below : above, room.minY), max(room.maxY - size.height, room.minY))
        let tip = min(max(target.midX - x, CoachMarkShape.arrowInset), size.width - CoachMarkShape.arrowInset)

        frame = CGRect(x: x, y: y, width: size.width, height: size.height)
        arrow = CoachMarkShape.Arrow(edge: isBelow ? .top : .bottom, x: tip)
    }
}
