/// What the onboarding does next: a pure function of its phase and an event. A release is
/// offered until the user dismisses the offer or ends its tour; then it is seen.
public struct OnboardingFlow: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Nothing is new, or the user has seen it.
        case idle
        /// The release waits for the user to take its tour or dismiss it.
        case offered(Release)
        /// The tour shows the step at this index.
        case touring(Release, step: Int)
    }

    public enum Event: Sendable {
        case takeTour
        case next
        /// To the step before; nothing at the first step.
        case back
        /// The user did what this name stands for; goes on when the step on show waits for it.
        case did(String)
        /// Ends the tour at any step.
        case skip
        case dismiss
        /// The app can no longer show the tour: the release is offered again later.
        case interrupt
    }

    public private(set) var phase: Phase
    /// The tour is the walkthrough of a new install: its offer names no version.
    public let isWelcome: Bool

    public init(offering release: Release?, isWelcome: Bool = false) {
        self.isWelcome = isWelcome
        if let release {
            phase = .offered(release)
        } else {
            phase = .idle
        }
    }

    /// The release to offer now. `mayShow`: the app has room for the offer, with nothing
    /// else on show. An offer that may not show waits; nothing is offered during a tour.
    public func offer(mayShow: Bool) -> Release? {
        guard mayShow, case .offered(let release) = phase else {
            return nil
        }
        return release
    }

    /// The step on show, with its number from 1 and the number of steps.
    public var step: (step: TourStep, number: Int, count: Int)? {
        guard case .touring(let release, let index) = phase else {
            return nil
        }
        // The end has no number, and the steps before it do not count it.
        let count = release.steps.count - (release.steps.last?.isEnd == true ? 1 : 0)
        return (release.steps[index], index + 1, count)
    }

    /// The tour is at its end (`TourStep.isEnd`): the app shows the end's line for a moment,
    /// then sends `next`.
    public var end: TourStep? {
        guard let step = step?.step, step.isEnd else {
            return nil
        }
        return step
    }

    /// Temporary, for the tour text editor: the release with other texts, at the same step.
    public mutating func replaceRelease(_ release: Release) {
        switch phase {
        case .idle:
            break
        case .offered:
            phase = .offered(release)
        case .touring(_, let index):
            phase = .touring(release, step: min(index, release.steps.count - 1))
        }
    }

    /// The release whose tour is on show.
    public var touring: Release? {
        guard case .touring(let release, _) = phase else {
            return nil
        }
        return release
    }

    /// Returns the release that the user has now seen, and how, when the event ends its offer.
    public mutating func handle(_ event: Event) -> (release: Release, reason: SeenReleases.Reason)? {
        if case .did(let action) = event {
            guard step?.step.advance == action else {
                return nil
            }
            return handle(.next)
        }

        switch (phase, event) {
        case (.offered(let release), .takeTour):
            guard !release.steps.isEmpty else {
                phase = .idle
                return (release, .toured)
            }
            phase = .touring(release, step: 0)
            return nil

        case (.offered(let release), .dismiss):
            phase = .idle
            return (release, .dismissed)

        case (.touring(let release, let index), .next) where index + 1 < release.steps.count:
            phase = .touring(release, step: index + 1)
            return nil

        case (.touring(let release, let index), .back) where index > 0:
            phase = .touring(release, step: index - 1)
            return nil

        case (.touring(let release, _), .next), (.touring(let release, _), .skip):
            phase = .idle
            return (release, .toured)

        // The user has done the tour: its end does not offer it again.
        case (.touring(let release, let index), .interrupt) where release.steps[index].isEnd:
            phase = .idle
            return (release, .toured)

        case (.touring(let release, _), .interrupt):
            phase = .offered(release)
            return nil

        default:
            return nil
        }
    }
}
