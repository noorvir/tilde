import AppKit
import Combine
import SwiftUI
import TildeCore
import TildeOnboarding

/// Where Tilde meets its onboarding, the `TildeOnboarding` module, which knows nothing of
/// Tilde: this gives it the running version, says when the HUD has room for the offer, names
/// the HUD's controls that a tour can point at, and lends it the HUD's surfaces and buttons.
/// The offer shows under the HUD (`HUDReleaseChip`); the tour shows in a panel of its own.
@MainActor
final class HUDOnboarding {
    /// The HUD's controls that a step of a tour can name as its anchor. The README beside the
    /// onboarding's `releases.json` lists them for who edits that file.
    enum Anchor: String, CaseIterable {
        /// The whole pill.
        case hud
        /// The title, which says what the session does now.
        case status
        /// The buttons of the modes.
        case modes
        /// The Send button.
        case send
        /// The Annotate button.
        case annotate
        /// The Record button.
        case record
        /// The Draw button.
        case draw
        /// Record's bar. The tour turns Record on for the step.
        case recordBar
        /// The source button of Record's bar. The tour turns Record on for the step.
        case recordSource
        /// The button of Record's bar that starts and pauses a clip. As `recordSource`.
        case recordStart
        /// Draw's bar. The tour turns Draw on for the step.
        case drawBar

        /// The control is in the pill. While a bar is under the pill, its coach mark is
        /// under the bar, and the dot marks the control.
        var isInPill: Bool {
            !isInRecordBar && self != .drawBar
        }

        var isInRecordBar: Bool {
            self == .recordBar || self == .recordSource || self == .recordStart
        }
    }

    /// What a step can point at on the screen outside the HUD: in Tilde's browser, or the
    /// field of a new note.
    enum BrowserAnchor: String, CaseIterable {
        /// The field of the note that is open. With no open field, the tour goes one step back.
        case noteField
        /// The text of the first heading or paragraph that the page shows.
        case pageHeading
        /// The Import button of the bar that offers the login import. A user who has
        /// imported, or turned the offer off, has no such bar: the tour leaves the step out.
        case loginImport
    }

    /// A value that a step's text can ask for by name, as `{startShortcut}`.
    enum Value: String, CaseIterable {
        /// The shortcut set for "Start, or switch active and inactive", as key caps.
        case startShortcut
        /// The shortcut of Annotate, as key caps.
        case annotateShortcut
        /// The shortcut of Record, as key caps.
        case recordShortcut
        /// The shortcut of Draw, as key caps.
        case drawShortcut
        /// The shortcut that starts and pauses a clip, as key caps.
        case clipShortcut
    }

    /// The values now: a text names the shortcut that the user has set, not the default.
    private var values: [String: String] {
        controller.map { Self.values(with: $0.shortcuts) } ?? [:]
    }

    /// The names of the values that are keys now: those with a shortcut set.
    private var keyNames: Set<String> {
        guard let shortcuts = controller?.shortcuts else {
            return []
        }
        let actions: [Value: ShortcutStore.Action] = [
            .startShortcut: .startAnnotation, .annotateShortcut: .annotationMode, .recordShortcut: .recordingMode, .drawShortcut: .drawingMode, .clipShortcut: .pauseOrResume,
        ]
        return Set(actions.filter { shortcuts.shortcut(for: $0.value) != nil }.map(\.key.rawValue))
    }

    static func values(with shortcuts: ShortcutStore) -> [String: String] {
        func chip(_ action: ShortcutStore.Action, or text: String) -> String {
            shortcuts.shortcut(for: action)?.chip ?? text
        }
        return [
            Value.startShortcut.rawValue: chip(.startAnnotation, or: "the start shortcut"),
            Value.annotateShortcut.rawValue: chip(.annotationMode, or: "the Annotate button"),
            Value.recordShortcut.rawValue: chip(.recordingMode, or: "the Record button"),
            Value.drawShortcut.rawValue: chip(.drawingMode, or: "the Draw button"),
            Value.clipShortcut.rawValue: chip(.pauseOrResume, or: "The round button"),
        ]
    }

    /// What the user does that takes a step to the next one, as the step's `advance`.
    enum Action: String, CaseIterable {
        case sessionInactive
        case sessionActive
        case commentOpened
        case noteSaved
        case annotateOpened
        case recordOpened
        /// The user chose what the next clip records.
        case sourceChosen
        case drawOpened
    }

    /// The user did what a step can wait for.
    func did(_ action: Action) {
        model.send(.did(action.rawValue))
    }

    private var wasInactive = false
    private var wasAnnotating = false
    private var wasRecording = false
    private var wasDrawing = false
    /// The step whose HUD state the tour has made.
    private var preparedStep: Int?
    private var noteChanges: AnyCancellable?

    let model: Onboarding
    let anchors = OnboardingAnchors()
    /// Weak: a change of the HUD reaches this on a later turn of the run loop, when the
    /// controller can be gone.
    private weak var controller: AnnotationController?
    private lazy var panel = TourPanel()
    private var hudChanges: AnyCancellable?
    private var tourChanges: AnyCancellable?
    private var hudMoves: NSObjectProtocol?

    /// `version`: the running app's; the bundle's when nil.
    init(controller: AnnotationController, version: String? = nil, defaults: UserDefaults) {
        self.controller = controller
        let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        // A user who has had a session on screen has a mode saved.
        let isNewInstall = defaults.object(forKey: "LastMode") == nil
        let anchors = Set(Anchor.allCases.map(\.rawValue) + BrowserAnchor.allCases.map(\.rawValue))
        model = Onboarding(version: version ?? bundleVersion ?? "", isNewInstall: isNewInstall, anchors: anchors, defaults: defaults)

        // A tour runs only while the HUD has room for it.
        let parts = [
            controller.objectWillChange, controller.hud.objectWillChange, controller.notices.objectWillChange,
            controller.browserOffer.objectWillChange, controller.savedVideos.objectWillChange,
        ]
        hudChanges = Publishers.MergeMany(parts)
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.interruptTourOutsideRoot()
                self?.reportSessionSwitch()
                self?.reportModeSwitch()
                // An inactive session hides the tour, and an active one shows it.
                if let hud = self?.tourHUD {
                    self?.placeTour(beside: hud)
                }
            }
    }

    /// A release is offered under the HUD now.
    var showsOffer: Bool {
        model.flow.offer(mayShow: controller?.hasRoomForOnboarding == true) != nil
    }

    /// Starts the offered release's tour. One with a page first opens it in Tilde's browser
    /// with Annotate on, so its first step can ask for a click on the page.
    func takeTour() {
        if let page = model.flow.offer(mayShow: true)?.page {
            controller?.openTourPage(page)
        }
        model.send(.takeTour)
    }

    /// A tour ends only by Skip or at its end; what the user does in the session leaves it
    /// at its step. A closed session takes it away, and its offer comes back with the next.
    private func interruptTourOutsideRoot() {
        if model.flow.touring != nil, controller?.session == nil {
            model.send(.interrupt)
        }
    }

    /// A tour with a page, and the walkthrough, go through the modes and a note. Another
    /// tour shows only on the HUD's root, and waits while the HUD shows something else.
    private var showsOnRootOnly: Bool {
        model.flow.touring?.page == nil && !model.flow.isWelcome
    }

    /// Annotate, Record or Draw went on or off. On: the step that asked for it goes on. Off:
    /// the step on a mode's bar goes on, as the user is done with the bar.
    private func reportModeSwitch() {
        guard let controller else {
            return
        }
        let anchor = model.flow.step.flatMap { Anchor(rawValue: $0.step.anchor) }
        let isAnnotating = controller.isAnnotating
        if isAnnotating != wasAnnotating {
            wasAnnotating = isAnnotating
            if isAnnotating {
                did(.annotateOpened)
            }
        }
        let isRecording = controller.isRecordMode
        if isRecording != wasRecording {
            wasRecording = isRecording
            if isRecording {
                did(.recordOpened)
            } else if anchor == .recordSource || anchor == .recordStart {
                model.send(.next)
            }
        }
        let isDrawing = controller.flow.session?.canvas == .draw
        if isDrawing != wasDrawing {
            wasDrawing = isDrawing
            if isDrawing {
                did(.drawOpened)
            } else if anchor == .drawBar {
                model.send(.next)
            }
        }
    }

    /// Prepares the HUD for a new step: activates the step's mode (`annotate`, Record's bar,
    /// or Draw's bar), closes mode bars for `hud` steps, skips a closed note field, and closes
    /// an empty note field when leaving it.
    private func prepareStep() {
        guard let controller, let (step, number, _) = model.flow.step else {
            preparedStep = nil
            return
        }
        if step.anchor == BrowserAnchor.noteField.rawValue, controller.commentBox.pending == nil {
            // Next from the step before goes past this one. Back, or a field that closed
            // with no note, goes to the step that asks for the click.
            let cameByNext = preparedStep.map { $0 < number } ?? false
            preparedStep = number
            model.send(cameByNext ? .next : .back)
            return
        }
        guard number != preparedStep else {
            return
        }
        preparedStep = number
        if step.anchor != BrowserAnchor.noteField.rawValue, controller.commentBox.pending != nil, !controller.commentBox.hasText {
            controller.dispatch(.escape)
        }
        if step.isEnd {
            closeEnd()
        }
        guard let anchor = Anchor(rawValue: step.anchor), !controller.isInactive else {
            return
        }
        switch anchor {
        case .annotate:
            if !controller.isAnnotating, controller.accepts(.toggleAnnotating) {
                controller.dispatch(.toggleAnnotating)
            }
        case .recordBar, .recordSource, .recordStart:
            if !controller.isRecordMode, controller.accepts(.toggleRecordingMode) {
                controller.dispatch(.toggleRecordingMode)
            }
        case .drawBar:
            if controller.flow.session?.canvas != .draw, controller.accepts(.startDrawing) {
                controller.dispatch(.startDrawing)
            }
        case .hud:
            if controller.flow.session?.canvas == .draw, controller.accepts(.finishDrawing) {
                controller.dispatch(.finishDrawing)
            } else if controller.isRecordMode, controller.accepts(.toggleRecordingMode) {
                controller.dispatch(.toggleRecordingMode)
            }
        default:
            break
        }
    }

    /// How long the tour's end shows.
    static let endDuration = Duration.seconds(3)

    /// The title of the tour's end, while it shows.
    var endTitle: String? {
        model.flow.end?.filled(with: values).title
    }

    /// Takes the tour's end away after its time.
    private func closeEnd() {
        Task { [weak self] in
            try? await Task.sleep(for: Self.endDuration)
            if self?.model.flow.end != nil {
                self?.model.send(.next)
            }
        }
    }

    private func reportSessionSwitch() {
        guard let isInactive = controller?.isInactive, isInactive != wasInactive else {
            return
        }
        wasInactive = isInactive
        did(isInactive ? .sessionInactive : .sessionActive)
    }

    // MARK: - The tour's panel

    /// Shows each step of a tour in a panel beside the floating HUD, whose window this is,
    /// and keeps it there when the HUD moves.
    func showTours(beside hud: NSWindow) {
        tourHUD = hud
        // A bar, a list or a picker that comes or goes under the pill moves the coach mark.
        anchors.onChange = { [weak self, weak hud] in
            if let hud {
                self?.placeTour(beside: hud)
            }
        }
        tourChanges = model.$flow
            .receive(on: RunLoop.main)
            .sink { [weak self, weak hud] _ in
                self?.prepareStep()
                if let hud {
                    self?.placeTour(beside: hud)
                }
            }
        // The field of a note opened or closed.
        noteChanges = controller?.commentBox.$pending
            .map { $0 != nil }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self, weak hud] _ in
                self?.prepareStep()
                if let hud {
                    self?.placeTour(beside: hud)
                }
            }
        hudMoves = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: hud, queue: .main) { [weak self, weak hud] _ in
            MainActor.assumeIsolated {
                if let hud {
                    self?.placeTour(beside: hud)
                }
            }
        }
    }

    /// The lower edge of the HUD's stack that the tour is placed for.
    private var placedStackHeight: CGFloat = 0
    private var shrinkWait: Task<Void, Never>?
    /// The time a bar or a menu under the pill takes to go.
    private static let shrinkTime = Duration.milliseconds(300)

    private func placeTour(beside hud: NSWindow) {
        followPage(beside: hud)
        let stackHeight = lowerEdge
        guard !hidesTourForInactiveSession, let screen = controller?.hud.screen, let coachMark = coachMark(hudFrame: hud.frame, bounds: screen.visibleFrame) else {
            shrinkWait?.cancel()
            shrinkWait = nil
            placedStackHeight = stackHeight
            panel.orderOut(nil)
            pulse.orderOut(nil)
            return
        }
        // A part that goes from under the pill is on screen while it fades: a HUD coach mark
        // moves up into its place only after that, so it never covers the part.
        let isHUDAnchored = model.flow.step.map { BrowserAnchor(rawValue: $0.step.anchor) == nil || pageTarget == nil } ?? false
        if isHUDAnchored, stackHeight < placedStackHeight - 0.5 {
            if shrinkWait == nil {
                shrinkWait = Task { [weak self, weak hud] in
                    try? await Task.sleep(for: Self.shrinkTime)
                    guard let self, let hud, !Task.isCancelled else {
                        return
                    }
                    self.shrinkWait = nil
                    self.placedStackHeight = self.lowerEdge
                    self.placeTour(beside: hud)
                }
            }
            return
        }
        shrinkWait?.cancel()
        shrinkWait = nil
        placedStackHeight = stackHeight
        let reference: NSWindow?
        if coachMark.placement.arrow.edge == .bottom {
            let isNote = model.flow.step?.step.anchor == BrowserAnchor.noteField.rawValue
            reference = isNote ? controller?.commentBox.window : hud
        } else {
            reference = nil
        }
        panel.show(coachMark.view, frame: coachMark.frame, below: reference)
        if let point = clickPoint(hudFrame: hud.frame) {
            pulse.show(at: point)
        } else {
            pulse.orderOut(nil)
        }
    }

    /// Where the step on show asks the user to click, on screen: the middle of the text on
    /// the page, or the top trailing corner of a button of the HUD, so its symbol stays in
    /// view. Nil for a step that asks for no click.
    private func clickPoint(hudFrame: NSRect) -> NSPoint? {
        guard let step = model.flow.step?.step else {
            return nil
        }
        let anchor = Anchor(rawValue: step.anchor)
        let asksForClick = step.advance == Action.commentOpened.rawValue || anchor == .recordSource || anchor == .recordStart
        guard asksForClick else {
            return nil
        }
        if BrowserAnchor(rawValue: step.anchor) != nil {
            return pageTarget.map { NSPoint(x: $0.midX, y: $0.midY) }
        }
        guard let control = anchors.frames[step.anchor] else {
            return nil
        }
        let onScreen = HUDPanel.screenRect(ofContent: control, inWindow: hudFrame)
        return NSPoint(x: onScreen.maxX - 6, y: onScreen.maxY - 6)
    }

    /// The tour is part of the session: it leaves the screen while the session is away, and
    /// does not go on. Away is inactive, or, in Tilde's browser, paused for another app in
    /// front. The step that asks the user to make the session active again stays.
    var hidesTourForInactiveSession: Bool {
        guard let controller, let step = model.flow.step?.step else {
            return false
        }
        if controller.isInactive {
            return step.advance != Action.sessionActive.rawValue
        }
        return controller.pauses.contains(.otherApp)
    }

    private weak var tourHUD: NSWindow?
    private lazy var pulse = PulsePanel()

    /// Where the step's place in the browser is on screen; nil until the browser has it.
    private var pageTarget: NSRect?
    /// The browser said that the step's place is not on screen.
    private var isPageTargetMissing = false
    private var pageWatch: (anchor: BrowserAnchor, task: Task<Void, Never>)?

    /// While a step points into the browser, asks the browser where that place is, again and
    /// again: the page loads, scrolls and moves with its window.
    private func followPage(beside hud: NSWindow) {
        let anchor = model.flow.step.flatMap { BrowserAnchor(rawValue: $0.step.anchor) }
        guard anchor != pageWatch?.anchor else {
            return
        }
        pageWatch?.task.cancel()
        pageWatch = nil
        pageTarget = nil
        isPageTargetMissing = false
        guard let anchor else {
            return
        }
        let task = Task { [weak self, weak hud] in
            var isFirst = true
            while !Task.isCancelled, let self, let hud {
                let target = anchor == .noteField ? self.controller?.commentBox.frame : await self.controller?.browser.screenFrame(of: anchor)
                guard !Task.isCancelled else {
                    return
                }
                // The login import's bar is not on show: it was never offered, or the user
                // imported or closed it. The step has nothing left to point at, and goes on.
                let hasNoBar = self.controller?.browser.loginImportFrame == nil
                if anchor == .loginImport, hasNoBar || (isFirst && target == nil) {
                    self.model.send(.next)
                    return
                }
                isFirst = false
                let isLoading = anchor == .pageHeading && self.controller?.browser.isLoading == true
                let isMissing = target == nil && !isLoading
                if target != self.pageTarget || self.isPageTargetMissing != isMissing {
                    self.pageTarget = target
                    self.isPageTargetMissing = isMissing
                    self.placeTour(beside: hud)
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        pageWatch = (anchor, task)
    }

    /// A coach mark placed beside the HUD.
    struct PlacedCoachMark {
        /// Where the coach mark is and where its arrow points.
        let placement: CoachMarkPlacement
        /// The coach mark with room for its shadow around it.
        let view: AnyView
        /// The view's frame.
        let frame: NSRect
    }

    /// The coach mark of the tour's step on show. `hudFrame` is the frame of the HUD's window
    /// and `bounds` where the coach mark must stay, both in one space whose y grows upward.
    /// Nil when no step is on show.
    func coachMark(hudFrame: NSRect, bounds: NSRect) -> PlacedCoachMark? {
        guard let (shown, number, count) = model.flow.step, let labels = model.labels, let target = target(of: shown, hudFrame: hudFrame) else {
            return nil
        }
        let values = values
        let keys = keyNames
        let model = self.model
        func view(_ arrow: CoachMarkShape.Arrow) -> CoachMark {
            CoachMark(step: shown, values: values, keys: keys, number: number, count: count, arrow: arrow, labels: labels, chrome: Self.chrome) {
                model.send(.skip)
            } onBack: {
                model.send(.back)
            } onNext: {
                model.send(.next)
            }
        }

        let size = NSHostingView(rootView: view(CoachMarkShape.Arrow(edge: .top, x: 0))).fittingSize
        // Over a note's field, so the coach mark is clear of what the user types and of the
        // field's keys under it.
        let isOverField = shown.anchor == BrowserAnchor.noteField.rawValue
        let placement = CoachMarkPlacement(size: size, pointingAt: target, in: bounds, prefersAbove: isOverField)
        // Shadow room: below the HUD, omit the top edge so the panel stays clear of HUD
        // clicks (the downward shadow offset leaves little shadow above). Above a target, keep
        // bottom room so the downward shadow does not clip; the panel orders below its target.
        let shadow = Self.shadowRoom
        let isBelowHUD = placement.arrow.edge == .top
        let frame = NSRect(
            x: placement.frame.minX - shadow, y: placement.frame.minY - shadow,
            width: placement.frame.width + 2 * shadow, height: placement.frame.height + (isBelowHUD ? shadow : 2 * shadow)
        )
        let padded = view(placement.arrow).padding(isBelowHUD ? [.horizontal, .bottom] : .all, shadow)
        return PlacedCoachMark(placement: placement, view: AnyView(padded), frame: frame)
    }

    private static let shadowRoom: CGFloat = 32

    /// The name of the HUD's stack: the pill and all that shows under it. No step's anchor.
    static let stackAnchor = "hudStack"
    /// The name of the tooltip of a control of the HUD, while it shows. No step's anchor.
    static let tooltipAnchor = "hudTooltip"

    /// The lower edge of all that shows under the pill: its stack, and a tooltip.
    private var lowerEdge: CGFloat {
        max(anchors.frames[Self.stackAnchor]?.maxY ?? 0, anchors.frames[Self.tooltipAnchor]?.maxY ?? 0)
    }

    /// What a step's coach mark points at: its control from side to side, and the HUD's
    /// stack from top to bottom, keeping clear of bars and tooltips under the pill.
    ///
    /// Nil while a note's field is open for a pill anchor, or while a bar step's mode is off.
    private func target(of step: TourStep, hudFrame: NSRect) -> NSRect? {
        // The end is a line under the HUD (`HUDReleaseChip`), not a coach mark.
        guard !step.isEnd else {
            return nil
        }
        if showsOnRootOnly, controller?.hasRoomForOnboarding != true {
            return nil
        }
        if let browserAnchor = BrowserAnchor(rawValue: step.anchor) {
            if let pageTarget {
                return pageTarget
            }
            // The place is not on the page, such as after the user went to another page: the
            // coach mark is at the HUD, so its Skip and Next stay in reach. Not under a sheet
            // of the browser, and not for the note's field, whose step gives way by itself.
            let hasSheet = controller?.browser.window?.attachedSheet != nil
            guard isPageTargetMissing, browserAnchor != .noteField, !hasSheet,
                  let pill = anchors.frames[Anchor.hud.rawValue], controller?.commentBox.pending == nil else {
                return nil
            }
            let stack = anchors.frames[Self.stackAnchor] ?? pill
            let content = CGRect(x: pill.minX, y: stack.minY, width: pill.width, height: max(lowerEdge, stack.maxY) - stack.minY)
            return HUDPanel.screenRect(ofContent: content, inWindow: hudFrame)
        }
        guard let pill = anchors.frames[Anchor.hud.rawValue], let anchor = Anchor(rawValue: step.anchor) else {
            return nil
        }
        let stack = anchors.frames[Self.stackAnchor] ?? pill
        switch anchor {
        case .recordBar, .recordSource, .recordStart:
            guard controller?.isRecordMode == true else {
                return nil
            }
        case .drawBar:
            guard controller?.flow.session?.canvas == .draw else {
                return nil
            }
        default:
            guard controller?.commentBox.pending == nil else {
                return nil
            }
        }
        let control = anchors.frames[step.anchor] ?? pill
        let content = CGRect(x: control.minX, y: stack.minY, width: control.width, height: max(lowerEdge, stack.maxY) - stack.minY)
        return HUDPanel.screenRect(ofContent: content, inWindow: hudFrame)
    }

    /// The HUD's own surfaces and buttons, for the onboarding's views.
    static let chrome = OnboardingChrome(
        accent: .tildeBlue,
        bar: { content in
            AnyView(content.pillInsets(HUDAccessory.size, leading: .text).pill().environment(\.colorScheme, .dark))
        },
        card: { shape, content in
            AnyView(content.hudSurface(shape).environment(\.pillSize, HUDAccessory.size).environment(\.colorScheme, .dark))
        },
        button: { button, action in
            AnyView(HUDButton(image: button.symbol.map { Image(systemName: $0) }, title: button.title, isActive: button.isPrimary, help: button.help, action: action))
        },
        key: { key in
            AnyView(KeyHint(key: key))
        }
    )
}

extension AnnotationController {
    /// The HUD is at its root: the floating pill on screen with a session that has no mode
    /// on, and nothing else on show in the pill or under it. Only then does the onboarding
    /// show, so that it never stacks with a bar, a note, a question, a list or a picker.
    var hasRoomForOnboarding: Bool {
        guard case .open(let open) = mode, hud.isShown, !hud.isInBrowser else {
            return false
        }
        let hasNoMode = open.activity == .annotating && open.canvas == nil && open.pauses == [.user]
        let showsQuestionOrPanel = open.question != nil || open.panel != nil
        let showsNote = notices.notice != nil || notices.pause != nil || savedVideos.saved != nil
        let showsBrowserOffer = showsBrowserAccessory || browserOffer.showsToast
        let showsList = hud.showsList && !drafts.isEmpty
        return hasNoMode && !showsQuestionOrPanel && !showsNote && !showsBrowserOffer && !showsList
    }
}

/// The offer of a release's tour, under the HUD while it has room for it; and the end of a
/// tour, for a moment.
struct HUDReleaseChip: View {
    @ObservedObject private var model: Onboarding
    private let onboarding: HUDOnboarding
    /// `AnnotationController.hasRoomForOnboarding`, which the HUD gives: it sees every change
    /// that takes the room.
    let hasRoom: Bool

    /// The offer is out of the pill. It comes out a moment after the HUD has room for it, so
    /// that the HUD opens first; a HUD that starts with room shows it at once.
    @State private var isOut: Bool

    init(onboarding: HUDOnboarding, hasRoom: Bool) {
        model = onboarding.model
        self.onboarding = onboarding
        self.hasRoom = hasRoom
        _isOut = State(initialValue: hasRoom)
    }

    /// How the offer goes, as the other bars under the HUD.
    static let motion = Animation.spring(duration: 0.28)
    /// How the offer comes out of the pill: it drops and grows from the pill's lower edge.
    static let arrival = Animation.spring(duration: 0.4, bounce: 0.35)
    /// The time the HUD has to open before the offer comes out.
    static let wait = Duration.milliseconds(150)

    private static let fromThePill = AnyTransition.modifier(
        active: OutOfThePill(progress: 0), identity: OutOfThePill(progress: 1)
    )

    var body: some View {
        VStack(spacing: 0) {
            if let title = onboarding.endTitle {
                TourEndChip(title: title, chrome: HUDOnboarding.chrome)
                    .transition(.asymmetric(insertion: Self.fromThePill, removal: .scale(scale: 0.5, anchor: .top).combined(with: .opacity)))
            } else if isOut, let offer = model.flow.offer(mayShow: hasRoom), let labels = model.labels {
                ReleaseChip(release: offer, isWelcome: model.flow.isWelcome, labels: labels, chrome: HUDOnboarding.chrome) {
                    withAnimation(Self.motion) { onboarding.takeTour() }
                } onDismiss: {
                    withAnimation(Self.motion) { model.send(.dismiss) }
                }
                .transition(.asymmetric(insertion: Self.fromThePill, removal: .scale(scale: 0.5, anchor: .top).combined(with: .opacity)))
            }
        }
        .animation(Self.arrival, value: model.flow.end != nil)
        .task(id: hasRoom) {
            guard hasRoom else {
                isOut = false
                return
            }
            guard !isOut else {
                return
            }
            try? await Task.sleep(for: Self.wait)
            if !Task.isCancelled {
                withAnimation(Self.arrival) { isOut = true }
            }
        }
    }
}

/// The offer on its way out of the pill above it: small and behind the pill's edge at 0, in
/// its place at 1.
private struct OutOfThePill: ViewModifier {
    let progress: CGFloat

    func body(content: Content) -> some View {
        content
            .scaleEffect(0.4 + 0.6 * progress, anchor: .top)
            .offset(y: -18 * (1 - progress))
            .opacity(progress)
    }
}

extension View {
    /// Names a control of the HUD that a tour's step can point at.
    func onboardingAnchor(_ anchor: HUDOnboarding.Anchor) -> some View {
        onboardingAnchor(anchor.rawValue)
    }

    /// Records the frames of the HUD's named controls under this view.
    func onboardingAnchors(of onboarding: HUDOnboarding) -> some View {
        onboardingAnchors(onboarding.anchors)
    }
}

/// The panel of a tour's coach mark.
/// No `FloatingPanel`, as the HUD is none: a step that is about the inactive session stays
/// on screen, and in use, while the session is inactive.
private final class TourPanel: NSPanel {
    private let hosting = FirstMouseHostingView(rootView: AnyView(EmptyView()))

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        // Its buttons leave the keyboard where it is.
        becomesKeyOnlyIfNeeded = true
        hosting.sizingOptions = []
        contentView = hosting
    }

    func show(_ view: AnyView, frame: NSRect, below reference: NSWindow? = nil) {
        hosting.rootView = view
        setFrame(frame, display: true)
        if let reference, reference.isVisible, reference.windowNumber > 0 {
            order(.below, relativeTo: reference.windowNumber)
        } else {
            orderFrontRegardless()
        }
    }
}

/// A green dot that pulses where a step asks the user to click. Clicks go through it.
private final class PulsePanel: NSPanel {
    private static let dot: CGFloat = 10
    /// The room of the dot's ring at its widest.
    private static let side = (dot * SonarDot.reach).rounded(.up) + 4

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        level = .screenSaver
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        isReleasedWhenClosed = false
        ignoresMouseEvents = true
        // The dot of the tour's offer, in the colour of a click.
        contentView = NSHostingView(rootView: SonarDot(color: .green, size: Self.dot).frame(maxWidth: .infinity, maxHeight: .infinity))
    }

    func show(at point: NSPoint) {
        let frame = NSRect(x: point.x - Self.side / 2, y: point.y - Self.side / 2, width: Self.side, height: Self.side)
        if frame != self.frame {
            setFrame(frame, display: true)
        }
        orderFrontRegardless()
    }
}
