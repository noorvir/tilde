import SwiftUI

/// The offer of a release's tour: a dot that pulses, the release's name, the tour's button
/// and a dismiss button.
public struct ReleaseChip: View {
    let title: String
    let labels: OnboardingContent.Labels
    let chrome: OnboardingChrome
    let onTour: () -> Void
    let onDismiss: () -> Void

    /// `isWelcome`: the offer is of the walkthrough of a new install.
    public init(release: Release, isWelcome: Bool = false, labels: OnboardingContent.Labels, chrome: OnboardingChrome, onTour: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        title = labels.offer(of: release, isWelcome: isWelcome)
        self.labels = labels
        self.chrome = chrome
        self.onTour = onTour
        self.onDismiss = onDismiss
    }

    public var body: some View {
        chrome.bar(AnyView(
            HStack(spacing: 2) {
                HStack(spacing: 6) {
                    SonarDot(color: chrome.accent)
                    Text(title)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                }
                .padding(.trailing, 6)
                .accessibilityElement(children: .combine)
                chrome.button(labels.takeTour, help: "See what is new", action: onTour)
                chrome.button(symbol: "xmark", help: labels.dismiss, action: onDismiss)
            }
        ))
    }
}

/// The end of a tour: a green check and one line. It has no controls; the app takes it away.
public struct TourEndChip: View {
    let title: String
    let chrome: OnboardingChrome

    public init(title: String, chrome: OnboardingChrome) {
        self.title = title
        self.chrome = chrome
    }

    public var body: some View {
        chrome.bar(AnyView(
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.green)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.9))
                    .lineLimit(1)
            }
            // The bar's trailing inset is a button's; a text needs the leading one.
            .padding(.trailing, 6)
        ))
    }
}

/// A dot with a ring that grows out of it and fades, again and again; the dot alone when the
/// user asked for less motion.
public struct SonarDot: View {
    let color: Color
    let size: CGFloat
    @State private var isPulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The room that the ring takes at its widest, as a multiple of `size`.
    public static let reach: CGFloat = 2.6

    public init(color: Color, size: CGFloat = 6) {
        self.color = color
        self.size = size
    }

    public var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .background {
                if !reduceMotion {
                    Circle()
                        .stroke(color, lineWidth: size / 4)
                        .scaleEffect(isPulsing ? Self.reach : 1)
                        .opacity(isPulsing ? 0 : 0.9)
                        .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: isPulsing)
                }
            }
            .onAppear { isPulsing = true }
            .accessibilityHidden(true)
    }
}
