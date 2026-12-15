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

    private func tearDownTour(window: NSWindow) {
        controller.areaSelection.close()
        controller.drawing.panel.hide()
        show(.idle)
        window.contentView = nil
        window.orderOut(nil)
    }

    // MARK: - The offer

    @Test func theOfferShowsWhileTheHUDHasNoBarBelowAndNothingElseOnShow() {
        show(.open(root))
        #expect(controller.onboarding.showsOffer)

        // Annotate mode has no bar below the pill, so the chip shows right away.
        show(.open(SessionFlow.Open()))
        #expect(controller.onboarding.showsOffer)

        // An inactive session keeps the offer: it greys with the HUD.
        var inactive = root
        inactive.isInactive = true
        show(.open(inactive))
        #expect(controller.onboarding.showsOffer)
    }

    @Test func theOfferWaitsWhileABarOrHoldModeIsOn() {
        var draw = root
        draw.isDrawing = true
        let modes = [
            draw, SessionFlow.Open(activity: .recording(.ready), pauses: [.user]),
            SessionFlow.Open(activity: .picking(.picker), pauses: [.user]), SessionFlow.Open(pauses: [.user, .hold]),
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
        var draw = root
        draw.isDrawing = true
        show(.open(draw))
        #expect(!controller.onboarding.showsOffer)
        show(.open(SessionFlow.Open()))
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
            #expect(HUDOnboarding.Anchor(rawValue: step.anchor) != nil, "\(step.anchor)")
        }
        let welcome = try #require(content.welcome)
        for step in welcome.steps {
            #expect(HUDOnboarding.Anchor(rawValue: step.anchor) != nil, "\(step.anchor)")
            #expect(step.advance.map { HUDOnboarding.Action(rawValue: $0) != nil } ?? true, "\(step.anchor)")
        }

        let readme = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../Sources/TildeOnboarding/Resources/README.md")
        let rows = try String(contentsOf: readme, encoding: .utf8).components(separatedBy: "## Anchors")[1].components(separatedBy: "\n## ")[0]
            .split(separator: "\n").filter { $0.hasPrefix("| `") }
        let listed = rows.compactMap { $0.split(separator: "`").dropFirst().first.map(String.init) }
        #expect(listed.sorted() == HUDOnboarding.Anchor.allCases.map(\.rawValue).sorted())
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

    /// Updating from 0.3.11 to 0.3.12 offers the compact changelog chip (no tour) and opens
    /// Settings on Changelog when clicked.
    @Test func updatingTo0312OffersChangelogChipOnlyToExistingUsers() throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        let prior = HUDOnboarding(controller: controller, version: "0.3.11", defaults: defaults)
        prior.model.send(.dismiss)

        let updated = HUDOnboarding(controller: controller, version: "0.3.12", defaults: defaults)
        var openedChangelog = false
        updated.onOpenChangelog = { openedChangelog = true }
        controller.onboarding = updated
        show(.open(root))
        let offer = try #require(updated.model.flow.offer(mayShow: true))
        #expect(offer.version == ReleaseVersion("0.3.12"))
        #expect(offer.steps.isEmpty)
        #expect(updated.showsOffer)

        updated.openChangelog()
        #expect(openedChangelog)
        #expect(!updated.showsOffer)
        #expect(updated.model.flow.phase == .idle)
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
    @Test func anInactiveSessionHidesTheTourButForTheStepThatAsksToComeBack() async throws {
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.12", defaults: MemoryDefaults())
        let onboarding = controller.onboarding
        let hud = NSWindow(contentRect: NSRect(x: 400, y: 800, width: 520, height: 60), styleMask: .borderless, backing: .buffered, defer: true)
        onboarding.showTours(beside: hud)
        defer { tearDownTour(window: hud) }
        show(.open(root))
        onboarding.model.send(.takeTour)
        onboarding.model.send(.next)
        try await until { onboarding.machine.phase == .coachMark(step: 2, anchor: "record") }

        var inactive = root
        inactive.isInactive = true
        show(.open(inactive))
        try await until { onboarding.machine.phase == .waiting(step: 2, anchor: "record") }

        show(.open(root))
        for _ in 2..<4 {
            onboarding.model.send(.next)
        }
        #expect(onboarding.model.flow.step?.step.advance == HUDOnboarding.Action.sessionActive.rawValue)
        show(.open(inactive))
        try await until { onboarding.machine.phase == .coachMark(step: 4, anchor: "hud") }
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
        drawing.isDrawing = true
        show(.open(drawing))
        try await until { frames().map { $0.stack.height > $0.pill.height + 20 } == true }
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
            hasOpenPreview: Bool = false, hasQuestion: Bool = false, sessionOpen: Bool = true, canSwitchMode: Bool? = nil
        ) -> HUDTourMachine.Snapshot {
            HUDTourMachine.Snapshot(
                sessionOpen: sessionOpen, mode: mode, isInactive: isInactive, isPausedForOtherApp: isPausedForOtherApp,
                hasOpenComment: false, commentHasText: false, hasOpenPreview: hasOpenPreview, hasQuestion: hasQuestion,
                hasRoomForOnboarding: true, canSwitchMode: canSwitchMode ?? (!hasOpenPreview && !hasQuestion)
            )
        }

        // While a confirmation question is open, the coach mark hides and entering Step 1 waits
        // without advancing preparedStep or poisoning requestedMode.
        let blocked = machine.reconcile(flow: flow, snapshot: snap(mode: .noMode, hasQuestion: true))
        #expect(blocked.isEmpty)
        #expect(machine.preparedStep == nil)
        #expect(machine.phase == .waiting(step: 1, anchor: "annotate"))

        // Entering Step 1 (annotate) once unblocked dispatches .toggleAnnotating.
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

    /// The HUD's real controls, laid out in a window that is not on screen, give each
    /// step's coach mark its place: wherever the HUD's window is, the arrow's tip is under
    /// or over the middle of the step's control, and the coach mark is whole on the screen.
    @Test func aCoachMarkPointsAtItsControlWhereverTheHUDIs() async throws {
        show(.open(root))
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 400)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: content), styleMask: [.borderless], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        let pillAnchors: [HUDOnboarding.Anchor] = [.hud, .status, .modes, .send, .annotate, .record, .draw]
        try await until { pillAnchors.allSatisfy { onboarding.anchors.frames[$0.rawValue] != nil } }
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

    /// Taking the 0.3.16 tour always opens the source dropdown (even when the user previously
    /// Taking the 0.3.16 tour starts in Draw mode pointing at the Wireframe button (step 1),
    /// advances on Next to Record's compact source dropdown pointing right of "Select screen area"
    /// without overwriting `ChoosesInPicker` (step 2), and enters "You're all set" when "Select
    /// screen area" is chosen while keeping the user in area mode.
    @Test func release0316TourStartsWithWireframesAndWalksToScreenArea() async throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.16", defaults: defaults)
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 600)
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let hudFrame = NSRect(x: 406, y: screen.maxY - content.height, width: content.width, height: content.height)
        let window = NSPanel(contentRect: hudFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        onboarding.showTours(beside: window)
        defer { tearDownTour(window: window) }

        // Simulate a user who previously opened the full window picker.
        show(.open(SessionFlow.Open()))
        controller.dispatch(.toggleRecordingMode)
        controller.dispatch(.pickSource)
        controller.dispatch(.openPicker)
        controller.dispatch(.toggleRecordingMode)
        show(.open(root))
        try await until { onboarding.anchors.frames["hud"] != nil }
        #expect(controller.flow.choosesInPicker)
        #expect(onboarding.showsOffer)

        // Step 1: Introducing wireframes in Draw mode.
        onboarding.takeTour()
        try await until {
            controller.isDrawing
                && onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool")
                && onboarding.anchors.frames["wireframeTool"] != nil
        }
        let step1Placed = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen, verifiedVisible: true))
        #expect(step1Placed.placement.arrow.edge == .top)

        // Clicking the Wireframe tool keeps Step 1 open so the user can sketch before clicking Next.
        controller.setDrawingTool("wireframe")
        #expect(onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool"))

        // Step 2: Record a screen area opens the compact source dropdown without mutating ChoosesInPicker.
        onboarding.advanceTour()
        try await until {
            controller.isPickingOnScreen
                && onboarding.machine.phase == .coachMark(step: 2, anchor: "screenArea")
                && onboarding.anchors.frames["screenArea"] != nil
        }
        #expect(!controller.isSourcePickerOpen)

        let row = try #require(onboarding.anchors.frames["screenArea"])
        let rowOnScreen = HUDPanel.screenRect(ofContent: row, inWindow: hudFrame)
        let recordStart = try #require(onboarding.anchors.frames["recordStart"])
        let recordBarBottom = HUDPanel.screenRect(ofContent: recordStart, inWindow: hudFrame).minY
        let placed = try #require(onboarding.coachMark(hudFrame: hudFrame, bounds: screen, verifiedVisible: true))
        #expect(placed.placement.arrow.edge == .leading)
        #expect(placed.placement.frame.minX > rowOnScreen.maxX)
        #expect(placed.placement.frame.maxY <= recordBarBottom)
        #expect(abs((placed.placement.frame.maxY - placed.placement.arrow.x) - rowOnScreen.midY) < 0.01)

        // Choosing "Select screen area" opens area selection and finishes with "You're all set"
        // without closing the area mode the user just entered.
        controller.dispatch(.selectArea)
        try await until {
            onboarding.machine.phase == .ended
                && onboarding.endTitle == "You're all set"
        }
        #expect(controller.isPickingArea || controller.isAreaClipSource)
        #expect(controller.flow.choosesInPicker)
    }

    /// Skipping the 0.3.16 tour preserves `ChoosesInPicker` and restores active unpaused Annotate
    /// mode when the tour started from Annotate.
    @Test func screenAreaTourSkipPreservesPickerPreferenceAndRestoresActiveAnnotating() async throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.16", defaults: defaults)
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 600)
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let hudFrame = NSRect(x: 406, y: screen.maxY - content.height, width: content.width, height: content.height)
        let window = NSPanel(contentRect: hudFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        onboarding.showTours(beside: window)
        defer { tearDownTour(window: window) }

        // Start in active (unpaused) Annotate with ChoosesInPicker = true.
        show(.open(SessionFlow.Open()))
        controller.dispatch(.toggleRecordingMode)
        controller.dispatch(.pickSource)
        controller.dispatch(.openPicker)
        controller.dispatch(.toggleAnnotating)
        #expect(controller.flow.choosesInPicker)
        #expect(controller.pauses.isEmpty)
        #expect(!controller.isRecordMode)
        try await until { onboarding.anchors.frames["hud"] != nil }

        onboarding.takeTour()
        try await until {
            controller.isDrawing && onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool")
        }
        onboarding.advanceTour()
        try await until {
            controller.isPickingOnScreen
                && onboarding.machine.phase == .coachMark(step: 2, anchor: "screenArea")
                && onboarding.anchors.frames["screenArea"] != nil
        }
        #expect(controller.flow.choosesInPicker)

        // Dismiss via the coach mark's Skip action: preserves picker preference and restores active Annotate.
        onboarding.skipTour()
        try await until { onboarding.model.flow.phase == .idle }
        #expect(controller.flow.choosesInPicker)
        #expect(!controller.isRecordMode)
        #expect(!controller.isPickingWindow)
        #expect(controller.pauses.isEmpty)
    }

    /// Pressing Escape in the source dropdown opened by step 2 of the 0.3.16 tour restores active
    /// Annotate instead of leaving the user stranded in Record mode.
    @Test func screenAreaTourEscapeRestoresActiveAnnotating() async throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.16", defaults: defaults)
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 600)
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let hudFrame = NSRect(x: 406, y: screen.maxY - content.height, width: content.width, height: content.height)
        let window = NSPanel(contentRect: hudFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        onboarding.showTours(beside: window)
        defer { tearDownTour(window: window) }

        show(.open(SessionFlow.Open()))
        controller.dispatch(.toggleRecordingMode)
        controller.dispatch(.pickSource)
        controller.dispatch(.openPicker)
        controller.dispatch(.toggleAnnotating)
        #expect(controller.flow.choosesInPicker)
        #expect(controller.pauses.isEmpty)
        try await until { onboarding.anchors.frames["hud"] != nil }

        onboarding.takeTour()
        try await until {
            controller.isDrawing && onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool")
        }
        onboarding.advanceTour()
        try await until {
            controller.isPickingOnScreen
                && onboarding.machine.phase == .coachMark(step: 2, anchor: "screenArea")
                && onboarding.anchors.frames["screenArea"] != nil
        }

        controller.escapePressed()
        try await until { onboarding.model.flow.phase == .idle }
        #expect(controller.flow.choosesInPicker)
        #expect(!controller.isRecordMode)
        #expect(!controller.isPickingWindow)
        #expect(controller.pauses.isEmpty)
    }

    /// Pressing Escape in step 2's source dropdown still restores active Annotate even when a
    /// previously saved screen area auto-populated `scope.source` on entering Record.
    @Test func screenAreaTourEscapeRestoresActiveAnnotatingEvenWithSavedArea() async throws {
        let display = try #require(DisplayBounds.active.first)
        let saved = ScreenArea(
            displayID: display.displayID,
            rect: CGRect(x: display.frame.minX + 50, y: display.frame.minY + 50, width: 260, height: 180)
        )
        ScreenArea.save(saved, to: controller.defaults, displays: [display])
        controller.defaults.set(true, forKey: ScreenArea.usesSavedKey)
        defer { controller.areaSelection.close() }

        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.16", defaults: defaults)
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 600)
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let hudFrame = NSRect(x: 406, y: screen.maxY - content.height, width: content.width, height: content.height)
        let window = NSPanel(contentRect: hudFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        onboarding.showTours(beside: window)
        defer { tearDownTour(window: window) }

        show(.open(SessionFlow.Open()))
        try await until { onboarding.anchors.frames["hud"] != nil }

        onboarding.takeTour()
        try await until {
            controller.isDrawing && onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool")
        }
        onboarding.advanceTour()
        try await until {
            controller.isPickingOnScreen
                && onboarding.machine.phase == .coachMark(step: 2, anchor: "screenArea")
                && onboarding.anchors.frames["screenArea"] != nil
        }
        // Entering Record auto-populated the saved screen area.
        #expect(controller.scope.source == .area(saved))

        controller.escapePressed()
        try await until { onboarding.model.flow.phase == .idle }
        #expect(!controller.isRecordMode)
        #expect(!controller.isPickingWindow)
        #expect(controller.pauses.isEmpty)
    }

    /// Back from step 2 returns to Draw (step 1), and Done on step 2 enters "You're all set"
    /// while restoring active Annotate.
    @Test func release0316TourBackAndDoneRestoreMode() async throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.16", defaults: defaults)
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 600)
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let hudFrame = NSRect(x: 406, y: screen.maxY - content.height, width: content.width, height: content.height)
        let window = NSPanel(contentRect: hudFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        onboarding.showTours(beside: window)
        defer { tearDownTour(window: window) }

        show(.open(SessionFlow.Open()))
        try await until { onboarding.anchors.frames["hud"] != nil }

        onboarding.takeTour()
        try await until {
            controller.isDrawing
                && onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool")
                && onboarding.anchors.frames["wireframeTool"] != nil
        }

        onboarding.advanceTour()
        try await until {
            controller.isPickingOnScreen
                && onboarding.machine.phase == .coachMark(step: 2, anchor: "screenArea")
                && onboarding.anchors.frames["screenArea"] != nil
        }

        onboarding.model.send(.back)
        try await until {
            controller.isDrawing
                && onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool")
        }

        onboarding.advanceTour()
        try await until {
            controller.isPickingOnScreen
                && onboarding.machine.phase == .coachMark(step: 2, anchor: "screenArea")
        }

        onboarding.advanceTour()
        try await until {
            onboarding.machine.phase == .ended
                && onboarding.endTitle == "You're all set"
                && !controller.isDrawing
                && !controller.isRecordMode
        }
        #expect(controller.pauses.isEmpty)

        onboarding.advanceTour()
        try await until { onboarding.model.flow.phase == .idle }
    }

    /// Switching directly to Annotate or Draw on step 2 of the 0.3.16 tour skips the tour and stays
    /// in the chosen mode instead of restoring the pre-tour mode or pausing Annotate.
    @Test func screenAreaTourModeSwitchStaysInChosenMode() async throws {
        let defaults = MemoryDefaults()
        defaults.set(SessionFlow.StartMode.annotating.rawValue, forKey: "LastMode")
        controller.onboarding = HUDOnboarding(controller: controller, version: "0.3.16", defaults: defaults)
        let onboarding = controller.onboarding
        let content = NSSize(width: 700, height: 600)
        let screen = NSRect(x: 0, y: 0, width: 1512, height: 944)
        let hudFrame = NSRect(x: 406, y: screen.maxY - content.height, width: content.width, height: content.height)
        let window = NSPanel(contentRect: hudFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        window.contentView = NSHostingView(rootView: HUDView(controller: controller))
        onboarding.showTours(beside: window)
        defer { tearDownTour(window: window) }

        show(.open(SessionFlow.Open()))
        try await until { onboarding.anchors.frames["hud"] != nil }

        onboarding.takeTour()
        try await until {
            controller.isDrawing && onboarding.machine.phase == .coachMark(step: 1, anchor: "wireframeTool")
        }
        onboarding.advanceTour()
        try await until {
            controller.isPickingOnScreen && onboarding.machine.phase == .coachMark(step: 2, anchor: "screenArea")
        }

        // User clicks Annotate directly from step 2: tour skips and Annotate stays active (not paused).
        controller.dispatch(.toggleAnnotating)
        try await until { onboarding.model.flow.phase == .idle }
        #expect(!controller.isRecordMode)
        #expect(!controller.isDrawing)
        #expect(controller.pauses.isEmpty)
    }
}
