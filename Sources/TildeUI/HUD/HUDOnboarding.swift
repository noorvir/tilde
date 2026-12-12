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
        /// The Return key, as a key cap.
        case returnKey
        /// The Send/Copy shortcut (`⌘↩`), as a key cap.
        case sendKey
    }

    /// The values now: a text names the shortcut that the user has set, not the default.
    private var values: [String: String] {
        controller.map { Self.values(with: $0.shortcuts) } ?? [:]
    }

    /// The names of the values that are keys now: those with a shortcut set.
    private var keyNames: Set<String> {
        let fixed: Set<String> = [Value.returnKey.rawValue, Value.sendKey.rawValue]
        guard let shortcuts = controller?.shortcuts else {
            return fixed
        }
        let actions: [Value: ShortcutStore.Action] = [
            .startShortcut: .startAnnotation, .annotateShortcut: .annotationMode, .recordShortcut: .recordingMode, .drawShortcut: .drawingMode, .clipShortcut: .pauseOrResume,
        ]
        return Set(actions.filter { shortcuts.shortcut(for: $0.value) != nil }.map(\.key.rawValue)).union(fixed)
    }

    static func values(with shortcuts: ShortcutStore) -> [String: String] {
        func chip(_ action: ShortcutStore.Action, or text: String = "") -> String {
            shortcuts.shortcut(for: action)?.chip ?? text
        }
        return [
            Value.startShortcut.rawValue: chip(.startAnnotation, or: "the start shortcut"),
            Value.annotateShortcut.rawValue: chip(.annotationMode),
            Value.recordShortcut.rawValue: chip(.recordingMode),
            Value.drawShortcut.rawValue: chip(.drawingMode),
            Value.clipShortcut.rawValue: chip(.pauseOrResume, or: "the record button"),
            Value.returnKey.rawValue: "↩",
            Value.sendKey.rawValue: "⌘↩",
        ]
    }

    /// What the user does that takes a step to the next one, as the step's `advance`.
    enum Action: String, CaseIterable {
        case sessionInactive
        case sessionActive
        case commentOpened
        case noteSaved
        case clipSaved
        case reportSent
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

    /// Explicit state machine governing tour presentation, mode sync, and browser watching.
    private(set) var machine = HUDTourMachine()
    private var browserTarget: HUDTourMachine.BrowserTarget = .none
    private var isReconciling = false

    let model: Onboarding
    let anchors = OnboardingAnchors()
    /// Weak: a change of the HUD reaches this on a later turn of the run loop, when the
    /// controller can be gone.
    private weak var controller: AnnotationController?
    private lazy var panel = TourPanel()
    private var hudChanges: AnyCancellable?
    private var tourChanges: AnyCancellable?
    private var noteChanges: AnyCancellable?
    private var hudMoves: NSObjectProtocol?
    private var endTask: Task<Void, Never>?

    /// `version`: the running app's; the bundle's when nil.
    init(controller: AnnotationController, version: String? = nil, content: OnboardingContent? = .bundled, defaults: UserDefaults) {
        self.controller = controller
        let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        // A user who has had a session on screen has a mode saved.
        let isNewInstall = defaults.object(forKey: "LastMode") == nil
        let anchors = Set(Anchor.allCases.map(\.rawValue) + BrowserAnchor.allCases.map(\.rawValue))
        model = Onboarding(version: version ?? bundleVersion ?? "", isNewInstall: isNewInstall, anchors: anchors, content: content, defaults: defaults)

        let parts = [
            controller.objectWillChange, controller.hud.objectWillChange, controller.notices.objectWillChange,
            controller.browserOffer.objectWillChange, controller.savedVideos.objectWillChange,
        ]
        hudChanges = Publishers.MergeMany(parts)
            .receive(on: RunLoop.main)
            .sink { [weak self] in
                self?.reconcile()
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

    /// How long the tour's end shows.
    static let endDuration = Duration.seconds(3)

    /// The title of the tour's end, while it shows on an open session.
    var endTitle: String? {
        guard controller?.isOpen == true else {
            return nil
        }
        return model.flow.end?.filled(with: values).title
    }

    private func snapshot() -> HUDTourMachine.Snapshot {
        guard let controller else {
            return HUDTourMachine.Snapshot(
                sessionOpen: false, mode: .noMode, isInactive: false, isPausedForOtherApp: false,
                hasOpenComment: false, commentHasText: false, hasOpenPreview: false,
                hasRoomForOnboarding: false, hasBrowserSheet: false, browserTarget: browserTarget
            )
        }
        let mode: HUDTourMachine.Mode
        if controller.flow.session?.canvas == .draw {
            mode = .draw
        } else if controller.isRecordMode {
            mode = .record
        } else if controller.isAnnotating {
            mode = .annotate
        } else {
            mode = .noMode
        }
        return HUDTourMachine.Snapshot(
            sessionOpen: controller.session != nil,
            mode: mode,
            isInactive: controller.isInactive,
            isPausedForOtherApp: controller.pauses.contains(.otherApp),
            hasOpenComment: controller.commentBox.pending != nil,
            commentHasText: controller.commentBox.hasText,
            hasOpenPreview: controller.flow.session?.panel == .preview,
            hasRoomForOnboarding: controller.hasRoomForOnboarding,
            hasBrowserSheet: controller.browser.window?.attachedSheet != nil,
            browserTarget: browserTarget
        )
    }

    /// Runs the explicit tour state machine against the current session and executes its effects.
    private func reconcile() {
        guard !isReconciling else {
            return
        }
        isReconciling = true
        defer { isReconciling = false }

        for _ in 0..<6 {
            let effects = machine.reconcile(flow: model.flow, snapshot: snapshot())
            if effects.isEmpty {
                break
            }
            var stateChanged = false
            for effect in effects {
                switch effect {
                case .sendOnboarding(let event):
                    model.send(event)
                    stateChanged = true
                case .dispatchSession(let event):
                    if let controller, controller.accepts(event) {
                        controller.dispatch(event)
                        stateChanged = true
                    }
                case .watchBrowser(let anchor):
                    watchBrowser(anchor)
                case .startEndTimer:
                    startEndTimer()
                case .cancelEndTimer:
                    endTask?.cancel()
                    endTask = nil
                }
            }
            if !stateChanged {
                break
            }
        }
        if let hud = tourHUD {
            placeTour(beside: hud)
        }
    }

    private func startEndTimer() {
        endTask?.cancel()
        endTask = Task { [weak self] in
            try? await Task.sleep(for: Self.endDuration)
            guard !Task.isCancelled, self?.model.flow.end != nil else {
                return
            }
            self?.model.send(.next)
        }
    }

    // MARK: - The tour's panel

    /// Shows each step of a tour in a panel beside the floating HUD, whose window this is,
    /// and keeps it there when the HUD moves.
    func showTours(beside hud: NSWindow) {
        tourHUD = hud
        // A bar, a list or a picker that comes or goes under the pill moves the coach mark.
        anchors.onChange = { [weak self] in
            self?.reconcile()
        }
        tourChanges = model.$flow
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcile()
            }
        // The field of a note opened or closed.
        noteChanges = controller?.commentBox.$pending
            .map { $0 != nil }
            .removeDuplicates()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcile()
            }
        hudMoves = NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: hud, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.reconcile()
            }
        }
        reconcile()
    }

    /// The lower edge of the HUD's stack that the tour is placed for.
    private var placedStackHeight: CGFloat = 0
    private var shrinkWait: Task<Void, Never>?
    /// The time a bar or a menu under the pill takes to go.
    private static let shrinkTime = Duration.milliseconds(300)

    private func placeTour(beside hud: NSWindow) {
        let stackHeight = lowerEdge
        guard case .coachMark = machine.phase, let screen = controller?.hud.screen, let coachMark = coachMark(hudFrame: hud.frame, bounds: screen.visibleFrame) else {
            shrinkWait?.cancel()
            shrinkWait = nil
            placedStackHeight = stackHeight
            panel.orderOut(nil)
            pulse.orderOut(nil)
            return
        }
        // A part that goes from under the pill is on screen while it fades: a HUD coach mark
        // moves up into its place only after that, so it never covers the part.
        let isHUDAnchored: Bool
        if case .onPage = browserTarget {
            isHUDAnchored = false
        } else {
            isHUDAnchored = true
        }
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
        let isNote = model.flow.step?.step.anchor == BrowserAnchor.noteField.rawValue
        let reference = isNote ? controller?.commentBox.window : hud
        panel.show(coachMark.view, frame: coachMark.frame, cardFrame: coachMark.placement.frame, below: reference)
        if panel.containsChrome(NSEvent.mouseLocation) {
            controller?.mouseMoved(to: NSEvent.mouseLocation.flipped)
        }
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
        if anchor == .record, controller?.recording == .ready, let control = anchors.frames[Anchor.recordStart.rawValue] {
            let onScreen = HUDPanel.screenRect(ofContent: control, inWindow: hudFrame)
            return NSPoint(x: onScreen.maxX - 6, y: onScreen.maxY - 6)
        }
        if anchor == .send, controller?.canSend == true, let control = anchors.frames[Anchor.send.rawValue] {
            let onScreen = HUDPanel.screenRect(ofContent: control, inWindow: hudFrame)
            return NSPoint(x: onScreen.maxX - 6, y: onScreen.maxY - 6)
        }
        let asksForClick = step.advance == Action.commentOpened.rawValue || anchor == .recordSource || anchor == .recordStart
        guard asksForClick else {
            return nil
        }
        if BrowserAnchor(rawValue: step.anchor) != nil {
            if case .onPage(let rect) = browserTarget {
                return NSPoint(x: rect.midX, y: rect.midY)
            }
            return nil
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
        guard let step = model.flow.step?.step else {
            return false
        }
        return HUDTourMachine.isHiddenForPause(step: step, snapshot: snapshot())
    }

    private weak var tourHUD: NSWindow?
    private lazy var pulse = PulsePanel()
    private var pageWatch: Task<Void, Never>?

    /// Polls the browser while the state machine is watching a browser anchor.
    private func watchBrowser(_ anchor: BrowserAnchor?) {
        pageWatch?.cancel()
        pageWatch = nil
        browserTarget = anchor == nil ? .none : .loading
        guard let anchor else {
            return
        }
        pageWatch = Task { [weak self] in
            var isFirst = true
            while !Task.isCancelled, let self {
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
                let nextTarget: HUDTourMachine.BrowserTarget
                if let target {
                    nextTarget = .onPage(target)
                } else if anchor == .pageHeading, self.controller?.browser.isLoading == true {
                    nextTarget = .loading
                } else {
                    nextTarget = .missing
                }
                if nextTarget != self.browserTarget {
                    self.browserTarget = nextTarget
                    self.reconcile()
                }
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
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

    /// The lower edge of the HUD's stack under the pill.
    private var lowerEdge: CGFloat {
        anchors.frames[Self.stackAnchor]?.maxY ?? 0
    }

    /// Resolves the screen rect that `step`'s coach mark points at, using `HUDTourMachine`'s
    /// explicit presentation rules.
    private func target(of step: TourStep, hudFrame: NSRect) -> NSRect? {
        let snap = snapshot()
        guard case .coachMark = HUDTourMachine.presentation(flow: model.flow, snapshot: snap) else {
            return nil
        }
        if BrowserAnchor(rawValue: step.anchor) != nil {
            if case .onPage(let rect) = snap.browserTarget {
                return rect
            }
            guard let pill = anchors.frames[Anchor.hud.rawValue] else {
                return nil
            }
            let stack = anchors.frames[Self.stackAnchor] ?? pill
            let content = CGRect(x: pill.minX, y: stack.minY, width: pill.width, height: max(lowerEdge, stack.maxY) - stack.minY)
            return HUDPanel.screenRect(ofContent: content, inWindow: hudFrame)
        }
        guard let pill = anchors.frames[Anchor.hud.rawValue] else {
            return nil
        }
        let stack = anchors.frames[Self.stackAnchor] ?? pill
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

/// Explicit state machine for presenting and synchronizing an onboarding tour with the HUD.
/// Every visibility check, mode switch, browser watch, and end timer flows through `reconcile`.
struct HUDTourMachine: Equatable {
    enum Mode: Equatable {
        case noMode, annotate, record, draw
    }

    enum BrowserTarget: Equatable {
        case none
        case loading
        case onPage(CGRect)
        case missing
    }

    enum Phase: Equatable {
        /// No tour is active (idle or offer chip only).
        case idle
        /// A tour step is active but hidden while paused, off root, loading, or blocked.
        case waiting(step: Int, anchor: String)
        /// Showing the coach mark for this step.
        case coachMark(step: Int, anchor: String)
        /// Showing the self-closing end chip.
        case ended
    }

    struct Snapshot: Equatable {
        var sessionOpen: Bool
        var mode: Mode
        var isInactive: Bool
        var isPausedForOtherApp: Bool
        var hasOpenComment: Bool
        var commentHasText: Bool
        var hasOpenPreview: Bool
        var hasRoomForOnboarding: Bool
        var hasBrowserSheet: Bool
        var browserTarget: BrowserTarget
    }

    enum Effect: Equatable {
        case sendOnboarding(OnboardingFlow.Event)
        case dispatchSession(SessionFlow.Event)
        case watchBrowser(HUDOnboarding.BrowserAnchor?)
        case startEndTimer
        case cancelEndTimer
    }

    private(set) var phase: Phase = .idle
    private(set) var preparedStep: Int?
    private(set) var watchedAnchor: HUDOnboarding.BrowserAnchor?
    private var lastSnapshot: Snapshot?
    /// Mode transition requested by the tour itself, so it is not misread as a user action.
    private var requestedMode: Mode?

    static func isHiddenForPause(step: TourStep, snapshot: Snapshot) -> Bool {
        if snapshot.isInactive {
            return step.advance != HUDOnboarding.Action.sessionActive.rawValue
        }
        return snapshot.isPausedForOtherApp
    }

    /// Pure presentation state for a given `OnboardingFlow` and session `Snapshot`.
    static func presentation(flow: OnboardingFlow, snapshot: Snapshot) -> Phase {
        guard snapshot.sessionOpen, let (step, number, _) = flow.step else {
            return .idle
        }
        if step.isEnd {
            return .ended
        }
        if isHiddenForPause(step: step, snapshot: snapshot) || snapshot.hasOpenPreview {
            return .waiting(step: number, anchor: step.anchor)
        }
        let showsOnRootOnly = flow.touring?.page == nil && !flow.isWelcome
        if showsOnRootOnly, !snapshot.hasRoomForOnboarding {
            return .waiting(step: number, anchor: step.anchor)
        }
        if let browserAnchor = HUDOnboarding.BrowserAnchor(rawValue: step.anchor) {
            switch snapshot.browserTarget {
            case .onPage:
                return .coachMark(step: number, anchor: step.anchor)
            case .missing where browserAnchor != .noteField && !snapshot.hasBrowserSheet && !snapshot.hasOpenComment:
                return .coachMark(step: number, anchor: step.anchor)
            default:
                return .waiting(step: number, anchor: step.anchor)
            }
        }
        guard let anchor = HUDOnboarding.Anchor(rawValue: step.anchor) else {
            return .waiting(step: number, anchor: step.anchor)
        }
        switch anchor {
        case .recordBar, .recordSource, .recordStart:
            return snapshot.mode == .record ? .coachMark(step: number, anchor: step.anchor) : .waiting(step: number, anchor: step.anchor)
        case .drawBar:
            return snapshot.mode == .draw ? .coachMark(step: number, anchor: step.anchor) : .waiting(step: number, anchor: step.anchor)
        default:
            return snapshot.hasOpenComment ? .waiting(step: number, anchor: step.anchor) : .coachMark(step: number, anchor: step.anchor)
        }
    }

    mutating func reconcile(flow: OnboardingFlow, snapshot: Snapshot) -> [Effect] {
        var effects: [Effect] = []

        if flow.touring != nil, !snapshot.sessionOpen {
            if watchedAnchor != nil {
                watchedAnchor = nil
                effects.append(.watchBrowser(nil))
            }
            if phase == .ended {
                effects.append(.cancelEndTimer)
            }
            phase = .idle
            preparedStep = nil
            requestedMode = nil
            lastSnapshot = snapshot
            effects.append(.sendOnboarding(.interrupt))
            return effects
        }

        guard let (step, number, _) = flow.step else {
            if watchedAnchor != nil {
                watchedAnchor = nil
                effects.append(.watchBrowser(nil))
            }
            if phase == .ended {
                effects.append(.cancelEndTimer)
            }
            phase = .idle
            preparedStep = nil
            requestedMode = nil
            lastSnapshot = snapshot
            return effects
        }

        let previous = lastSnapshot
        lastSnapshot = snapshot
        let wasRequested = requestedMode != nil && snapshot.mode == requestedMode
        if wasRequested {
            requestedMode = nil
        }

        // User-driven session and mode changes advance the current step.
        if let previous, preparedStep == number {
            if snapshot.isInactive != previous.isInactive {
                let action: HUDOnboarding.Action = snapshot.isInactive ? .sessionInactive : .sessionActive
                effects.append(.sendOnboarding(.did(action.rawValue)))
            }
            if snapshot.mode != previous.mode, !wasRequested {
                let anchor = HUDOnboarding.Anchor(rawValue: step.anchor)
                switch snapshot.mode {
                case .annotate:
                    effects.append(.sendOnboarding(.did(HUDOnboarding.Action.annotateOpened.rawValue)))
                case .record:
                    if anchor == .annotate {
                        effects.append(.sendOnboarding(.next))
                    } else {
                        effects.append(.sendOnboarding(.did(HUDOnboarding.Action.recordOpened.rawValue)))
                    }
                case .draw:
                    if anchor == .record {
                        effects.append(.sendOnboarding(.next))
                    } else {
                        effects.append(.sendOnboarding(.did(HUDOnboarding.Action.drawOpened.rawValue)))
                    }
                case .noMode:
                    if previous.mode == .record, anchor == .recordSource || anchor == .recordStart {
                        effects.append(.sendOnboarding(.next))
                    } else if previous.mode == .draw, anchor == .draw || anchor == .drawBar {
                        effects.append(.sendOnboarding(.next))
                    }
                }
            }
            if !effects.isEmpty {
                phase = Self.presentation(flow: flow, snapshot: snapshot)
                return effects
            }
        }

        let browserAnchor = HUDOnboarding.BrowserAnchor(rawValue: step.anchor)
        if browserAnchor != watchedAnchor {
            watchedAnchor = browserAnchor
            effects.append(.watchBrowser(browserAnchor))
        }

        // A note step with no open comment box steps past (on Next) or back (on Back/close).
        if browserAnchor == .noteField, !snapshot.hasOpenComment {
            let cameByNext = preparedStep.map { $0 < number } ?? false
            preparedStep = number
            phase = .waiting(step: number, anchor: step.anchor)
            effects.append(.sendOnboarding(cameByNext ? .next : .back))
            return effects
        }

        // Prepare HUD state when entering a new step (wait while a preview card is open).
        if number != preparedStep, !snapshot.hasOpenPreview {
            let wasEnded = phase == .ended
            preparedStep = number
            requestedMode = nil
            if wasEnded, !step.isEnd {
                effects.append(.cancelEndTimer)
            }
            if browserAnchor != .noteField, snapshot.hasOpenComment, !snapshot.commentHasText {
                effects.append(.dispatchSession(.escape))
            }
            if step.isEnd {
                phase = .ended
                effects.append(.startEndTimer)
                return effects
            }
            if snapshot.isInactive, step.advance != HUDOnboarding.Action.sessionActive.rawValue {
                effects.append(.dispatchSession(.activate))
            }
            if let anchor = HUDOnboarding.Anchor(rawValue: step.anchor), !snapshot.isInactive || step.advance != HUDOnboarding.Action.sessionActive.rawValue {
                switch anchor {
                case .annotate:
                    if snapshot.mode != .annotate {
                        requestedMode = .annotate
                        effects.append(.dispatchSession(.toggleAnnotating))
                    }
                case .record, .recordBar, .recordSource, .recordStart:
                    if snapshot.mode != .record {
                        requestedMode = .record
                        effects.append(.dispatchSession(.toggleRecordingMode))
                    }
                case .draw, .drawBar:
                    if snapshot.mode != .draw {
                        requestedMode = .draw
                        effects.append(.dispatchSession(.startDrawing))
                    }
                case .hud:
                    if snapshot.mode == .draw {
                        requestedMode = .noMode
                        effects.append(.dispatchSession(.finishDrawing))
                    } else if snapshot.mode == .record {
                        requestedMode = .noMode
                        effects.append(.dispatchSession(.toggleRecordingMode))
                    }
                case .status, .modes, .send:
                    break
                }
            }
        }

        phase = Self.presentation(flow: flow, snapshot: snapshot)
        return effects
    }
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
private final class TourPanel: NSPanel, TildeChromeWindow {
    private let hosting = FirstMouseHostingView(rootView: AnyView(EmptyView()))
    private var cardFrame: NSRect = .zero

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

    func containsChrome(_ point: NSPoint) -> Bool {
        cardFrame.contains(point)
    }

    func show(_ view: AnyView, frame: NSRect, cardFrame: NSRect, below reference: NSWindow? = nil) {
        self.cardFrame = cardFrame
        hosting.rootView = view
        setFrame(frame, display: true)
        if let reference, reference.isVisible, reference.windowNumber > 0 {
            order(.below, relativeTo: reference.windowNumber)
        } else {
            orderFrontRegardless()
        }
    }

    override func orderOut(_ sender: Any?) {
        cardFrame = .zero
        super.orderOut(sender)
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
