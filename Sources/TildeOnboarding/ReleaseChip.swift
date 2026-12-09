import SwiftUI

/// The offer of a release's tour: a dot that pulses, "New in 0.3.11", the tour's button and
/// a dismiss button.
public struct ReleaseChip: View {
    let release: Release
    let chrome: OnboardingChrome
    let onTour: () -> Void
    let onDismiss: () -> Void

    public init(release: Release, chrome: OnboardingChrome, onTour: @escaping () -> Void, onDismiss: @escaping () -> Void) {
        self.release = release
        self.chrome = chrome
        self.onTour = onTour
        self.onDismiss = onDismiss
    }

    public var body: some View {
        chrome.bar(AnyView(
            HStack(spacing: 2) {
                HStack(spacing: 6) {
                    SonarDot(color: chrome.accent)
                    Text("New in \(release.version.description)")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.9))
                        .lineLimit(1)
                }
                .padding(.trailing, 6)
                .accessibilityElement(children: .combine)
                chrome.button("Take the tour", help: "See what is new", action: onTour)
                chrome.button(symbol: "xmark", help: "Dismiss", action: onDismiss)
            }
        ))
    }
}

/// A dot with a ring that grows out of it and fades, again and again; the dot alone when the
/// user asked for less motion.
struct SonarDot: View {
    let color: Color
    @State private var isPulsing = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: 6, height: 6)
            .background {
                if !reduceMotion {
                    Circle()
                        .stroke(color, lineWidth: 1.5)
                        .scaleEffect(isPulsing ? 2.6 : 1)
                        .opacity(isPulsing ? 0 : 0.9)
                        .animation(.easeOut(duration: 1.6).repeatForever(autoreverses: false), value: isPulsing)
                }
            }
            .onAppear { isPulsing = true }
            .accessibilityHidden(true)
    }
}
