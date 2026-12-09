import CoreGraphics
import Foundation
import Testing
import TildeOnboarding

/// The onboarding's rules: which release is offered, when the offer shows, how a tour runs,
/// what is kept as seen and where a coach mark goes.
@MainActor
struct OnboardingTests {
    private let defaults = MemoryDefaults()
    private let releases = [
        release("0.3.11", steps: 3, changelog: "https://example.test/0.3.11"),
        release("0.4.0", steps: 2),
    ]

    private static func release(_ version: String, steps: Int, changelog: String? = nil) -> Release {
        let tour = (1...steps).map { TourStep(anchor: "control\($0)", title: "Title \($0)", text: "Text \($0).") }
        return Release(version: ReleaseVersion(version)!, changelog: changelog.flatMap(URL.init(string:)), steps: tour)
    }

    private func onboarding(_ version: String, isNewInstall: Bool = false) -> Onboarding {
        Onboarding(version: version, isNewInstall: isNewInstall, releases: releases, defaults: defaults)
    }

    // MARK: - Which release is offered

    @Test func anUpdateOffersItsRelease() {
        #expect(onboarding("0.3.11").flow.phase == .offered(releases[0]))
    }

    @Test func aVersionOffersTheNewestReleaseItHas() {
        #expect(onboarding("0.3.10").flow.phase == .idle)
        #expect(onboarding("0.3.10 (dev)").flow.phase == .idle)
        #expect(onboarding("0.3.12").flow.phase == .offered(releases[0]))
        #expect(onboarding("0.4.1").flow.phase == .offered(releases[1]))
        #expect(onboarding("dev").flow.phase == .idle)
    }

    @Test func versionsCompareByTheirNumbers() {
        #expect(ReleaseVersion("0.3.9")! < ReleaseVersion("0.3.10")!)
        #expect(ReleaseVersion("0.3.11")! < ReleaseVersion("0.4")!)
        #expect(ReleaseVersion("0.3.11 (240)")! == ReleaseVersion("0.3.11")!)
    }

    @Test func aNewInstallHasSeenTheReleaseItStartsAt() {
        #expect(onboarding("0.3.11", isNewInstall: true).flow.phase == .idle)
        #expect(SeenReleases(defaults: defaults).entries.map(\.reason) == [.installed])

        // The next release is new to this user.
        #expect(onboarding("0.3.11").flow.phase == .idle)
        #expect(onboarding("0.4.0").flow.phase == .offered(releases[1]))
    }

    // MARK: - When the offer shows

    @Test func theOfferWaitsUntilItMayShow() {
        let flow = onboarding("0.3.11").flow
        #expect(flow.offer(mayShow: false) == nil)
        #expect(flow.offer(mayShow: true) == releases[0])
    }

    @Test func nothingIsOfferedDuringATourOrAfterIt() {
        let onboarding = onboarding("0.3.11")
        onboarding.send(.takeTour)
        #expect(onboarding.flow.offer(mayShow: true) == nil)
        onboarding.send(.skip)
        #expect(onboarding.flow.offer(mayShow: true) == nil)
    }

    // MARK: - The tour

    @Test func nextGoesThroughTheStepsAndTheLastOneEndsTheTour() {
        let onboarding = onboarding("0.3.11")
        onboarding.send(.takeTour)
        #expect(onboarding.flow.step?.number == 1)
        #expect(onboarding.flow.step?.count == 3)
        #expect(SeenReleases(defaults: defaults).entries.isEmpty)

        onboarding.send(.next)
        onboarding.send(.next)
        #expect(onboarding.flow.step?.step == releases[0].steps[2])

        onboarding.send(.next)
        #expect(onboarding.flow.phase == .idle)
        #expect(SeenReleases(defaults: defaults).entries.map(\.reason) == [.toured])
    }

    @Test func skipEndsTheTourAtAnyStep() {
        for stepsTaken in 0..<3 {
            let defaults = MemoryDefaults()
            let onboarding = Onboarding(version: "0.3.11", isNewInstall: false, releases: releases, defaults: defaults)
            onboarding.send(.takeTour)
            for _ in 0..<stepsTaken {
                onboarding.send(.next)
            }
            onboarding.send(.skip)
            #expect(onboarding.flow.phase == .idle)
            #expect(SeenReleases(defaults: defaults).entries.map(\.reason) == [.toured])
        }
    }

    @Test func anInterruptedTourIsOfferedAgain() {
        let onboarding = onboarding("0.3.11")
        onboarding.send(.takeTour)
        onboarding.send(.next)
        onboarding.send(.interrupt)
        #expect(onboarding.flow.phase == .offered(releases[0]))
        #expect(SeenReleases(defaults: defaults).entries.isEmpty)

        // The tour starts again at its first step.
        onboarding.send(.takeTour)
        #expect(onboarding.flow.step?.number == 1)
    }

    @Test func eventsOfAnotherPhaseDoNothing() {
        let onboarding = onboarding("0.3.11")
        onboarding.send(.next)
        onboarding.send(.skip)
        onboarding.send(.interrupt)
        #expect(onboarding.flow.phase == .offered(releases[0]))

        onboarding.send(.takeTour)
        onboarding.send(.dismiss)
        #expect(onboarding.flow.step?.number == 1)
    }

    // MARK: - What is kept

    @Test func aDismissedReleaseDoesNotComeBack() {
        onboarding("0.3.11").send(.dismiss)
        #expect(onboarding("0.3.11").flow.phase == .idle)

        let entry = SeenReleases(defaults: defaults).entries[0]
        #expect(entry.version == ReleaseVersion("0.3.11")!)
        #expect(entry.reason == .dismissed)
        #expect(entry.changelog == URL(string: "https://example.test/0.3.11"))
    }

    @Test func everySeenReleaseIsKept() {
        onboarding("0.3.11").send(.dismiss)
        let next = onboarding("0.4.0")
        next.send(.takeTour)
        next.send(.skip)

        let entries = SeenReleases(defaults: defaults).entries
        #expect(entries.map(\.version.description) == ["0.3.11", "0.4.0"])
        #expect(entries.map(\.reason) == [.dismissed, .toured])
        #expect(entries.map(\.changelog) == [URL(string: "https://example.test/0.3.11"), nil])
    }

    @Test func theSavedFormatIsAnArrayOfDictionaries() throws {
        let seen = SeenReleases(defaults: defaults)
        seen.markSeen(releases[0], .toured, at: Date(timeIntervalSince1970: 1_800_000_000))

        let saved = try #require(defaults.array(forKey: "OnboardingSeenReleases") as? [[String: Any]])
        #expect(saved.count == 1)
        #expect(saved[0]["version"] as? String == "0.3.11")
        #expect(saved[0]["reason"] as? String == "toured")
        #expect(saved[0]["date"] as? Date == Date(timeIntervalSince1970: 1_800_000_000))
        #expect(saved[0]["changelog"] as? String == "https://example.test/0.3.11")
    }

    // MARK: - The releases

    @Test func everyReleaseHasOneToThreeStepsOfOneSentenceWithNoEllipsis() {
        #expect(!Releases.all.isEmpty)
        #expect(Set(Releases.all.map(\.version)).count == Releases.all.count)
        for release in Releases.all {
            #expect((1...3).contains(release.steps.count))
            for step in release.steps {
                let words = step.title + step.text
                #expect(!words.contains("…") && !words.contains("..."))
                #expect(step.text.hasSuffix("."))
                #expect(step.text.dropLast().contains(".") == false)
            }
        }
    }

    // MARK: - Where a coach mark goes

    private let screen = CGRect(x: 0, y: 0, width: 1440, height: 900)
    private let size = CGSize(width: 300, height: 110)

    @Test func aCoachMarkGoesUnderItsTargetWithTheArrowAtTheTargetsMiddle() {
        let target = CGRect(x: 500, y: 840, width: 140, height: 44)
        let placement = CoachMarkPlacement(size: size, pointingAt: target, in: screen)
        #expect(placement.arrow.edge == .top)
        #expect(placement.frame.maxY == target.minY - 4)
        #expect(placement.frame.minX + placement.arrow.x == target.midX)
        #expect(placement.frame.midX == target.midX)
    }

    @Test func aCoachMarkGoesAboveATargetAtTheBottomOfTheScreen() {
        let target = CGRect(x: 500, y: 16, width: 140, height: 44)
        let placement = CoachMarkPlacement(size: size, pointingAt: target, in: screen)
        #expect(placement.arrow.edge == .bottom)
        #expect(placement.frame.minY == target.maxY + 4)
        #expect(placement.frame.minX + placement.arrow.x == target.midX)
    }

    @Test func aCoachMarkStaysOnScreenAndItsArrowOnTheTarget() {
        // Targets at every place of a HUD's controls on a screen, and on a second screen
        // whose origin is not zero.
        let screens = [screen, CGRect(x: -1920, y: 300, width: 1920, height: 1080), CGRect(x: 1440, y: -200, width: 800, height: 600)]
        for screen in screens {
            for x in stride(from: screen.minX + 40, through: screen.maxX - 80, by: 37) {
                for y in stride(from: screen.minY + 16, through: screen.maxY - 48, by: 53) {
                    let target = CGRect(x: x, y: y, width: 40, height: 44)
                    let placement = CoachMarkPlacement(size: size, pointingAt: target, in: screen)
                    #expect(screen.contains(placement.frame))
                    #expect(placement.frame.minX + placement.arrow.x == target.midX)
                    #expect(!placement.frame.intersects(target))
                }
            }
        }
    }

    @Test func theArrowStaysOffTheCorners() {
        let target = CGRect(x: 2, y: 840, width: 10, height: 44)
        let placement = CoachMarkPlacement(size: size, pointingAt: target, in: screen)
        #expect(placement.frame.minX == 8)
        #expect(placement.arrow.x == CoachMarkShape.arrowInset)
    }
}

/// User defaults in memory: a test changes no domain of this Mac.
private final class MemoryDefaults: UserDefaults {
    private var values: [String: Any] = [:]

    override func object(forKey key: String) -> Any? {
        values[key]
    }

    override func set(_ value: Any?, forKey key: String) {
        values[key] = value
    }
}
