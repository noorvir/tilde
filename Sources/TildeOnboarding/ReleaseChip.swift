import SwiftUI

/// The offer of a release's tour or changelog: a dot that pulses, the release's name, an action
/// button ("Take the tour" when the release has steps, otherwise "Changelog"), and a dismiss button.
public struct ReleaseChip: View {
    let title: String
    let hasTour: Bool
    let labels: OnboardingContent.Labels
    let chrome: OnboardingChrome
    let onTour: () -> Void
    let onChangelog: () -> Void
    let onDismiss: () -> Void

    /// `isWelcome`: the offer is of the walkthrough of a new install.
    public init(
        release: Release, isWelcome: Bool = false, labels: OnboardingContent.Labels, chrome: OnboardingChrome,
        onTour: @escaping () -> Void, onChangelog: @escaping () -> Void = {}, onDismiss: @escaping () -> Void
    ) {
        title = labels.offer(of: release, isWelcome: isWelcome)
        hasTour = !release.steps.isEmpty
        self.labels = labels
        self.chrome = chrome
        self.onTour = onTour
        self.onChangelog = onChangelog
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
                if hasTour {
                    chrome.button(labels.takeTour, help: "See what is new", action: onTour)
                } else {
                    chrome.button(labels.changelog, help: "Read the full changelog", action: onChangelog)
                }
                chrome.button(symbol: "xmark", help: labels.dismiss, action: onDismiss)
            }
        ))
    }
}

/// The end of a tour: a green check, one line, and an optional Changelog button for release tours.
public struct TourEndChip: View {
    let title: String
    let changelogLabel: String?
    let chrome: OnboardingChrome
    let onChangelog: (() -> Void)?

    public init(title: String, changelogLabel: String? = nil, chrome: OnboardingChrome, onChangelog: (() -> Void)? = nil) {
        self.title = title
        self.changelogLabel = changelogLabel
        self.chrome = chrome
        self.onChangelog = onChangelog
    }

    public var body: some View {
        chrome.bar(AnyView(
            HStack(spacing: 2) {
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
                .padding(.trailing, 6)
                if let changelogLabel, let onChangelog {
                    chrome.button(changelogLabel, help: "Read the full changelog", action: onChangelog)
                }
            }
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
        let maxDiameter = (size + size / 4) * Self.reach
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .overlay {
                if !reduceMotion {
                    Circle()
                        .stroke(color, lineWidth: size / 4)
                        .frame(width: size, height: size)
                        .scaleEffect(isPulsing ? Self.reach : 1, anchor: .center)
                        .opacity(isPulsing ? 0 : 0.9)
                        .frame(width: maxDiameter, height: maxDiameter)
                        .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: isPulsing)
                }
            }
            .onAppear { isPulsing = true }
            .accessibilityHidden(true)
    }
}
