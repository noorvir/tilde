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

    /// Only Skip and the end end a tour: Esc does its own work, and the tour stays.
    @Test func escLeavesTheTour() {
        show(.open(SessionFlow.Open()))
        controller.onboarding.model.send(.takeTour)
        let step = controller.onboarding.model.flow.step?.number

        controller.escapePressed()
        #expect(controller.pauses == [.user])
        #expect(controller.onboarding.model.flow.step?.number == step)
        #expect(controller.onboarding.model.seen.entries.isEmpty)
    }

    /// A mode turned on during a tour of the HUD's root leaves the tour at its step, and the
    /// tour waits for the root.
    @Test func aModeTurnedOnDuringTheTourLeavesItAtItsStep() async throws {
        show(.open(root))
        controller.onboarding.model.send(.takeTour)
        controller.onboarding.model.send(.next)
        let step = controller.onboarding.model.flow.step?.number

        show(.open(SessionFlow.Open()))
        try await Task.sleep(for: .milliseconds(100))
        #expect(controller.onboarding.model.flow.step?.number == step)
        #expect(!controller.onboarding.showsOffer)
        #expect(controller.onboarding.coachMark(hudFrame: NSRect(x: 0, y: 0, width: 400, height: 80), bounds: NSRect(x: 0, y: 0, width: 1000, height: 800)) == nil)

        show(.open(root))
        #expect(controller.onboarding.model.flow.step?.number == step)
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
        if welcome.steps.contains(where: { HUDOnboarding.BrowserAnchor(rawValue: $0.anchor) != nil }) {
            #expect(welcome.page != nil)
        }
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

    /// A synthetic browser-page tour for testing browser anchors independently of `releases.json`.
    private static func browserTourContent() throws -> OnboardingContent {
        let labels = try #require(OnboardingContent.bundled?.labels)
        let release = Release(
            version: try #require(ReleaseVersion("0.9.0")),
            steps: [
                TourStep(anchor: "pageHeading", title: "Click the text", text: "Annotate is on.", advance: "commentOpened"),
                TourStep(anchor: "noteField", title: "Write a note", text: "Press Return.", advance: "noteSaved"),
                TourStep(anchor: "loginImport", title: "Import logins", text: "Click Import."),
                TourStep(anchor: "hud", title: "Hide the browser", text: "Press {startShortcut}.", advance: "sessionActive"),
            ],
            page: URL(string: "https://example.com")
        )
        return OnboardingContent(labels: labels, releases: [release])
    }

    /// "Take the tour" of a release with a page opens the page in Tilde's browser with
    /// Annotate on. The tour goes on through the comment and the note, which a tour on the
    /// HUD does not, and each of its actions takes it one step on.
    @Test func aTourWithAPageOpensItWithAnnotateOnAndGoesOnThroughANote() throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.9.0", content: try Self.browserTourContent(), defaults: defaults)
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
        #expect(onboarding.model.seen.hasSeen(try #require(ReleaseVersion("0.9.0"))))
    }

    /// A new install's first session offers the walkthrough under the HUD, as a release's
    /// tour is offered. "Take the tour" stays in the frontmost app (no browser opens) and
    /// walks through Annotate, Record, Draw, Use your apps, and Copy.
    @Test func aNewInstallsFirstSessionOffersTheWalkthrough() throws {
        let defaults = MemoryDefaults()
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        let onboarding = controller.onboarding
        show(.open(root))
        #expect(onboarding.showsOffer)
        #expect(onboarding.model.flow.isWelcome)

        onboarding.takeTour()
        #expect(controller.browser.window?.isVisible != true)
        #expect(onboarding.model.flow.step?.count == 5)
        let steps = try #require(OnboardingContent.bundled?.welcome).steps
        #expect(steps.map(\.anchor) == ["annotate", "record", "draw", "hud", "send", "hud"])
        // Each step has Next.
        #expect(steps.allSatisfy { !$0.waits })

        onboarding.did(.noteSaved)
        #expect(onboarding.model.flow.step?.number == 2)
        onboarding.did(.clipSaved)
        #expect(onboarding.model.flow.step?.number == 3)
        onboarding.model.send(.back)
        #expect(onboarding.model.flow.step?.number == 2)
        onboarding.model.send(.next)
        onboarding.did(.noteSaved)
        #expect(onboarding.model.flow.step?.number == 4)
        onboarding.did(.sessionInactive)
        #expect(onboarding.model.flow.step?.number == 4)
        onboarding.did(.sessionActive)
        #expect(onboarding.model.flow.step?.number == 5)
        onboarding.did(.reportSent)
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

    /// Updating from 0.3.11 to 0.3.12 offers no tour to existing users (0.3.12 has no new-feature tour).
    @Test func updatingTo0312OffersNoTourToExistingUsers() throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        let prior = HUDOnboarding(controller: controller, version: "0.3.11", defaults: defaults)
        prior.model.send(.dismiss)

        let updated = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        controller.onboarding = updated
        show(.open(root))
        #expect(updated.model.flow.phase == .idle)
        #expect(!updated.showsOffer)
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
        #expect(onboarding.model.flow.step?.number == 2)
        #expect(!onboarding.hidesTourForInactiveSession)

        var inactive = root
        inactive.isInactive = true
        show(.open(inactive))
        #expect(onboarding.hidesTourForInactiveSession)

        show(.open(root))
        for _ in 2..<4 {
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
        let steps = (content.welcome?.steps ?? []) + content.releases.flatMap(\.steps)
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
        let newest = try #require(content.releases.filter { !$0.steps.isEmpty }.max { $0.version < $1.version })
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        let onboarding = HUDOnboarding(controller: controller, version: newest.version.description, defaults: defaults)
        #expect(onboarding.model.flow.phase == .offered(newest))
    }

    /// A coach mark covers nothing of the HUD. While a bar is under the pill, a step on the
    /// pill has its coach mark under the bar, and at the pill when the bar is gone.
    @Test func aCoachMarkIsClearOfAllThatShowsUnderThePill() async throws {
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: MemoryDefaults())
        let onboarding = controller.onboarding
        show(.open(root))
        onboarding.model.send(.takeTour)
        for _ in 1..<4 {
            onboarding.model.send(.next)
        }
        #expect(onboarding.model.flow.step?.step.anchor == "hud")
        // Wait for step 4 to settle before opening Draw on top of it.
        try await until { onboarding.machine.preparedStep == 4 }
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

        var drawing = root
        drawing.canvas = .draw
        show(.open(drawing))
        try await until { frames().map { $0.stack.height > $0.pill.height + 20 } == true && onboarding.anchors.frames["drawBar"] != nil }
        let stack = HUDPanel.screenRect(ofContent: try #require(frames()).stack, inWindow: hudFrame)
        let underBar = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen)).placement
        #expect(!underBar.frame.intersects(stack))
        #expect(abs(underBar.frame.maxY - (stack.minY - 4)) < 0.01)

        show(.open(root))
        try await until { frames().map { $0.stack.height < $0.pill.height + 1 } == true }
        let pill = HUDPanel.screenRect(ofContent: try #require(frames()).pill, inWindow: hudFrame)
        let onPill = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen)).placement
        #expect(abs(onPill.frame.maxY - (pill.minY - 4)) < 0.01)
    }

    /// The explicit tour state machine syncs HUD modes, ignores its own requested mode
    /// transitions, waits while preview is open, and hides when paused or inactive.
    @Test func theTourStateMachineHandlesModesPreviewAndPausesExplicitly() throws {
        let welcome = try #require(OnboardingContent.bundled?.welcome)
        let release = Release(version: try #require(ReleaseVersion("0")), steps: welcome.steps)
        var flow = OnboardingFlow(offering: release, isWelcome: true)
        _ = flow.handle(.takeTour)

        var machine = HUDTourMachine()
        func snap(
            mode: HUDTourMachine.Mode = .noMode, isInactive: Bool = false, isPausedForOtherApp: Bool = false,
            hasOpenPreview: Bool = false, sessionOpen: Bool = true
        ) -> HUDTourMachine.Snapshot {
            HUDTourMachine.Snapshot(
                sessionOpen: sessionOpen, mode: mode, isInactive: isInactive, isPausedForOtherApp: isPausedForOtherApp,
                hasOpenComment: false, commentHasText: false, hasOpenPreview: hasOpenPreview,
                hasRoomForOnboarding: true, hasBrowserSheet: false, browserTarget: .none
            )
        }

        // Entering Step 1 (annotate) dispatches .toggleAnnotating.
        let enter1 = machine.reconcile(flow: flow, snapshot: snap(mode: .noMode))
        #expect(enter1 == [.dispatchSession(.toggleAnnotating)])
        #expect(machine.phase == .coachMark(step: 1, anchor: "annotate"))

        // Observing the requested .annotate mode does not advance the step.
        let afterAnnotate = machine.reconcile(flow: flow, snapshot: snap(mode: .annotate))
        #expect(afterAnnotate.isEmpty)

        // User switching to Record on Step 1 advances to Step 2.
        let userRecord = machine.reconcile(flow: flow, snapshot: snap(mode: .record))
        #expect(userRecord == [.sendOnboarding(.next)])
        _ = flow.handle(.next)
        #expect(machine.reconcile(flow: flow, snapshot: snap(mode: .record)).isEmpty)
        #expect(machine.phase == .coachMark(step: 2, anchor: "record"))

        // Saving a clip while Preview is open waits to activate Draw until Preview closes.
        _ = flow.handle(.did("clipSaved"))
        let whilePreview = machine.reconcile(flow: flow, snapshot: snap(mode: .record, hasOpenPreview: true))
        #expect(whilePreview.isEmpty)
        #expect(machine.phase == .waiting(step: 3, anchor: "draw"))

        let afterPreview = machine.reconcile(flow: flow, snapshot: snap(mode: .record, hasOpenPreview: false))
        #expect(afterPreview == [.dispatchSession(.startDrawing)])
        #expect(machine.phase == .coachMark(step: 3, anchor: "draw"))
        #expect(machine.reconcile(flow: flow, snapshot: snap(mode: .draw)).isEmpty)

        // Closing Draw advances to Step 4 (Use your apps), which stays visible while inactive.
        let drawClosed = machine.reconcile(flow: flow, snapshot: snap(mode: .noMode))
        #expect(drawClosed == [.sendOnboarding(.next)])
        _ = flow.handle(.next)
        #expect(machine.reconcile(flow: flow, snapshot: snap(mode: .noMode)).isEmpty)
        #expect(machine.phase == .coachMark(step: 4, anchor: "hud"))

        // Going inactive on Step 4 keeps Step 4 visible.
        let wentInactive = machine.reconcile(flow: flow, snapshot: snap(mode: .noMode, isInactive: true))
        #expect(wentInactive == [.sendOnboarding(.did("sessionInactive"))])
        #expect(machine.phase == .coachMark(step: 4, anchor: "hud"))

        // Clicking Next while inactive reactivates the session for Step 5 (Copy).
        _ = flow.handle(.next)
        let nextWhileInactive = machine.reconcile(flow: flow, snapshot: snap(mode: .noMode, isInactive: true))
        #expect(nextWhileInactive == [.dispatchSession(.activate)])
        #expect(machine.reconcile(flow: flow, snapshot: snap(mode: .noMode, isInactive: false)) == [.sendOnboarding(.did("sessionActive"))])
        #expect(machine.phase == .coachMark(step: 5, anchor: "send"))

        // Closing the session interrupts and resets to idle.
        let closed = machine.reconcile(flow: flow, snapshot: snap(sessionOpen: false))
        #expect(closed == [.sendOnboarding(.interrupt)])
        #expect(machine.phase == .idle)
    }

    /// When a browser anchor is missing (such as when the browser is closed or on another
    /// page), the coach mark falls back to the HUD pill so Skip and Next stay reachable.
    @Test func aMissingBrowserTargetFallsBackToTheHUD() async throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.9.0", content: try Self.browserTourContent(), defaults: defaults)
        let onboarding = controller.onboarding
        show(.open(root))
        let content = NSSize(width: 700, height: 400)
        let screen = NSRect(x: 0, y: 0, width: 1920, height: 1080)
        let hudFrame = NSRect(origin: NSPoint(x: 600, y: screen.maxY - content.height), size: content)
        let window = NSWindow(contentRect: hudFrame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        try await until { onboarding.anchors.frames["hud"] != nil }

        onboarding.showTours(beside: window)
        onboarding.model.send(.takeTour)
        #expect(onboarding.model.flow.step?.step.anchor == "pageHeading")
        try await until { onboarding.coachMark(hudFrame: hudFrame, bounds: screen) != nil }
        let placement = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen)).placement
        let pill = HUDPanel.screenRect(ofContent: try #require(onboarding.anchors.frames["hud"]), inWindow: hudFrame)
        #expect(abs(placement.frame.maxY - (pill.minY - 4)) < 0.01)
    }

    /// Leaving the note step with an empty comment box closes it so the next HUD step can show.
    @Test func leavingTheNoteStepClosesAnEmptyCommentBox() async throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.9.0", content: try Self.browserTourContent(), defaults: defaults)
        let onboarding = controller.onboarding
        let hud = NSWindow(contentRect: NSRect(x: 400, y: 800, width: 520, height: 60), styleMask: .borderless, backing: .buffered, defer: true)
        onboarding.showTours(beside: hud)
        show(.open(SessionFlow.Open()))
        onboarding.model.send(.takeTour)

        controller.openComposer(NewNote(target: .region, frame: CGRect(x: 100, y: 100, width: 80, height: 40), marker: CGPoint(x: 180, y: 100), chip: "Region"))
        try await until { onboarding.model.flow.step?.step.anchor == "noteField" }
        #expect(controller.commentBox.pending != nil)

        onboarding.model.send(.next)
        try await until { controller.commentBox.pending == nil }
        #expect(onboarding.model.flow.step?.step.anchor != "noteField")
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
