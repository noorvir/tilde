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

    private static let labels = OnboardingContent.Labels(
        offer: "New in {version}", welcome: "Welcome", takeTour: "Take the tour", dismiss: "Dismiss", progress: "{number} of {count}", skip: "Skip", back: "Back", next: "Next", done: "Done"
    )
    private static let anchors: Set = ["control1", "control2", "control3"]

    private static let welcome = OnboardingContent.Welcome(steps: [
        TourStep(anchor: "control1", title: "Welcome 1", text: "Text 1."),
        TourStep(anchor: "control2", title: "Welcome 2", text: "Text 2."),
    ])

    private func onboarding(_ version: String, isNewInstall: Bool = false, welcome: OnboardingContent.Welcome? = nil) -> Onboarding {
        let content = OnboardingContent(labels: Self.labels, releases: releases, welcome: welcome)
        return Onboarding(version: version, isNewInstall: isNewInstall, anchors: Self.anchors, content: content, defaults: defaults)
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

    // MARK: - The walkthrough of a new install

    /// A new install is offered the walkthrough, by its own name. Its end is kept, and it
    /// leaves no release in the history.
    @Test func aNewInstallGetsTheWalkthroughOneTime() throws {
        let first = onboarding("0.3.11", isNewInstall: true, welcome: Self.welcome)
        #expect(first.flow.isWelcome)
        let offer = try #require(first.flow.offer(mayShow: true))
        #expect(first.labels?.offer(of: offer, isWelcome: true) == "Welcome")

        first.send(.takeTour)
        #expect(first.flow.step?.step.title == "Welcome 1")
        #expect(first.flow.step?.count == 2)
        first.send(.next)
        first.send(.next)
        #expect(first.flow.phase == .idle)
        #expect(first.flow.offer(mayShow: true) == nil)
        #expect(SeenReleases(defaults: defaults).entries.map(\.reason) == [.installed])

        #expect(onboarding("0.3.11", welcome: Self.welcome).flow.phase == .idle)
        // The next release is offered as to every user.
        #expect(onboarding("0.4.0", welcome: Self.welcome).flow.offer(mayShow: true) == releases[1])
    }

    /// A walkthrough that did not end waits again: after a session that closed in it, and
    /// after a new launch, when the user is no new install by the saved mode.
    @Test func aWalkthroughThatDidNotEndComesBack() {
        let first = onboarding("0.3.11", isNewInstall: true, welcome: Self.welcome)
        first.send(.takeTour)
        first.send(.interrupt)
        #expect(first.flow.offer(mayShow: true) != nil)

        let second = onboarding("0.3.11", welcome: Self.welcome)
        #expect(second.flow.isWelcome && second.flow.offer(mayShow: true) != nil)
        second.send(.takeTour)
        second.send(.skip)
        #expect(onboarding("0.3.11", welcome: Self.welcome).flow.phase == .idle)
    }

    @Test func aUserFromBeforeTheWalkthroughGetsNone() {
        #expect(onboarding("0.4.0", welcome: Self.welcome).flow.phase == .offered(releases[1]))
    }

    @Test func aWalkthroughWithAStepForAnUnknownControlIsLeftOut() {
        let welcome = OnboardingContent.Welcome(steps: [TourStep(anchor: "other", title: "Title", text: "Text.")])
        #expect(onboarding("0.3.11", isNewInstall: true, welcome: welcome).flow.phase == .idle)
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

    @Test func backGoesToTheStepBeforeAndDoesNothingAtTheFirst() {
        var flow = OnboardingFlow(offering: releases[0])
        _ = flow.handle(.takeTour)
        _ = flow.handle(.back)
        #expect(flow.phase == .touring(releases[0], step: 0))
        _ = flow.handle(.next)
        _ = flow.handle(.next)
        _ = flow.handle(.back)
        #expect(flow.phase == .touring(releases[0], step: 1))
    }

    /// The end has no number, and the steps before it do not count it.
    @Test func theEndIsNotCounted() {
        let steps = [TourStep(anchor: "a", title: "b", text: "c"), TourStep(anchor: "a", title: "b", text: "c", isEnd: true)]
        var flow = OnboardingFlow(offering: Release(version: ReleaseVersion("1.0")!, steps: steps))
        _ = flow.handle(.takeTour)
        #expect(flow.step?.count == 1)
        #expect(flow.end == nil)
        _ = flow.handle(.next)
        #expect(flow.end != nil)
        _ = flow.handle(.next)
        #expect(flow.step == nil)
    }

    /// The user has done the tour at its end: an interruption there does not offer it again.
    @Test func anInterruptionAtTheEndEndsTheTour() {
        let steps = [TourStep(anchor: "a", title: "b", text: "c"), TourStep(anchor: "a", title: "b", text: "", isEnd: true)]
        var flow = OnboardingFlow(offering: Release(version: ReleaseVersion("1.0")!, steps: steps))
        _ = flow.handle(.takeTour)
        _ = flow.handle(.next)
        #expect(flow.handle(.interrupt)?.reason == .toured)
        #expect(flow.phase == .idle)
    }

    /// A step needs no text.
    @Test func aStepNeedsNoText() throws {
        let step = try JSONDecoder().decode(TourStep.self, from: Data(#"{"anchor":"a","title":"b"}"#.utf8))
        #expect(step.text.isEmpty)
    }

    @Test func skipEndsTheTourAtAnyStep() {
        for stepsTaken in 0..<3 {
            let defaults = MemoryDefaults()
            let content = OnboardingContent(labels: Self.labels, releases: releases)
            let onboarding = Onboarding(version: "0.3.11", isNewInstall: false, anchors: Self.anchors, content: content, defaults: defaults)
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

    // MARK: - The content file

    @Test func aReleaseWithAStepForAnUnknownControlIsNeverOffered() {
        let content = OnboardingContent(labels: Self.labels, releases: releases)
        // The app has no "control3", which the newest release's third step names.
        let onboarding = Onboarding(version: "0.3.11", isNewInstall: false, anchors: ["control1", "control2"], content: content, defaults: defaults)
        #expect(onboarding.flow.phase == .idle)
        #expect(SeenReleases(defaults: defaults).entries.isEmpty)

        // A release whose steps the app knows is offered as usual.
        let next = Onboarding(version: "0.4.0", isNewInstall: false, anchors: ["control1", "control2"], content: content, defaults: defaults)
        #expect(next.flow.phase == .offered(releases[1]))
    }

    @Test func withNoContentNothingIsOffered() {
        let onboarding = Onboarding(version: "0.3.11", isNewInstall: false, anchors: Self.anchors, content: nil, defaults: defaults)
        #expect(onboarding.flow.phase == .idle)
        #expect(onboarding.labels == nil)
    }

    @Test func theLabelsTakeTheVersionAndTheStepsNumber() {
        #expect(Self.labels.offer(of: releases[0]) == "New in 0.3.11")
        #expect(Self.labels.progress(number: 2, count: 3) == "2 of 3")
    }

    @Test func aFileWithAMissingKeyOrAVersionThatIsNoneIsRefused() throws {
        let labels = #""labels":{"offer":"New in {version}","welcome":"w","takeTour":"a","dismiss":"b","progress":"{number} of {count}","skip":"c","back":"f","next":"d","done":"e"}"#
        func content(releases: String) throws -> OnboardingContent {
            try OnboardingContent(json: Data("{\(labels),\"releases\":\(releases)}".utf8))
        }
        let step = #"{"anchor":"hud","title":"Title","text":"Text."}"#

        #expect(try content(releases: #"[{"version":"1.2","steps":[\#(step)]}]"#).releases[0].changelog == nil)
        #expect(throws: DecodingError.self) { try content(releases: #"[{"version":"1.2 beta","steps":[\#(step)]}]"#) }
        #expect(throws: DecodingError.self) { try content(releases: #"[{"version":"new","steps":[\#(step)]}]"#) }
        // A release with no tour is in the changelog only.
        #expect(try content(releases: #"[{"version":"1.2","date":"2026-12-09","fixes":["Fix"]}]"#).releases[0].steps.isEmpty)
        #expect(Release(version: ReleaseVersion("1.2")!, date: "2026-12-09").dateText == "Dec 9, 2026")
        #expect(Release(version: ReleaseVersion("1.2")!, date: "soon").dateText == nil)
        #expect(throws: DecodingError.self) { try content(releases: #"[{"version":"1.2","steps":[{"anchor":"hud","text":"Text."}]}]"#) }
        #expect(throws: DecodingError.self) { try OnboardingContent(json: Data(#"{"releases":[]}"#.utf8)) }
    }

    /// A step that asks for an action goes on when the user does it, and not for another.
    @Test func aStepGoesOnWhenTheUserDoesItsAction() {
        let steps = [TourStep(anchor: "control1", title: "One", text: "Text", advance: "done1"), TourStep(anchor: "control2", title: "Two", text: "Text")]
        let release = Release(version: ReleaseVersion("1.0")!, steps: steps)
        var flow = OnboardingFlow(offering: release)
        _ = flow.handle(.did("done1"))
        #expect(flow.phase == .offered(release))

        _ = flow.handle(.takeTour)
        _ = flow.handle(.did("other"))
        #expect(flow.phase == .touring(release, step: 0))
        _ = flow.handle(.did("done1"))
        #expect(flow.phase == .touring(release, step: 1))
        _ = flow.handle(.did("done1"))
        #expect(flow.phase == .touring(release, step: 1))
    }

    /// The file that ships: it decodes, its versions are unique, and no text is empty or has
    /// an ellipsis. The UI's tests check its anchors against the HUD's.
    @Test func theBundledFileIsValid() throws {
        let file = try #require(OnboardingContent.bundledFile)
        let json = try Data(contentsOf: file)
        let content = try OnboardingContent(json: json)
        #expect(OnboardingContent.bundled == content)

        #expect(!content.releases.isEmpty)
        #expect(Set(content.releases.map(\.version)).count == content.releases.count)
        let labels = content.labels
        #expect(labels.offer(of: content.releases[0]).contains(content.releases[0].version.description))
        #expect(labels.progress(number: 7, count: 9).contains("7") && labels.progress(number: 7, count: 9).contains("9"))
        var texts = [labels.offer(of: content.releases[0]), labels.offer(of: content.releases[0], isWelcome: true), labels.takeTour, labels.dismiss, labels.progress(number: 1, count: 2), labels.skip, labels.back, labels.next, labels.done]
        for release in content.releases {
            #expect(!(release.changes.isEmpty && release.improvements.isEmpty && release.fixes.isEmpty), "\(release.version)")
            #expect(release.dateText != nil, "\(release.version)")
            texts += release.changes.flatMap { [$0.title, $0.text] } + release.improvements + release.fixes
            #expect(release.changelog.map { $0.scheme == "https" && $0.host != nil } ?? true, "\(release.version)")
            texts += release.steps.flatMap { [$0.anchor, $0.title] + ($0.text.isEmpty ? [] : [$0.text]) }
        }
        let welcome = try #require(content.welcome)
        #expect((1...10).contains(welcome.steps.count))
        // A step needs no text.
        texts += welcome.steps.flatMap { [$0.anchor, $0.title] + ($0.text.isEmpty ? [] : [$0.text]) }
        for text in texts {
            #expect(!text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            #expect(!text.contains("…") && !text.contains("..."), "\(text)")
        }
    }

    /// A key that the format does not have, such as a misspelt "changelog", would be dropped
    /// without a word.
    @Test func theBundledFileHasNoUnknownKeys() throws {
        let file = try #require(OnboardingContent.bundledFile)
        let json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        #expect(Set(json.keys) == ["labels", "releases", "welcome"])
        let welcome = try #require(json["welcome"] as? [String: Any])
        #expect(welcome["steps"] != nil)
        #expect(Set(welcome.keys).isSubset(of: ["steps", "page"]))
        for step in try #require(welcome["steps"] as? [[String: Any]]) {
            #expect(Set(step.keys).isSubset(of: ["anchor", "title", "text", "advance", "waits", "end"]), "\(step.keys)")
        }
        let labels = try #require(json["labels"] as? [String: Any])
        #expect(Set(labels.keys) == ["offer", "welcome", "takeTour", "dismiss", "progress", "skip", "back", "next", "done"])
        for release in try #require(json["releases"] as? [[String: Any]]) {
            #expect(Set(release.keys).isSubset(of: ["version", "date", "changelog", "changes", "improvements", "fixes", "steps", "page"]), "\(release.keys)")
            // A changelog that is no URL would decode as none.
            #expect(release["changelog"] == nil || (release["changelog"] as? String).flatMap(URL.init(string:)) != nil)
            for step in release["steps"] as? [[String: Any]] ?? [] {
                #expect(Set(step.keys).isSubset(of: ["anchor", "title", "text", "advance", "waits", "end"]), "\(step.keys)")
            }
            for change in release["changes"] as? [[String: Any]] ?? [] {
                #expect(Set(change.keys) == ["title", "text"], "\(change.keys)")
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

    @Test func upgradeNoticeAnnouncesOnceOnUpgradeOnly() {
        let content = OnboardingContent(
            labels: .init(offer: "", welcome: "", takeTour: "", dismiss: "", progress: "", skip: "", back: "", next: "", done: ""),
            releases: [
                Release(version: ReleaseVersion("0.3.13")!, improvements: ["Faster sessions."]),
                Release(version: ReleaseVersion("0.3.12")!, improvements: ["Setup checklist."]),
            ]
        )

        // New install records version without showing the upgrade toast.
        let fresh = MemoryDefaults()
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.13", isNewInstall: true, content: content, defaults: fresh) == nil)
        #expect(fresh.string(forKey: UpgradeNotice.lastVersionKey) == "0.3.13")

        // Existing user upgrading from 0.3.12 sees 0.3.13 once, then nil.
        let upgraded = MemoryDefaults()
        upgraded.set("0.3.12", forKey: UpgradeNotice.lastVersionKey)
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.13", isNewInstall: false, content: content, defaults: upgraded) == ReleaseVersion("0.3.13"))
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.13", isNewInstall: false, content: content, defaults: upgraded) == nil)

        // Existing user upgrading from a pre-tracking install (no LastLaunchedVersion) sees it once.
        let legacy = MemoryDefaults()
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.13", isNewInstall: false, content: content, defaults: legacy) == ReleaseVersion("0.3.13"))
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.13 (dev)", isNewInstall: false, content: content, defaults: legacy) == nil)

        // Silent background relaunch defers until the next interactive launch.
        let silent = MemoryDefaults()
        silent.set("0.3.12", forKey: UpgradeNotice.lastVersionKey)
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.13", isNewInstall: false, isSilentRelaunch: true, content: content, defaults: silent) == nil)
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.13", isNewInstall: false, isSilentRelaunch: false, content: content, defaults: silent) == ReleaseVersion("0.3.13"))

        // Version without changelog notes or downgrade shows nothing.
        let unlisted = MemoryDefaults()
        unlisted.set("0.3.12", forKey: UpgradeNotice.lastVersionKey)
        #expect(UpgradeNotice.upgradedVersion(running: "9.9.9", isNewInstall: false, content: content, defaults: unlisted) == nil)
        #expect(UpgradeNotice.upgradedVersion(running: "0.3.12", isNewInstall: false, content: content, defaults: upgraded) == nil)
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
