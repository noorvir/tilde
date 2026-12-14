import SwiftUI

/// One step of a tour: a card with an arrow to the control it is about, the step's title, its
/// sentence if it has one, its number, Back after the first step, Next or Done, and Skip.
public struct CoachMark: View {
    /// The card's width; its height fits the text.
    public static let width: CGFloat = 300

    let step: TourStep
    let values: [String: String]
    let keys: Set<String>
    let number: Int
    let count: Int
    let arrow: CoachMarkShape.Arrow
    let labels: OnboardingContent.Labels
    let chrome: OnboardingChrome
    let onSkip: () -> Void
    let onBack: () -> Void
    let onNext: () -> Void

    /// `values`: the app's values for the `{name}` places of the step's title and text.
    /// `keys`: the names of those that are keys, which show as the app shows keys.
    public init(
        step: TourStep, values: [String: String] = [:], keys: Set<String> = [], number: Int, count: Int, arrow: CoachMarkShape.Arrow, labels: OnboardingContent.Labels, chrome: OnboardingChrome,
        onSkip: @escaping () -> Void, onBack: @escaping () -> Void = {}, onNext: @escaping () -> Void
    ) {
        self.step = step
        self.values = values
        self.keys = keys
        self.number = number
        self.count = count
        self.arrow = arrow
        self.labels = labels
        self.chrome = chrome
        self.onSkip = onSkip
        self.onBack = onBack
        self.onNext = onNext
    }

    private var filled: TourStep {
        step.filled(with: values)
    }

    /// A title or text with its keys as the app shows keys. `said`: the line as plain text,
    /// its accessible name.
    private func line(_ line: String, said: String) -> some View {
        // Word by word, so that a line with a key in it wraps as text does.
        WordFlow {
            ForEach(Array(TourStep.parts(of: line).enumerated()), id: \.offset) { _, part in
                switch part {
                case .words(let words):
                    plain(words)
                case .value(let name):
                    if keys.contains(name), let key = values[name] {
                        chrome.key(key)
                    } else if let text = values[name] {
                        if !text.isEmpty {
                            plain(text)
                        }
                    } else {
                        plain("{\(name)}")
                    }
                }
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(said)
        .accessibilityAddTraits(.isStaticText)
    }

    private func plain(_ words: String) -> some View {
        ForEach(Array(words.split(separator: " ").enumerated()), id: \.offset) { _, word in
            Text(word)
        }
    }

    public var body: some View {
        let arrowPaddingEdge: Edge.Set = switch arrow.edge {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
        let content = VStack(alignment: .leading, spacing: 5) {
            line(step.title, said: filled.title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
            if !step.text.isEmpty {
                line(step.text, said: filled.text)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 4) {
                // A tour of one step has nothing to count and nothing to skip.
                if count > 1 {
                    Text(labels.progress(number: number, count: count))
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.5))
                }
                Spacer(minLength: 8)
                if number > 1 {
                    chrome.button(labels.back, help: "Show the step before", action: onBack)
                }
                let isLast = number >= count
                chrome.button(isLast ? labels.done : labels.next, help: isLast ? "End the tour" : "Show the next step", isPrimary: true, action: onNext)
                if count > 1 {
                    chrome.button(labels.skip, help: "End the tour", action: onSkip)
                }
            }
            .padding(.top, 5)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .frame(width: Self.width, alignment: .leading)
        // The arrow's room, inside the shape.
        .padding(arrowPaddingEdge, CoachMarkShape.arrowHeight)

        chrome.card(CoachMarkShape(arrow: arrow), AnyView(content))
            .accessibilityElement(children: .contain)
            .accessibilityLabel("What is new, step \(number) of \(count)")
    }
}

/// A rounded card with an arrow out of one of its edges, as one outline.
public struct CoachMarkShape: InsettableShape {
    public struct Arrow: Equatable, Sendable {
        public enum Edge: Sendable {
            case top, bottom, leading, trailing
        }

        public var edge: Edge
        /// The tip's distance along the arrow's edge: from the leading edge for `.top`/`.bottom`,
        /// or from the top edge for `.leading`/`.trailing`.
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
        let outer = rect.insetBy(dx: inset, dy: inset)
        let radius = max(Self.cornerRadius - inset, 0)
        // An outline parallel to the arrow's sides, `inset` inside them.
        let side = (Self.arrowHalfWidth * Self.arrowHalfWidth + Self.arrowHeight * Self.arrowHeight).squareRoot()

        switch arrow.edge {
        case .top, .bottom:
            // Drawn with the arrow at the top, then turned over for one at the bottom.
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

        case .leading, .trailing:
            // Drawn with the arrow on the leading (left) edge, then mirrored for trailing (right).
            let tipX = rect.minX + inset * side / Self.arrowHalfWidth
            let leading = rect.minX + Self.arrowHeight + inset
            let halfWidth = (leading - tipX) * Self.arrowHalfWidth / Self.arrowHeight
            let tipY = rect.minY + arrow.x

            var path = Path()
            path.move(to: CGPoint(x: leading + radius, y: outer.minY))
            path.addArc(tangent1End: CGPoint(x: outer.maxX, y: outer.minY), tangent2End: CGPoint(x: outer.maxX, y: outer.maxY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: outer.maxX, y: outer.maxY), tangent2End: CGPoint(x: leading, y: outer.maxY), radius: radius)
            path.addArc(tangent1End: CGPoint(x: leading, y: outer.maxY), tangent2End: CGPoint(x: leading, y: outer.minY), radius: radius)
            path.addLine(to: CGPoint(x: leading, y: tipY + halfWidth))
            path.addLine(to: CGPoint(x: tipX, y: tipY))
            path.addLine(to: CGPoint(x: leading, y: tipY - halfWidth))
            path.addArc(tangent1End: CGPoint(x: leading, y: outer.minY), tangent2End: CGPoint(x: outer.maxX, y: outer.minY), radius: radius)
            path.closeSubpath()

            guard arrow.edge == .trailing else {
                return path
            }
            let mirrored = CGAffineTransform(translationX: rect.minX + rect.maxX, y: 0).scaledBy(x: -1, y: 1)
            return path.applying(mirrored)
        }
    }
}

/// Lays its views out as words: in a row, on a new row where the width ends.
private struct WordFlow: Layout {
    private static let space: CGFloat = 4
    private static let rowSpace: CGFloat = 3

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = rows(of: subviews, width: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.map(\.height).reduce(0, +) + Self.rowSpace * CGFloat(max(rows.count - 1, 0))
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var y = bounds.minY
        for row in rows(of: subviews, width: bounds.width) {
            var x = bounds.minX
            for index in row.indices {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: y + row.height / 2), anchor: .leading, proposal: .unspecified)
                x += size.width + Self.space
            }
            y += row.height + Self.rowSpace
        }
    }

    private struct Row {
        var indices: [Int] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    private func rows(of subviews: Subviews, width: CGFloat) -> [Row] {
        var rows = [Row()]
        for index in subviews.indices {
            let size = subviews[index].sizeThatFits(.unspecified)
            let needed = rows[rows.count - 1].indices.isEmpty ? size.width : rows[rows.count - 1].width + Self.space + size.width
            if needed > width, !rows[rows.count - 1].indices.isEmpty {
                rows.append(Row(indices: [index], width: size.width, height: size.height))
            } else {
                rows[rows.count - 1].indices.append(index)
                rows[rows.count - 1].width = needed
                rows[rows.count - 1].height = max(rows[rows.count - 1].height, size.height)
            }
        }
        return rows
    }
}
