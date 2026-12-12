@testable import TildeUI
import TildeCore
import TildeOnboarding
import AppKit
import SwiftUI
import Testing

/// How the HUD connects the onboarding of a release: when the offer has room, what ends a
/// tour, and where a step's coach mark goes for the HUD's real controls.
@MainActor
@Suite(.serialized)
struct OnboardingTests {
    let controller: AnnotationController

    init() async throws {
        controller = try await Fixtures.controller()
        // A user who has had a session before, on a version with a release they have not seen.
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.11", defaults: defaults)
    }

    private var root: SessionFlow.Open {
        SessionFlow.Open(pauses: [.user])
    }

    private func show(_ mode: SessionFlow.Mode, drafts: [Draft] = []) {
        controller.setStateForTesting(session: Fixtures.session(), drafts: drafts, mode: mode)
    }

    // MARK: - The offer

    @Test func theOfferShowsWhileTheHUDHasNoModeOnAndNothingElseOnShow() {
        show(.open(root))
        #expect(controller.onboarding.showsOffer)

        // An inactive session keeps the offer: it greys with the HUD.
        var inactive = root
        inactive.isInactive = true
        show(.open(inactive))
        #expect(controller.onboarding.showsOffer)
    }

    @Test func theOfferWaitsWhileAModeIsOn() {
        var draw = root
        draw.canvas = .draw
        var wireframe = root
        wireframe.canvas = .wireframe
        let modes = [
            SessionFlow.Open(), draw, wireframe, SessionFlow.Open(activity: .recording(.ready), pauses: [.user]),
            SessionFlow.Open(activity: .picking(isPickerOpen: true), pauses: [.user]), SessionFlow.Open(pauses: [.user, .hold]),
        ]
        for open in modes {
            show(.open(open))
            #expect(!controller.onboarding.showsOffer, "\(open)")
        }
    }

    @Test func theOfferWaitsWhileSomethingElseIsOnShow() {
        var question = root
        question.question = .cancelSession
        var preview = root
        preview.panel = .preview
        for open in [question, preview] {
            show(.open(open), drafts: Fixtures.drafts(2))
            #expect(!controller.onboarding.showsOffer, "\(open)")
        }

        show(.sending(operation: 0, returnTo: root))
        #expect(!controller.onboarding.showsOffer)
        show(.sent(operation: 0))
        #expect(!controller.onboarding.showsOffer)

        controller.setStateForTesting(session: Fixtures.session(), mode: .open(root), browserAccessoryURL: URL(string: "https://example.com"))
        #expect(!controller.onboarding.showsOffer)
        controller.setStateForTesting(session: Fixtures.session(), mode: .open(root), pauseNotice: .escape)
        #expect(!controller.onboarding.showsOffer)
        controller.setStateForTesting(session: Fixtures.session(), mode: .open(root), notice: .recordingStopped)
        #expect(!controller.onboarding.showsOffer)
        controller.setStateForTesting(session: Fixtures.session(), mode: .open(root), isHUDInBrowser: true)
        #expect(!controller.onboarding.showsOffer)

        // The list shows only with notes in it.
        show(.open(root), drafts: Fixtures.drafts(2))
        controller.hud.showsList = true
        #expect(!controller.onboarding.showsOffer)
        show(.open(root))
        #expect(controller.onboarding.showsOffer)
    }

    @Test func theOfferComesBackWhenTheHUDHasRoomAgain() {
        show(.open(SessionFlow.Open()))
        #expect(!controller.onboarding.showsOffer)
        show(.open(root))
        #expect(controller.onboarding.showsOffer)
    }

    @Test func aDismissedOfferIsGone() {
        show(.open(root))
        controller.onboarding.model.send(.dismiss)
        #expect(!controller.onboarding.showsOffer)
    }

    // MARK: - The tour

    @Test func escEndsTheTourAndKeepsTheSession() {
        show(.open(root))
        controller.onboarding.model.send(.takeTour)
        #expect(controller.onboarding.model.flow.step != nil)

        controller.escapePressed()
        #expect(controller.onboarding.model.flow.phase == .idle)
        #expect(controller.onboarding.model.seen.entries.map(\.reason) == [.toured])
        #expect(controller.mode == .open(root))
        #expect(controller.confirmation == nil)
    }

    @Test func aModeTurnedOnDuringTheTourPutsTheOfferBack() async throws {
        show(.open(root))
        controller.onboarding.model.send(.takeTour)

        show(.open(SessionFlow.Open()))
        try await until { controller.onboarding.model.flow.step == nil }
        #expect(!controller.onboarding.showsOffer)
        #expect(controller.onboarding.model.seen.entries.isEmpty)

        show(.open(root))
        #expect(controller.onboarding.showsOffer)
    }

    /// The content file's anchors are the HUD's, so every release in it can be offered, and
    /// the README beside the file lists every anchor for who edits it.
    @Test func theContentFileNamesOnlyControlsOfTheHUDAndItsREADMEListsThemAll() throws {
        let content = try #require(OnboardingContent.bundled)
        for step in content.releases.flatMap(\.steps) {
            #expect(HUDOnboarding.Anchor(rawValue: step.anchor) != nil || HUDOnboarding.BrowserAnchor(rawValue: step.anchor) != nil, "\(step.anchor)")
        }
        let welcome = try #require(content.welcome)
        for step in welcome.steps {
            #expect(HUDOnboarding.Anchor(rawValue: step.anchor) != nil || HUDOnboarding.BrowserAnchor(rawValue: step.anchor) != nil, "\(step.anchor)")
            #expect(step.advance.map { HUDOnboarding.Action(rawValue: $0) != nil } ?? true, "\(step.anchor)")
        }
        #expect(welcome.page != nil)
        // A step that points at a page has a page to open.
        for release in content.releases where release.steps.contains(where: { HUDOnboarding.BrowserAnchor(rawValue: $0.anchor) != nil }) {
            #expect(release.page != nil, "\(release.version)")
        }

        let readme = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/TildeOnboarding/Resources/README.md")
        let rows = try String(contentsOf: readme, encoding: .utf8).components(separatedBy: "## Anchors")[1].components(separatedBy: "\n## ")[0]
            .split(separator: "\n").filter { $0.hasPrefix("| `") }
        let listed = rows.compactMap { $0.split(separator: "`").dropFirst().first.map(String.init) }
        #expect(listed.sorted() == HUDOnboarding.Anchor.allCases.map(\.rawValue).sorted())
    }

    /// "Take the tour" of a release with a page opens the page in Tilde's browser with
    /// Annotate on. The tour goes on through the comment and the note, which a tour on the
    /// HUD does not, and each of its actions takes it one step on.
    @Test func aTourWithAPageOpensItWithAnnotateOnAndGoesOnThroughANote() throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        let onboarding = controller.onboarding
        show(.open(root))
        defer { controller.browser.close() }

        onboarding.takeTour()
        #expect(controller.browser.window?.isVisible == true)
        #expect(controller.pauses.isEmpty)
        #expect(onboarding.model.flow.step?.number == 1)

        onboarding.did(.commentOpened)
        #expect(onboarding.model.flow.step?.number == 2)
        onboarding.did(.noteSaved)
        #expect(onboarding.model.flow.step?.number == 3)
        // Out of order, an action does nothing. The login import's step has Next only.
        onboarding.did(.commentOpened)
        onboarding.did(.sessionActive)
        #expect(onboarding.model.flow.step?.number == 3)
        onboarding.model.send(.next)
        #expect(onboarding.model.flow.step?.number == 4)
        onboarding.did(.sessionActive)
        #expect(onboarding.model.flow.step == nil)
        #expect(onboarding.model.seen.hasSeen(try #require(ReleaseVersion("0.3.12"))))
    }

    /// A new install's first session offers the walkthrough under the HUD, as a release's
    /// tour is offered. "Take the tour" opens its page in Tilde's browser with Annotate on.
    /// The tour goes: a click on the page, a note, Record, Draw, and the session inactive
    /// and active again. It shows one time.
    @Test func aNewInstallsFirstSessionOffersTheWalkthrough() throws {
        let defaults = MemoryDefaults()
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        let onboarding = controller.onboarding
        show(.open(root))
        defer { controller.browser.close() }
        #expect(onboarding.showsOffer)
        #expect(onboarding.model.flow.isWelcome)

        onboarding.takeTour()
        #expect(controller.browser.window?.isVisible == true)
        #expect(controller.pauses.isEmpty)
        #expect(onboarding.model.flow.step?.count == 8)
        let steps = try #require(OnboardingContent.bundled?.welcome).steps
        #expect(steps.map(\.anchor) == ["pageHeading", "noteField", "record", "recordSource", "recordStart", "draw", "drawBar", "hud", "hud", "hud"])
        // The steps that only the user's action takes on have no Next.
        #expect(steps.map(\.waits) == [true, true, false, false, false, false, false, true, true, false])

        onboarding.did(.commentOpened)
        onboarding.did(.noteSaved)
        #expect(onboarding.model.flow.step?.number == 3)
        onboarding.did(.recordOpened)
        #expect(onboarding.model.flow.step?.number == 4)
        onboarding.model.send(.back)
        #expect(onboarding.model.flow.step?.number == 3)
        onboarding.model.send(.next)
        onboarding.model.send(.next)
        onboarding.model.send(.next)
        onboarding.did(.drawOpened)
        onboarding.model.send(.next)
        #expect(onboarding.model.flow.step?.number == 8)
        // Active again does nothing before the session was inactive.
        onboarding.did(.sessionActive)
        #expect(onboarding.model.flow.step?.number == 8)
        onboarding.did(.sessionInactive)
        #expect(onboarding.model.flow.step?.number == 9)
        onboarding.did(.sessionActive)
        // The end: a line under the HUD and no coach mark.
        #expect(onboarding.endTitle == "You're all set")
        #expect(onboarding.coachMark(hudFrame: NSRect(x: 0, y: 0, width: 400, height: 80), bounds: NSRect(x: 0, y: 0, width: 1000, height: 800)) == nil)
        onboarding.model.send(.next)
        #expect(onboarding.model.flow.step == nil)

        // A later launch: no walkthrough, and no tour of the release the install began at.
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        show(.open(root))
        #expect(!controller.onboarding.showsOffer)
    }

    /// A session that closes in the walkthrough puts its offer back for the next one, and a
    /// dismissed offer is gone.
    @Test func theWalkthroughComesBackAfterAClosedSessionAndNotAfterDismiss() async throws {
        let defaults = MemoryDefaults()
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        let onboarding = controller.onboarding
        show(.open(root))
        onboarding.model.send(.takeTour)

        controller.setStateForTesting(session: nil, drafts: [], mode: .idle)
        try await until { onboarding.model.flow.step == nil }
        show(.open(root))
        #expect(onboarding.showsOffer)

        onboarding.model.send(.dismiss)
        #expect(!onboarding.showsOffer)
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        show(.open(root))
        #expect(!controller.onboarding.showsOffer)
    }

    /// The tour is part of the session: while the session is inactive, its coach mark is
    /// off the screen. The step that asks for the active session stays.
    @Test func anInactiveSessionHidesTheTourButForTheStepThatAsksToComeBack() throws {
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: MemoryDefaults())
        let onboarding = controller.onboarding
        let hud = NSWindow(contentRect: NSRect(x: 400, y: 800, width: 520, height: 60), styleMask: .borderless, backing: .buffered, defer: true)
        onboarding.showTours(beside: hud)
        show(.open(root))
        onboarding.model.send(.takeTour)
        onboarding.model.send(.next)
        onboarding.model.send(.next)
        #expect(onboarding.model.flow.step?.number == 3)
        #expect(!onboarding.hidesTourForInactiveSession)

        var inactive = root
        inactive.isInactive = true
        show(.open(inactive))
        #expect(onboarding.hidesTourForInactiveSession)

        show(.open(root))
        for _ in 3..<8 {
            onboarding.model.send(.next)
        }
        #expect(onboarding.model.flow.step?.step.advance == HUDOnboarding.Action.sessionActive.rawValue)
        show(.open(inactive))
        #expect(!onboarding.hidesTourForInactiveSession)
    }

    /// A step's text names the shortcut that the user has set: the content file asks for it
    /// by name, and asks for no value that the HUD does not have.
    @Test func aStepNamesTheShortcutThatTheUserHasSet() throws {
        let content = try #require(OnboardingContent.bundled)
        let steps = content.releases.flatMap(\.steps)
        for name in steps.flatMap(\.valueNames) {
            #expect(HUDOnboarding.Value(rawValue: name) != nil, "\(name)")
        }
        for text in steps.flatMap({ [$0.title, $0.text] }) {
            #expect(!text.contains("Control") && !text.contains("⌃"), "\(text)")
        }

        for action in steps.compactMap(\.advance) {
            #expect(HUDOnboarding.Action(rawValue: action) != nil, "\(action)")
        }

        let step = TourStep(anchor: "hud", title: "{startShortcut} switches", text: "Press {startShortcut}, then {other}.")
        let filled = step.filled(with: ["startShortcut": "⌥⌥"])
        #expect(filled.title == "⌥⌥ switches")
        #expect(filled.text == "Press ⌥⌥, then {other}.")
        #expect(step.valueNames == ["startShortcut", "other"])
    }

    @Test func theBundledReleaseIsOfferedAndItsTourHasItsSteps() throws {
        let content = try #require(OnboardingContent.bundled)
        let newest = try #require(content.releases.max { $0.version < $1.version })
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        let onboarding = HUDOnboarding(controller: controller, version: newest.version.description, defaults: defaults)
        #expect(onboarding.model.flow.phase == .offered(newest))
    }

    /// A coach mark covers nothing of the HUD, and its arrow is on its control. The step on
    /// Draw's bar is under the bar. A step on the pill has no coach mark while the bar is
    /// under the pill, and has it at the pill when the bar is gone.
    @Test func aCoachMarkIsClearOfAllThatShowsUnderThePill() async throws {
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: MemoryDefaults())
        let onboarding = controller.onboarding
        show(.open(root))
        onboarding.model.send(.takeTour)
        for _ in 1..<6 {
            onboarding.model.send(.next)
        }
        #expect(onboarding.model.flow.step?.step.anchor == "drawBar")
        let content = NSSize(width: 700, height: 400)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: content), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        let screen = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let hudFrame = NSRect(origin: NSPoint(x: 600, y: screen.maxY - content.height), size: content)
        func frames() -> (pill: CGRect, stack: CGRect)? {
            guard let pill = onboarding.anchors.frames["hud"], let stack = onboarding.anchors.frames[HUDOnboarding.stackAnchor] else {
                return nil
            }
            return (pill, stack)
        }

        // Its bar is not on show: no coach mark.
        try await until { frames() != nil }
        #expect(onboarding.coachMark(hudFrame: hudFrame, bounds: screen) == nil)

        var drawing = root
        drawing.canvas = .draw
        show(.open(drawing))
        try await until { frames().map { $0.stack.height > $0.pill.height + 20 } == true && onboarding.anchors.frames["drawBar"] != nil }
        let stack = HUDPanel.screenRect(ofContent: try #require(frames()).stack, inWindow: hudFrame)
        let bar = HUDPanel.screenRect(ofContent: try #require(onboarding.anchors.frames["drawBar"]), inWindow: hudFrame)
        let onBar = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen)).placement
        #expect(!onBar.frame.intersects(stack))
        #expect(abs(onBar.frame.maxY - (bar.minY - 4)) < 0.01)
        #expect(abs(onBar.frame.minX + onBar.arrow.x - bar.midX) < 0.01)

        // The next step is on the pill, and the bar is still under it.
        onboarding.model.send(.next)
        #expect(onboarding.model.flow.step?.step.anchor == "hud")
        #expect(onboarding.coachMark(hudFrame: hudFrame, bounds: screen) == nil)

        show(.open(root))
        try await until { frames().map { $0.stack.height < $0.pill.height + 1 } == true }
        let pill = HUDPanel.screenRect(ofContent: try #require(frames()).pill, inWindow: hudFrame)
        let onPill = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen)).placement
        #expect(abs(onPill.frame.maxY - (pill.minY - 4)) < 0.01)
    }

    /// The tour follows Draw: on takes the step that asks for it to the step on its bar, and
    /// off takes that step on.
    @Test func theTourFollowsAModeOnAndOff() async throws {
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: MemoryDefaults())
        let onboarding = controller.onboarding
        show(.open(root))
        onboarding.model.send(.takeTour)
        for _ in 1..<5 {
            onboarding.model.send(.next)
        }
        #expect(onboarding.model.flow.step?.step.anchor == "draw")

        var drawing = root
        drawing.canvas = .draw
        show(.open(drawing))
        try await until { onboarding.model.flow.step?.step.anchor == "drawBar" }
        show(.open(root))
        try await until { onboarding.model.flow.step?.number == 7 }
    }

    /// The HUD's real controls, laid out in a window that is not on screen, give each
    /// step's coach mark its place: wherever the HUD's window is, the arrow's tip is under
    /// or over the middle of the step's control, and the coach mark is whole on the screen.
    @Test func aCoachMarkPointsAtItsControlWhereverTheHUDIs() async throws {
        show(.open(root))
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 400)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: content), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        try await until { HUDOnboarding.Anchor.allCases.filter(\.isInPill).allSatisfy { onboarding.anchors.frames[$0.rawValue] != nil } }
        let frames = onboarding.anchors.frames
        let pill = try #require(frames["hud"])
        #expect(pill.width == HUDView.width)

        let screen = NSRect(x: -1920, y: 200, width: 1920, height: 1080)
        // At the top left, the top right and the bottom of the screen, as far as a drag takes it.
        let origins = [
            NSPoint(x: screen.minX - 60, y: screen.maxY - content.height), NSPoint(x: screen.maxX - content.width + 60, y: screen.maxY - content.height),
            NSPoint(x: screen.midX, y: screen.minY + 76 - content.height),
        ]
        onboarding.model.send(.takeTour)
        let steps = try #require(OnboardingContent.bundled?.releases.first { $0.version == ReleaseVersion("0.3.11") }?.steps)
        for anchor in steps.map(\.anchor) {
            #expect(onboarding.model.flow.step?.step.anchor == anchor)
            let control = try #require(frames[anchor])
            for origin in origins {
                let hudFrame = NSRect(origin: origin, size: content)
                let placement = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen)).placement
                let card = placement.frame
                #expect(card.width == CoachMark.width)
                #expect(screen.contains(card), "\(anchor) at \(origin)")
                #expect(abs(card.minX + placement.arrow.x - (hudFrame.minX + control.midX)) < 0.01, "\(anchor) at \(origin)")
                // Clear of the pill, 4 pt from its edge, with the arrow on the pill's side.
                let pillOnScreen = HUDPanel.screenRect(ofContent: pill, inWindow: hudFrame)
                if origin.y == origins[2].y {
                    #expect(placement.arrow.edge == .bottom)
                    #expect(abs(card.minY - (pillOnScreen.maxY + 4)) < 0.01)
                } else {
                    #expect(placement.arrow.edge == .top)
                    #expect(abs(card.maxY - (pillOnScreen.minY - 4)) < 0.01)
                }
            }
            onboarding.model.send(.next)
        }
        #expect(onboarding.model.flow.phase == .idle)
    }
}
