import CoreGraphics

/// Where a coach mark goes for the control it points at, in a space whose y grows upward, as
/// on AppKit's screens.
public struct CoachMarkPlacement: Equatable, Sendable {
    public enum Axis: Sendable {
        /// Below the target (or above when there is no room below).
        case vertical
        /// Right of the target with a left-pointing arrow (or left with a right-pointing arrow
        /// when near the right screen edge).
        case horizontal
    }

    /// The coach mark's frame, its arrow included.
    public let frame: CGRect
    public let arrow: CoachMarkShape.Arrow

    /// Places a coach mark of `size` beside `target` along `axis`, staying `margin` inside
    /// `bounds`, with the arrow tip aligned to the target's midpoint.
    public init(size: CGSize, pointingAt target: CGRect, in bounds: CGRect, axis: Axis = .vertical, gap: CGFloat = 4, margin: CGFloat = 8) {
        let room = bounds.insetBy(dx: margin, dy: margin)
        switch axis {
        case .vertical:
            let below = target.minY - gap - size.height
            let above = target.maxY + gap
            let fitsBelow = below >= room.minY
            let fitsAbove = above + size.height <= room.maxY
            // With room on neither side, the side with more of it.
            let isBelow = fitsBelow || (!fitsAbove && target.minY - room.minY >= room.maxY - target.maxY)

            let x = min(max(target.midX - size.width / 2, room.minX), max(room.maxX - size.width, room.minX))
            let y = min(max(isBelow ? below : above, room.minY), max(room.maxY - size.height, room.minY))
            let tip = min(max(target.midX - x, CoachMarkShape.arrowInset), size.width - CoachMarkShape.arrowInset)

            frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            arrow = CoachMarkShape.Arrow(edge: isBelow ? .top : .bottom, x: tip)

        case .horizontal:
            let right = target.maxX + gap
            let left = target.minX - gap - size.width
            let fitsRight = right + size.width <= room.maxX
            let fitsLeft = left >= room.minX
            let isRight = fitsRight || (!fitsLeft && room.maxX - target.maxX >= target.minX - room.minX)

            let x = min(max(isRight ? right : left, room.minX), max(room.maxX - size.width, room.minX))
            let y = min(max(target.midY - size.height / 2, room.minY), max(room.maxY - size.height, room.minY))
            // AppKit y grows upward while SwiftUI shape y grows downward from frame.maxY.
            let tip = min(max((y + size.height) - target.midY, CoachMarkShape.arrowInset), size.height - CoachMarkShape.arrowInset)

            frame = CGRect(x: x, y: y, width: size.width, height: size.height)
            arrow = CoachMarkShape.Arrow(edge: isRight ? .leading : .trailing, x: tip)
        }
    }
}
