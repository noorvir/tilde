import SwiftUI

/// One step of a tour: a card with an arrow to the control it is about, the step's title and
/// sentence, its number, Skip, Back after the first step, and Next; the last step has Done
/// for Next. A step that waits for the user's action has no Next.
public struct CoachMark: View {
    /// The card's width; its height fits the text.
    public static let width: CGFloat = 300

    let step: TourStep
    let number: Int
    let count: Int
    let isLast: Bool
    let arrow: CoachMarkShape.Arrow
    let labels: OnboardingContent.Labels
    let chrome: OnboardingChrome
    let onSkip: () -> Void
    let onBack: () -> Void
    let onNext: () -> Void

    public init(
        step: TourStep, number: Int, count: Int, isLast: Bool? = nil, arrow: CoachMarkShape.Arrow, labels: OnboardingContent.Labels, chrome: OnboardingChrome,
        onSkip: @escaping () -> Void, onBack: @escaping () -> Void = {}, onNext: @escaping () -> Void
    ) {
        self.step = step
        self.number = number
        self.count = count
        self.isLast = isLast ?? (number >= count)
        self.arrow = arrow
        self.labels = labels
        self.chrome = chrome
        self.onSkip = onSkip
        self.onBack = onBack
        self.onNext = onNext
    }

    public var body: some View {
        let content = VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                if step.isEnd {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.green)
                        .accessibilityHidden(true)
                }
                Text(step.title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            }
            Text(step.text)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 4) {
                // A tour of one step has nothing to count and nothing to skip. Nor has its end.
                if count > 1, !step.isEnd {
                    Text(labels.progress(number: number, count: count))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer(minLength: 8)
                if count > 1, !step.isEnd {
                    chrome.button(labels.skip, help: "End the tour", action: onSkip)
                }
                if number > 1, !step.isEnd {
                    chrome.button(labels.back, help: "Show the step before", action: onBack)
                }
                if !step.waits {
                    chrome.button(isLast ? labels.done : labels.next, help: isLast ? "End the tour" : "Show the next step", isPrimary: true, action: onNext)
                }
            }
            .padding(.top, 5)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(width: Self.width, alignment: .leading)
        // The arrow's room, inside the shape.
        .padding(arrow.edge == .top ? .top : .bottom, CoachMarkShape.arrowHeight)

        chrome.card(CoachMarkShape(arrow: arrow), AnyView(content))
            .accessibilityElement(children: .contain)
            .accessibilityLabel(step.isEnd ? "What is new, done" : "What is new, step \(number) of \(count)")
    }
}

/// A rounded card with an arrow out of its top or bottom edge, as one outline.
public struct CoachMarkShape: InsettableShape {
    public struct Arrow: Equatable, Sendable {
        public enum Edge: Sendable {
            case top, bottom
        }

        public var edge: Edge
        /// The tip's distance from the shape's leading edge.
        public var x: CGFloat

        public init(edge: Edge, x: CGFloat) {
            self.edge = edge
            self.x = x
        }
    }

    public static let arrowHeight: CGFloat = 8
    static let arrowHalfWidth: CGFloat = 8
    static let cornerRadius: CGFloat = 12
    /// The tip stays this far from the shape's sides, so the arrow never meets a corner.
    public static let arrowInset = cornerRadius + arrowHalfWidth + 2

    let arrow: Arrow
    private var inset: CGFloat = 0

    public init(arrow: Arrow) {
        self.arrow = arrow
    }

    public func inset(by amount: CGFloat) -> CoachMarkShape {
        var shape = self
        shape.inset += amount
        return shape
    }

    public func path(in rect: CGRect) -> Path {
        // Drawn with the arrow at the top, then turned over for one at the bottom.
        let outer = rect.insetBy(dx: inset, dy: inset)
        let radius = max(Self.cornerRadius - inset, 0)
        // An outline parallel to the arrow's sides, `inset` inside them.
        let side = (Self.arrowHalfWidth * Self.arrowHalfWidth + Self.arrowHeight * Self.arrowHeight).squareRoot()
        let tipY = rect.minY + inset * side / Self.arrowHalfWidth
        let top = rect.minY + Self.arrowHeight + inset
        let halfWidth = (top - tipY) * Self.arrowHalfWidth / Self.arrowHeight
        let tipX = rect.minX + arrow.x

        var path = Path()
        path.move(to: CGPoint(x: outer.minX + radius, y: top))
        path.addLine(to: CGPoint(x: tipX - halfWidth, y: top))
        path.addLine(to: CGPoint(x: tipX, y: tipY))
        path.addLine(to: CGPoint(x: tipX + halfWidth, y: top))
        path.addArc(tangent1End: CGPoint(x: outer.maxX, y: top), tangent2End: CGPoint(x: outer.maxX, y: outer.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: outer.maxX, y: outer.maxY), tangent2End: CGPoint(x: outer.minX, y: outer.maxY), radius: radius)
        path.addArc(tangent1End: CGPoint(x: outer.minX, y: outer.maxY), tangent2End: CGPoint(x: outer.minX, y: top), radius: radius)
        path.addArc(tangent1End: CGPoint(x: outer.minX, y: top), tangent2End: CGPoint(x: outer.maxX, y: top), radius: radius)
        path.closeSubpath()

        guard arrow.edge == .bottom else {
            return path
        }
        let turnedOver = CGAffineTransform(translationX: 0, y: rect.minY + rect.maxY).scaledBy(x: 1, y: -1)
        return path.applying(turnedOver)
    }
}
