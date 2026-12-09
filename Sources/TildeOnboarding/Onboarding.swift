import Foundation

/// The onboarding of a new release: what it offers and shows now, and what the user has seen.
/// The app gives it the running version, says when the offer may show
/// (`OnboardingFlow.offer(mayShow:)`) and resolves each step's anchor to a frame.
@MainActor
public final class Onboarding: ObservableObject {
    @Published public private(set) var flow: OnboardingFlow
    public let seen: SeenReleases

    /// `version`: the running app's, such as "0.3.11". `isNewInstall`: the user has not used
    /// the app before, so the release it starts at counts as seen.
    public init(version: String, isNewInstall: Bool, releases: [Release] = Releases.all, defaults: UserDefaults) {
        seen = SeenReleases(defaults: defaults)
        let release = Self.release(for: version, among: releases)
        if let release, isNewInstall {
            seen.markSeen(release, .installed)
        }
        if let release, !seen.hasSeen(release.version) {
            flow = OnboardingFlow(offering: release)
        } else {
            flow = OnboardingFlow(offering: nil)
        }
    }

    public func send(_ event: OnboardingFlow.Event) {
        if let (release, reason) = flow.handle(event) {
            seen.markSeen(release, reason)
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
