import SwiftUI

/// The frames of the app's named controls, which a tour's steps point at. The app marks each
/// control with `onboardingAnchor(_:)` under a view that has `onboardingAnchors(_:)`.
@MainActor
public final class OnboardingAnchors {
    /// By name, in the window's space, with the origin at its top left.
    public private(set) var frames: [String: CGRect] = [:]

    /// Called after a frame changed.
    public var onChange: (() -> Void)?

    public init() {}

    fileprivate func set(_ frame: CGRect?, for name: String) {
        guard frames[name] != frame else {
            return
        }
        frames[name] = frame
        onChange?()
    }
}

extension View {
    /// Names the view as a control that a tour's step can point at.
    /// `isTransient`: the view comes and goes, such as a tooltip, and has no frame while
    /// it is gone. Any other keeps its last frame, also while its window is off screen.
    public func onboardingAnchor(_ name: String, isTransient: Bool = false) -> some View {
        modifier(OnboardingAnchor(name: name, isTransient: isTransient))
    }

    /// Where the anchors under this view record their frames.
    public func onboardingAnchors(_ anchors: OnboardingAnchors) -> some View {
        environment(\.onboardingAnchors, anchors)
    }
}

private struct OnboardingAnchor: ViewModifier {
    let name: String
    let isTransient: Bool
    @Environment(\.onboardingAnchors) private var anchors

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { frame in
                anchors?.set(frame, for: name)
            }
            .onDisappear {
                if isTransient {
                    anchors?.set(nil, for: name)
                }
            }
    }
}

private struct OnboardingAnchorsKey: EnvironmentKey {
    static let defaultValue: OnboardingAnchors? = nil
}

private extension EnvironmentValues {
    var onboardingAnchors: OnboardingAnchors? {
        get { self[OnboardingAnchorsKey.self] }
        set { self[OnboardingAnchorsKey.self] = newValue }
    }
}
