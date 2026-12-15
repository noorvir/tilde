import AppKit
import Combine
import os
import SwiftUI
import TildeCore
import TildeOnboarding

/// Bridges `TildeOnboarding` to the floating HUD: supplies the running version, named anchor
/// frames, shortcut values, and HUD chrome, and drives `HUDTourMachine` for tour coach marks.
@MainActor
final class HUDOnboarding {
    /// HUD controls that a tour step can point at. Listed in `TildeOnboarding/Resources/README.md`.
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
        /// The button of Record's bar that starts and pauses a clip.
        case recordStart
        /// Select screen area option in Record's source dropdown and picker.
        case screenArea
        /// Wireframe tool button in Draw's accessory bar.
        case wireframeTool
        /// Done button in Draw's accessory bar.
        case drawDone
    }

    /// Named placeholders that a step's title or text can interpolate, such as `{startShortcut}`.
    enum Value: String, CaseIterable {
        case startShortcut
        case annotateShortcut
        case recordShortcut
        case drawShortcut
        case clipShortcut
        case returnKey
        case sendKey
        case sendAction
        case sendDetail
    }

    /// User actions that can auto-advance a step via its `advance` field.
    enum Action: String, CaseIterable {
        case sessionInactive
        case sessionActive
        case noteSaved
        case clipSaved
        case reportSent
        case screenAreaPicked
        case wireframeToolPicked
    }

    private var values: [String: String] {
        controller.map { Self.values(with: $0.shortcuts, isLocal: $0.session?.isLocal ?? true) } ?? [:]
    }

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

    static func values(with shortcuts: ShortcutStore, isLocal: Bool = true) -> [String: String] {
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
            Value.sendAction.rawValue: isLocal ? "Copy" : "Send",
            Value.sendDetail.rawValue: isLocal ? "Copy your notes and paste them into your agent." : "Send your notes directly to your agent.",
        ]
    }

    func did(_ action: Action) {
        if action == .reportSent, !model.flow.isWelcome, model.flow.touring != nil {
            while model.flow.touring != nil, model.flow.end == nil {
                model.send(.next)
            }
            if model.flow.end != nil {
                sourceCleanupClearedForSend()
            }
        }
        model.send(.did(action.rawValue))
    }

    private func sourceCleanupClearedForSend() {
        machine.markSourceChosen()
    }

    func refreshPlacement() {
        if let hud = tourHUD {
            placeTour(beside: hud)
        }
    }

    func didChooseSource() {
        machine.markSourceChosen()
    }

    /// Explicit state machine governing tour presentation, mode sync, source cleanup, and end timer.
    private(set) var machine = HUDTourMachine()
    private var isReconciling = false

    let model: Onboarding
    let anchors = OnboardingAnchors()
    /// Opens Settings directly to the Changelog page.
    var onOpenChangelog: () -> Void = {}
    private weak var controller: AnnotationController?
    private weak var tourHUD: NSWindow?
    private var panel: TourPanel?
    private var pulse: PulsePanel?
    private var hudChanges: AnyCancellable?
    private var tourChanges: AnyCancellable?
    private var noteChanges: AnyCancellable?
    nonisolated(unsafe) private var hudMoves: NSObjectProtocol?
    private let endTimer = Countdown()

    deinit {
        if let hudMoves {
            NotificationCenter.default.removeObserver(hudMoves)
        }
    }

    private struct SizeKey: Equatable {
        let step: TourStep
        let number: Int
        let count: Int
        let values: [String: String]
        let keys: Set<String>
        let axis: CoachMarkPlacement.Axis
    }
    private var cachedSize: (key: SizeKey, size: CGSize)?

    /// `version`: the running app's; the bundle's when nil.
    init(controller: AnnotationController, version: String? = nil, content: OnboardingContent? = .bundled, defaults: UserDefaults) {
        self.controller = controller
        let bundleVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String
        let isNewInstall = SetupModel.isNewInstall(in: defaults)
        let anchors = Set(Anchor.allCases.map(\.rawValue))
        model = Onboarding(version: version ?? bundleVersion ?? "", isNewInstall: isNewInstall, anchors: anchors, content: content, defaults: defaults)

        let parts = [
            controller.objectWillChange, controller.hud.objectWillChange, controller.drawing.objectWillChange,
            controller.notices.objectWillChange, controller.browserOffer.objectWillChange, controller.savedVideos.objectWillChange,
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

    func takeTour() {
        model.send(.takeTour)
    }

    func openChangelog() {
        model.send(.openChangelog)
        onOpenChangelog()
    }

    /// How long the tour's end chip shows under the HUD.
    static let endDuration: TimeInterval = 3
    /// Slightly longer when the end chip offers a Changelog button.
    static let releaseEndDuration: TimeInterval = 5

    /// The title of the tour's end chip, while it shows on an open session.
    var endTitle: String? {
        guard controller?.isOpen == true else {
            return nil
        }
        return model.flow.end?.filled(with: values).title
    }

    /// Appends the tour's end title to the sent pill text when Copy/Send finishes the tour.
    func sentNotice(base: String) -> String {
        guard let title = model.flow.end?.filled(with: values).title else {
            return base
        }
        return "\(base). \(title)"
    }

    /// Keeps the sent pill visible slightly longer when it also shows the tour's completion text.
    var sentDuration: TimeInterval {
        model.flow.end != nil ? 2.5 : 1.6
    }

    private func snapshot() -> HUDTourMachine.Snapshot {
        guard let controller else {
            return HUDTourMachine.Snapshot(
                sessionOpen: false, mode: .noMode, isInactive: false, isPausedForOtherApp: false,
                hasOpenComment: false, commentHasText: false, hasOpenPreview: false, hasQuestion: false,
                hasRoomForOnboarding: false, canSwitchMode: false
            )
        }
        let mode: HUDTourMachine.Mode
        if let open = controller.flow.session {
            switch (open.isDrawing, open.activity, open.pauses.isEmpty) {
            case (true, _, _): mode = .draw
            case (false, .recording, _), (false, .picking, _): mode = .record
            case (false, .annotating, true): mode = .annotate
            case (false, .annotating, false): mode = .noMode
            }
        } else {
            mode = .noMode
        }
        let clipBusy = controller.recording != nil && controller.recording != .ready
        let hasQuestion = controller.flow.session?.question != nil
        let canSwitchMode = !clipBusy && !hasQuestion && !controller.pendingClipPreview
            && controller.flow.session?.panel != .preview && !controller.commentBox.hasText
        let pickKind: SessionFlow.PickKind?
        if case .picking(let kind) = controller.flow.session?.activity {
            pickKind = kind
        } else {
            pickKind = nil
        }
        return HUDTourMachine.Snapshot(
            sessionOpen: controller.session != nil,
            mode: mode,
            isInactive: controller.isInactive,
            isPausedForOtherApp: controller.pauses.contains(.otherApp),
            hasOpenComment: controller.commentBox.isOpen,
            commentHasText: controller.commentBox.hasText,
            hasOpenPreview: controller.flow.session?.panel == .preview,
            hasQuestion: hasQuestion,
            hasRoomForOnboarding: controller.hasRoomForOnboarding,
            canSwitchMode: canSwitchMode,
            pickKind: pickKind,
            clipBusy: clipBusy
        )
    }

    private static let log = Logger(subsystem: "dev.tilde.app", category: "onboarding")

    /// Runs the tour state machine against the current session and executes its effects.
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
            if !run(effects) {
                break
            }
        }
        if let hud = tourHUD {
            placeTour(beside: hud)
        }
    }

    @discardableResult
    private func run(_ effects: [HUDTourMachine.Effect]) -> Bool {
        var stateChanged = false
        for effect in effects {
            switch effect {
            case .sendOnboarding(let event):
                Self.log.notice("tour effect onboarding \(String(describing: event), privacy: .public)")
                model.send(event)
                stateChanged = true
            case .dispatchSession(let event):
                if let controller, controller.accepts(event) {
                    controller.dispatch(event)
                    stateChanged = true
                } else if Self.isModeSwitch(event) {
                    machine.clearRequestedMode()
                }
            case .startEndTimer:
                startEndTimer()
            case .cancelEndTimer:
                endTimer.cancel()
            }
        }
        return stateChanged
    }

    private static func isModeSwitch(_ event: SessionFlow.Event) -> Bool {
        switch event {
        case .toggleAnnotating, .toggleRecordingMode, .startDrawing, .finishDrawing: true
        default: false
        }
    }

    func skipTour() {
        model.send(.skip)
        if model.flow.phase == .idle {
            run(machine.takeCleanupEffects(in: snapshot()))
        }
    }

    func advanceTour() {
        model.send(.next)
        if model.flow.phase == .idle {
            run(machine.takeCleanupEffects(in: snapshot()))
        }
    }

    private func startEndTimer() {
        let seconds = model.flow.isWelcome ? Self.endDuration : Self.releaseEndDuration
        endTimer.start(seconds) { [weak self] in
            guard self?.model.flow.end != nil else {
                return
            }
            self?.model.send(.next)
        }
    }

    // MARK: - The tour's panel

    /// Shows each step of a tour in a panel beside the floating HUD and keeps it aligned as the HUD moves.
    func showTours(beside hud: NSWindow) {
        if let hudMoves {
            NotificationCenter.default.removeObserver(hudMoves)
        }
        tourHUD = hud
        anchors.onChange = { [weak self] in
            self?.reconcile()
        }
        tourChanges = model.$flow
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.reconcile()
            }
        noteChanges = controller?.commentBox.$target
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

    private var placedStackHeight: CGFloat = 0
    private var placedStep: Int?
    private var placedHUDOrigin: NSPoint?
    private let shrinkTimer = Countdown()

    private func placeTour(beside hud: NSWindow) {
        let stackHeight = lowerEdge
        guard case .coachMark(let stepNumber, _) = machine.phase, let screen = controller?.hud.screen,
              let coachMark = coachMark(hudFrame: hud.frame, bounds: screen.visibleFrame, verifiedVisible: true)
        else {
            shrinkTimer.cancel()
            placedStackHeight = stackHeight
            placedStep = nil
            placedHUDOrigin = nil
            if panel?.isVisible == true {
                panel?.orderOut(nil)
            }
            if pulse?.isVisible == true {
                pulse?.orderOut(nil)
            }
            return
        }
        let targetPulse = clickPoint(hudFrame: hud.frame)
        if targetPulse == nil, pulse?.isVisible == true {
            pulse?.orderOut(nil)
        }
        // Only delay sliding up when the same step stays on screen while a bar fades out;
        // a step change or HUD drag updates immediately so panels never freeze at stale coordinates.
        let hudMoved = placedHUDOrigin != hud.frame.origin
        if !hudMoved, placedStep == stepNumber, stackHeight < placedStackHeight - 0.5 {
            if !shrinkTimer.isPending {
                shrinkTimer.start(0.3) { [weak self, weak hud] in
                    guard let self, let hud else {
                        return
                    }
                    self.placedStackHeight = self.lowerEdge
                    self.placeTour(beside: hud)
                }
            }
            return
        }
        shrinkTimer.cancel()
        placedStackHeight = stackHeight
        placedStep = stepNumber
        placedHUDOrigin = hud.frame.origin
        let tourPanel = panel ?? {
            let made = TourPanel()
            panel = made
            return made
        }()
        tourPanel.show(coachMark.view, frame: coachMark.frame, cardFrame: coachMark.placement.frame, below: hud)
        if tourPanel.containsChrome(NSEvent.mouseLocation) {
            controller?.mouseMoved(to: NSEvent.mouseLocation.flipped)
        }
        if let point = targetPulse {
            let pulsePanel = pulse ?? {
                let made = PulsePanel()
                pulse = made
                return made
            }()
            pulsePanel.show(at: point, above: hud)
        }
    }

    /// Pulses the Record start/pause button while ready, or Copy when notes are ready to send.
    private func clickPoint(hudFrame: NSRect) -> NSPoint? {
        guard let step = model.flow.step?.step, let anchor = Anchor(rawValue: step.anchor) else {
            return nil
        }
        let target: Anchor?
        switch anchor {
        case .record where controller?.recording == .ready:
            target = .recordStart
        case .screenArea where controller?.isPickingOnScreen == true || controller?.isSourcePickerOpen == true:
            target = .screenArea
        case .screenArea where controller?.isPickingArea == true:
            return controller?.areaSelection.recordPulsePoint
        case .wireframeTool where controller?.isDrawing == true:
            if controller?.drawing.isWireframeTool != true || controller?.drawing.isToolDown == true {
                target = .wireframeTool
            } else if controller?.drawing.panel.hasWireframes == true || controller?.drawing.panel.hasGroup == true {
                target = .drawDone
            } else {
                return nil
            }
        case .send where controller?.canSend == true:
            target = .send
        default:
            target = nil
        }
        guard let target, let control = anchors.frames[target.rawValue] else {
            return nil
        }
        let onScreen = HUDPanel.screenRect(ofContent: control, inWindow: hudFrame)
        if target == .screenArea, controller?.isPickingOnScreen == true {
            return NSPoint(x: onScreen.maxX - 14, y: onScreen.midY)
        }
        return NSPoint(x: onScreen.maxX - 6, y: onScreen.maxY - 6)
    }

    /// A coach mark placed beside the HUD.
    struct PlacedCoachMark {
        let placement: CoachMarkPlacement
        let view: AnyView
        let frame: NSRect
    }

    /// Places the active tour step's coach mark relative to `hudFrame` within `bounds`.
    func coachMark(hudFrame: NSRect, bounds: NSRect, verifiedVisible: Bool = false) -> PlacedCoachMark? {
        guard let (shown, number, count) = model.flow.step, let labels = model.labels,
              let target = target(of: shown, hudFrame: hudFrame, verifiedVisible: verifiedVisible)
        else {
            return nil
        }
        let values = values
        let keys = keyNames
        let model = self.model
        func view(_ arrow: CoachMarkShape.Arrow) -> CoachMark {
            CoachMark(step: shown, values: values, keys: keys, number: number, count: count, arrow: arrow, labels: labels, chrome: Self.chrome) { [weak self] in
                self?.skipTour()
            } onBack: {
                model.send(.back)
            } onNext: { [weak self] in
                self?.advanceTour()
            }
        }

        let isSideScreenArea = shown.anchor == Anchor.screenArea.rawValue
            && (controller?.isPickingOnScreen == true || controller?.isSourcePickerOpen == true)
        let axis: CoachMarkPlacement.Axis = isSideScreenArea ? .horizontal : .vertical
        let key = SizeKey(step: shown, number: number, count: count, values: values, keys: keys, axis: axis)
        let size: CGSize
        if let cached = cachedSize, cached.key == key {
            size = cached.size
        } else {
            let probeEdge: CoachMarkShape.Arrow.Edge = axis == .horizontal ? .leading : .top
            size = NSHostingView(rootView: view(CoachMarkShape.Arrow(edge: probeEdge, x: 0))).fittingSize
            cachedSize = (key, size)
        }
        let gap: CGFloat = axis == .horizontal
            ? (controller?.isPickingOnScreen == true ? MenuCard<EmptyView>.padding + 4 : 18)
            : 4
        var placementBounds = bounds
        // Keep the side coach mark aligned with the dropdown top so it stays clear of the recording bar above it.
        if axis == .horizontal, controller?.isPickingOnScreen == true {
            let dropdownTop = target.maxY + target.height + HUDAccessory.size.scaled(2) + MenuCard<EmptyView>.padding
            let margin: CGFloat = 8
            if dropdownTop - size.height >= bounds.minY + margin {
                placementBounds = CGRect(
                    x: bounds.minX,
                    y: bounds.minY,
                    width: bounds.width,
                    height: min(bounds.height, (dropdownTop + margin) - bounds.minY)
                )
            }
        }
        let placement = CoachMarkPlacement(size: size, pointingAt: target, in: placementBounds, axis: axis, gap: gap)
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

    private var lowerEdge: CGFloat {
        anchors.frames[Self.stackAnchor]?.maxY ?? 0
    }

    private func target(of step: TourStep, hudFrame: NSRect, verifiedVisible: Bool) -> NSRect? {
        if !verifiedVisible {
            guard case .coachMark = HUDTourMachine.presentation(flow: model.flow, snapshot: snapshot()) else {
                return nil
            }
        }
        guard let pill = anchors.frames[Anchor.hud.rawValue] else {
            return nil
        }
        if step.anchor == Anchor.screenArea.rawValue,
           controller?.isPickingOnScreen == true || controller?.isSourcePickerOpen == true
        {
            guard let control = anchors.frames[step.anchor] else {
                return nil
            }
            return HUDPanel.screenRect(ofContent: control, inWindow: hudFrame)
        }
        let stack = anchors.frames[Self.stackAnchor] ?? pill
        let control: CGRect
        if step.anchor == Anchor.wireframeTool.rawValue {
            guard let button = anchors.frames[step.anchor] else {
                return nil
            }
            control = button
        } else if step.anchor == Anchor.screenArea.rawValue {
            control = anchors.frames[Anchor.recordStart.rawValue] ?? pill
        } else {
            control = anchors.frames[step.anchor] ?? pill
        }
        let content = CGRect(x: control.minX, y: stack.minY, width: control.width, height: stack.maxY - stack.minY)
        return HUDPanel.screenRect(ofContent: content, inWindow: hudFrame)
    }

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

/// Explicit state machine governing tour visibility, mode synchronization, and end timer.
struct HUDTourMachine: Equatable {
    enum Mode: Equatable {
        case noMode, annotate, record, draw
    }

    enum Phase: Equatable {
        case idle
        case waiting(step: Int, anchor: String)
        case coachMark(step: Int, anchor: String)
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
        var hasQuestion: Bool
        var hasRoomForOnboarding: Bool
        var canSwitchMode: Bool
        var pickKind: SessionFlow.PickKind? = nil
        var clipBusy: Bool = false

        var isPickingSource: Bool {
            pickKind == .onScreen || pickKind == .picker
        }

        var isPickingArea: Bool {
            pickKind == .area
        }
    }

    /// Restoration work owed when the tour switched modes or opened Record's source dropdown.
    enum SourceCleanup: Equatable {
        case none
        case restoreMode(Mode)
    }

    enum Effect: Equatable {
        case sendOnboarding(OnboardingFlow.Event)
        case dispatchSession(SessionFlow.Event)
        case startEndTimer
        case cancelEndTimer
    }

    private(set) var phase: Phase = .idle
    private(set) var preparedStep: Int?
    private(set) var sourceCleanup: SourceCleanup = .none
    private var lastSnapshot: Snapshot?
    /// Mode transition requested by the tour itself, so it is not misread as a user action.
    private var requestedMode: Mode?

    /// Clears a pending mode request if the session declined the dispatch.
    mutating func clearRequestedMode() {
        requestedMode = nil
        sourceCleanup = .none
    }

    /// Clears pending source-dropdown cleanup once the user chooses a source or screen area.
    mutating func markSourceChosen() {
        sourceCleanup = .none
    }

    /// Consumes `sourceCleanup` and returns any session events needed to restore the prior mode or close the dropdown.
    mutating func takeCleanupEffects(in snapshot: Snapshot) -> [Effect] {
        let cleanup = sourceCleanup
        sourceCleanup = .none
        guard snapshot.isPickingSource || snapshot.isPickingArea || (snapshot.mode == .record && !snapshot.clipBusy) || snapshot.mode == .draw else {
            return []
        }
        switch cleanup {
        case .none:
            return []
        case .restoreMode(.draw):
            return snapshot.mode == .draw ? [] : [.dispatchSession(.startDrawing)]
        case .restoreMode(.annotate):
            return [.dispatchSession(.toggleAnnotating)]
        case .restoreMode(.noMode):
            switch snapshot.mode {
            case .record: return [.dispatchSession(.toggleRecordingMode)]
            case .draw: return [.dispatchSession(.finishDrawing)]
            default: return []
            }
        case .restoreMode(.record):
            if snapshot.mode == .draw {
                return [.dispatchSession(.toggleRecordingMode)]
            }
            return (snapshot.isPickingSource || snapshot.isPickingArea) ? [.dispatchSession(.pickSource)] : []
        }
    }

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
        if isHiddenForPause(step: step, snapshot: snapshot) || snapshot.hasOpenPreview || snapshot.hasOpenComment || snapshot.hasQuestion {
            return .waiting(step: number, anchor: step.anchor)
        }
        if !flow.isWelcome {
            if step.anchor == HUDOnboarding.Anchor.screenArea.rawValue {
                guard snapshot.isPickingSource || snapshot.isPickingArea else {
                    return .waiting(step: number, anchor: step.anchor)
                }
            } else if step.anchor == HUDOnboarding.Anchor.wireframeTool.rawValue {
                guard snapshot.mode == .draw else {
                    return .waiting(step: number, anchor: step.anchor)
                }
            } else if !snapshot.hasRoomForOnboarding {
                return .waiting(step: number, anchor: step.anchor)
            }
        }
        guard HUDOnboarding.Anchor(rawValue: step.anchor) != nil else {
            return .waiting(step: number, anchor: step.anchor)
        }
        return .coachMark(step: number, anchor: step.anchor)
    }

    mutating func reconcile(flow: OnboardingFlow, snapshot: Snapshot) -> [Effect] {
        var effects: [Effect] = []

        if flow.touring != nil, !snapshot.sessionOpen {
            if phase == .ended {
                effects.append(.cancelEndTimer)
            }
            phase = .idle
            preparedStep = nil
            requestedMode = nil
            sourceCleanup = .none
            lastSnapshot = snapshot
            effects.append(.sendOnboarding(.interrupt))
            return effects
        }

        guard let (step, number, _) = flow.step else {
            if phase == .ended {
                effects.append(.cancelEndTimer)
            }
            phase = .idle
            preparedStep = nil
            requestedMode = nil
            sourceCleanup = .none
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
                switch (anchor, snapshot.mode) {
                case (.annotate, .record), (.record, .draw):
                    effects.append(.sendOnboarding(.next))
                case (.draw, .noMode) where previous.mode == .draw:
                    effects.append(.sendOnboarding(.next))
                case (.wireframeTool, .noMode) where previous.mode == .draw:
                    effects.append(.sendOnboarding(.next))
                case (.wireframeTool, let newMode) where previous.mode == .draw && newMode != .draw:
                    effects.append(.sendOnboarding(.skip))
                    sourceCleanup = .none
                default:
                    break
                }
            }
            if step.anchor == HUDOnboarding.Anchor.screenArea.rawValue {
                if previous.isPickingArea, !snapshot.isPickingArea, !snapshot.clipBusy {
                    effects.append(.sendOnboarding(.next))
                } else if previous.isPickingSource, !snapshot.isPickingSource, !snapshot.isPickingArea {
                    effects.append(.sendOnboarding(.skip))
                    effects.append(contentsOf: takeCleanupEffects(in: snapshot))
                }
            }
            if !effects.isEmpty {
                phase = Self.presentation(flow: flow, snapshot: snapshot)
                return effects
            }
        }

        // Prepare HUD state when entering a new step once mode switches are allowed.
        if number != preparedStep, snapshot.canSwitchMode {
            let wasEnded = phase == .ended
            preparedStep = number
            requestedMode = nil
            if wasEnded, !step.isEnd {
                effects.append(.cancelEndTimer)
            }
            if snapshot.hasOpenComment, !snapshot.commentHasText {
                effects.append(.dispatchSession(.escape))
            }
            if step.isEnd {
                phase = .ended
                effects.append(contentsOf: takeCleanupEffects(in: snapshot))
                effects.append(.startEndTimer)
                return effects
            }
            if snapshot.isInactive, step.advance != HUDOnboarding.Action.sessionActive.rawValue {
                effects.append(.dispatchSession(.activate))
            }
            if let anchor = HUDOnboarding.Anchor(rawValue: step.anchor), !snapshot.isInactive || step.advance != HUDOnboarding.Action.sessionActive.rawValue {
                switch anchor {
                case .annotate where snapshot.mode != .annotate:
                    requestedMode = .annotate
                    effects.append(.dispatchSession(.toggleAnnotating))
                case .record where snapshot.mode != .record:
                    requestedMode = .record
                    effects.append(.dispatchSession(.toggleRecordingMode))
                case .screenArea:
                    if sourceCleanup == .none {
                        sourceCleanup = .restoreMode(snapshot.mode)
                    }
                    if snapshot.mode != .record {
                        requestedMode = .record
                        effects.append(.dispatchSession(.toggleRecordingMode))
                        effects.append(.dispatchSession(.openSourceDropdown))
                    } else {
                        effects.append(.dispatchSession(.openSourceDropdown))
                    }
                case .wireframeTool:
                    if sourceCleanup == .none {
                        sourceCleanup = .restoreMode(snapshot.mode)
                    }
                    if snapshot.mode != .draw {
                        requestedMode = .draw
                        effects.append(.dispatchSession(.startDrawing))
                    }
                case .draw where snapshot.mode != .draw:
                    requestedMode = .draw
                    effects.append(.dispatchSession(.startDrawing))
                case .hud where snapshot.mode == .draw:
                    requestedMode = .noMode
                    effects.append(.dispatchSession(.finishDrawing))
                case .hud where snapshot.mode == .record:
                    requestedMode = .noMode
                    effects.append(.dispatchSession(.toggleRecordingMode))
                default:
                    break
                }
            }
        }

        phase = Self.presentation(flow: flow, snapshot: snapshot)
        return effects
    }
}

extension AnnotationController {
    /// True when the floating HUD is on screen with no sub-bar, confirmation, notice, or list below it.
    var hasRoomForOnboarding: Bool {
        guard case .open(let open) = mode, hud.isShown, !hud.isInBrowser else {
            return false
        }
        let hasNoBar = open.activity == .annotating && !open.isDrawing && (open.pauses.isEmpty || open.pauses == [.user])
        let showsQuestionOrPanel = open.question != nil || open.panel != nil
        let showsNote = notices.notice != nil || notices.pause != nil || savedVideos.saved != nil
        let showsBrowserOffer = showsBrowserAccessory || browserOffer.showsToast
        let showsList = hud.showsList && !drafts.isEmpty
        return hasNoBar && !showsQuestionOrPanel && !showsNote && !showsBrowserOffer && !showsList
    }
}

/// The offer of a release's tour under the HUD, and the brief end chip when a tour finishes.
struct HUDReleaseChip: View {
    @ObservedObject private var model: Onboarding
    private let onboarding: HUDOnboarding
    let hasRoom: Bool
    @State private var isOut: Bool

    init(onboarding: HUDOnboarding, hasRoom: Bool) {
        model = onboarding.model
        self.onboarding = onboarding
        self.hasRoom = hasRoom
        _isOut = State(initialValue: hasRoom)
    }

    static let motion = Animation.spring(duration: 0.28)
    static let arrival = Animation.spring(duration: 0.4, bounce: 0.35)
    static let wait = Duration.milliseconds(150)

    private static let fromThePill = AnyTransition.modifier(
        active: OutOfThePill(progress: 0), identity: OutOfThePill(progress: 1)
    )

    var body: some View {
        VStack(spacing: 0) {
            if let title = onboarding.endTitle {
                let changelogLabel = model.flow.isWelcome ? nil : model.labels?.changelog
                TourEndChip(
                    title: title, changelogLabel: changelogLabel, chrome: HUDOnboarding.chrome,
                    onChangelog: changelogLabel == nil ? nil : { withAnimation(Self.motion) { onboarding.openChangelog() } }
                )
                    .transition(.asymmetric(insertion: Self.fromThePill, removal: .scale(scale: 0.5, anchor: .top).combined(with: .opacity)))
            } else if isOut, let offer = model.flow.offer(mayShow: hasRoom), let labels = model.labels {
                ReleaseChip(release: offer, isWelcome: model.flow.isWelcome, labels: labels, chrome: HUDOnboarding.chrome) {
                    withAnimation(Self.motion) { onboarding.takeTour() }
                } onChangelog: {
                    withAnimation(Self.motion) { onboarding.openChangelog() }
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
    func onboardingAnchor(_ anchor: HUDOnboarding.Anchor) -> some View {
        onboardingAnchor(anchor.rawValue)
    }

    func onboardingAnchors(of onboarding: HUDOnboarding) -> some View {
        onboardingAnchors(onboarding.anchors)
    }
}

/// Borderless non-activating panel for a tour coach mark. Orders below the HUD so tooltips stay above it.
private final class TourPanel: NSPanel, TildeChromeWindow {
    private let hosting = FirstMouseHostingView(rootView: AnyView(EmptyView()))
    private var cardFrame: NSRect = .zero

    init() {
        super.init(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        configureBorderlessChrome(level: .screenSaver)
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

/// Click-through green ring pulsing over the active tour step's click target.
private final class PulsePanel: NSPanel {
    private static let dot: CGFloat = 10
    /// Room for the expanded ring plus its scaled stroke width (`(dot + dot/4) * reach`), with margin.
    private static let side = ((dot + dot / 4) * SonarDot.reach).rounded(.up) + 8

    init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: Self.side, height: Self.side),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        configureBorderlessChrome(level: .screenSaver)
        ignoresMouseEvents = true
        contentView = NSHostingView(rootView: SonarDot(color: .green, size: Self.dot).frame(width: Self.side, height: Self.side))
    }

    func show(at point: NSPoint, above reference: NSWindow? = nil) {
        let frame = NSRect(x: point.x - Self.side / 2, y: point.y - Self.side / 2, width: Self.side, height: Self.side)
        if frame != self.frame {
            setFrame(frame, display: true)
        }
        if let reference, reference.isVisible, reference.windowNumber > 0 {
            order(.above, relativeTo: reference.windowNumber)
        } else {
            orderFrontRegardless()
        }
    }
}
