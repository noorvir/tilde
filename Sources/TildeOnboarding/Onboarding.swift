import Foundation

/// The onboarding of a new release, and the walkthrough of a new install: what it offers and
/// shows now, and what the user has seen.
/// The app gives it the running version, says when the offer may show
/// (`OnboardingFlow.offer(mayShow:)`) and resolves each step's anchor to a frame.
@MainActor
public final class Onboarding: ObservableObject {
    @Published public private(set) var flow: OnboardingFlow
    public let seen: SeenReleases
    /// The texts of the offer and the tour; nil with no content.
    public let labels: OnboardingContent.Labels?
    private let defaults: UserDefaults

    /// True from a new install until its walkthrough ends, across launches.
    public static let welcomeKey = "OnboardingWelcomePending"

    /// `version`: the running app's, such as "0.3.11". `isNewInstall`: the user has not used
    /// the app before, so the release it starts at counts as seen. `anchors`: the names of
    /// the controls that the app can point at; a release with a step for another is left out.
    public init(version: String, isNewInstall: Bool, anchors: Set<String>, content: OnboardingContent? = .bundled, defaults: UserDefaults) {
        seen = SeenReleases(defaults: defaults)
        labels = content?.labels
        self.defaults = defaults
        if isNewInstall, defaults.object(forKey: Self.welcomeKey) == nil {
            defaults.set(true, forKey: Self.welcomeKey)
        }
        let releases = (content?.releases ?? []).filter { release in
            !release.steps.isEmpty && release.steps.allSatisfy { anchors.contains($0.anchor) }
        }
        let release = Self.release(for: version, among: releases)
        if let release, isNewInstall {
            seen.markSeen(release, .installed)
        }
        // The walkthrough is a tour with no version: it comes before every release.
        let welcome = content?.welcome?.steps ?? []
        let welcomes = defaults.bool(forKey: Self.welcomeKey) && !welcome.isEmpty && welcome.allSatisfy { anchors.contains($0.anchor) }
        if welcomes, let none = ReleaseVersion("0") {
            flow = OnboardingFlow(offering: Release(version: none, steps: welcome, page: content?.welcome?.page), isWelcome: true)
        } else if let release, !seen.hasSeen(release.version) {
            flow = OnboardingFlow(offering: release)
        } else {
            flow = OnboardingFlow(offering: nil)
        }
    }

    public func send(_ event: OnboardingFlow.Event) {
        guard let (release, reason) = flow.handle(event) else {
            return
        }
        if flow.isWelcome {
            defaults.set(false, forKey: Self.welcomeKey)
        } else {
            seen.markSeen(release, reason)
        }
    }

    /// Temporary, for the tour text editor: the walkthrough with these steps, from its offer
    /// when `restarts`, else where it is now.
    public func setWelcome(_ steps: [TourStep], page: URL?, restarts: Bool) {
        guard let none = ReleaseVersion("0"), !steps.isEmpty else {
            return
        }
        let release = Release(version: none, steps: steps, page: page)
        if restarts {
            defaults.set(true, forKey: Self.welcomeKey)
            flow = OnboardingFlow(offering: release, isWelcome: true)
        } else if flow.isWelcome {
            flow.replaceRelease(release)
        }
    }

    /// The newest release that the version has: only this one is ever offered, so an update
    /// over several releases shows one tour.
    static func release(for version: String, among releases: [Release]) -> Release? {
        guard let running = ReleaseVersion(version) else {
            return nil
        }
        return releases.filter { $0.version <= running }.max { $0.version < $1.version }
    }
}
