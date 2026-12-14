import TildeCore
import AppKit
import Combine
import os

/// The session on screen. It sends every event to `SessionFlow` and runs the effects, keeps
/// the session's notes, and starts, stops and joins the parts that do the work: each part
/// tells the controller what happened, and the controller tells the other parts. A view
/// observes it for the flow, the session and the notes, and each part whose state it shows.
@MainActor
final class AnnotationController: ObservableObject {
    typealias PauseReason = SessionFlow.PauseReason

    // MARK: - The session and its notes

    /// What the session on screen does; every change goes through `dispatch(_:)`.
    @Published private(set) var flow = SessionFlow(mode: .idle) {
        didSet {
            // First: the panels follow it before any effect of the change runs. In Tilde's
            // browser a session is not inactive while another app is in front, only paused:
            // its panels leave the screen then too, so none shows over the other app.
            syncChromeState()
            updateOverlayInput()
            tracker.isPaused = !pauses.isEmpty
            camera.update(isRecordMode: isRecordMode, showsBar: !isClipBusy && !isPickingArea)
        }
    }
    /// The user's app, which takes the keyboard when the session gives it away.
    let otherApp = OtherAppKeyboard()
    nonisolated(unsafe) private var keyboardObservers: [NSObjectProtocol] = []
    /// Counts the events sent to the flow: tells whether a press on the HUD did anything.
    private(set) var dispatchCount = 0
    /// Incremented only when `flow.mode` changes (background `.editNote` does not invalidate picks).
    private(set) var flowGeneration = 0
    private(set) var isDispatching = false
    private var pendingDispatches: [(SessionFlow.Event, [SessionFlow.Effect: () -> Void])] = []
    /// The count after a press on the HUD, until the press ends.
    var countAtHUDPress: Int?
    /// Whether the session was inactive when the current HUD press began.
    var wasInactiveAtHUDPress = false
    /// A clip starts, records or is being saved: the camera bubble's bar is not on screen.
    private var isClipBusy: Bool {
        switch recording {
        case .starting, .recording, .finishing: true
        default: false
        }
    }
    var mode: SessionFlow.Mode { flow.mode }
    /// A session is on screen, also while its report is being made.
    var isOpen: Bool { flow.session != nil }
    /// Why annotating is paused; empty while annotating and in the other modes.
    var pauses: Set<PauseReason> {
        guard let open = flow.session, open.activity == .annotating else {
            return []
        }
        return open.pauses
    }
    /// The session is inactive: see `SessionFlow.Open.isInactive`, its one record.
    var isInactive: Bool { flow.session?.isInactive ?? false }
    /// The clip of recording mode, or nil in any other mode.
    var recording: SessionFlow.Clip? { flow.clip }
    var isPickingWindow: Bool { flow.isPicking }
    /// Recording mode, also while choosing its next clip's source.
    var isRecordMode: Bool { flow.isRecordMode }
    /// Choosing a source by clicking on screen, with the source dropdown open.
    var isPickingOnScreen: Bool {
        flow.session?.activity == .picking(.onScreen)
    }
    /// While choosing, the source picker is open in place of the source dropdown, and clicks
    /// on screen choose nothing.
    var isSourcePickerOpen: Bool {
        flow.session?.activity == .picking(.picker)
    }
    /// Selecting a rectangular screen area with the dimmed cutout overlay.
    var isPickingArea: Bool {
        flow.session?.activity == .picking(.area)
    }
    /// A question in the pill, waiting for the user.
    var confirmation: SessionFlow.Question? { flow.session?.question }
    /// Annotation mode: annotating, with no pause and no canvas.
    var isAnnotating: Bool { flow.isAnnotating }
    /// Draw mode: the canvas is open.
    var isDrawing: Bool { flow.session?.isDrawing ?? false }
    /// Draw with no tool, after Esc: nothing draws, and the pointer goes through to
    /// the apps behind, except where the canvas has something to take.
    var isToolDown: Bool {
        isDrawing && drawing.isToolDown
    }
    /// Draw paused: the tools wait. What was drawn leaves the screen while the
    /// session is inactive.
    var isDrawingPaused: Bool { isDrawing && !pauses.isEmpty }
    /// Whether the overlay takes the pointer (hover, picks, clicks, the crosshair) and the
    /// keyboard: while annotating, and while choosing a window in any mode.
    var overlayTakesInput: Bool { flow.overlayTakesInput }
    /// The confirmation after Send, such as "Sent to Codex", while it shows.
    var sentConfirmation: String? {
        if case .sent = mode {
            return notices.sentText
        }
        return nil
    }

    @Published var session: SessionStore.Session? {
        didSet {
            syncChromeState()
        }
    }
    /// Whether the session holds the keyboard, and so takes Esc system-wide (`HotKeys`): from
    /// its start, after Esc or Done, and in every mode. Not after the user paused, which gives
    /// the keyboard to the app in front, nor while another app in front pauses the session.
    @Published var holdsKeyboard = false

    private func syncChromeState() {
        let isActive = !isInactive && !pauses.contains(.otherApp)
        FloatingPanel.isSessionActive = isActive
        let wantsKeyboard = session != nil && isActive
        if holdsKeyboard != wantsKeyboard {
            holdsKeyboard = wantsKeyboard
        }
    }
    @Published var drafts: [Draft] = [] {
        didSet {
            if let session, drafts.count != oldValue.count {
                store.updateNoteCount(drafts.count, for: session.id)
            }
            browser.anchors = Dictionary(uniqueKeysWithValues: drafts.compactMap { draft in draft.anchor.map { (draft.id, $0) } })
            tracker.notes = drafts
            saver.saveSoon()
        }
    }
    /// A saved session waiting to populate the exact session ID started for it.
    struct PendingRestore {
        let record: SessionRecord
        let keepsCreated: Bool
    }

    /// The saved session that the restore question offers.
    var restoreRecord: SessionRecord?
    /// Saved sessions waiting to populate their exact started session IDs.
    var pendingRestores: [String: PendingRestore] = [:]

    // MARK: - The HUD

    /// The icon of the agent app with this display name, for the HUD; nil when unknown.
    var clientIcon: (String) -> NSImage? = { _ in nil }
    /// The status of the remote machine with this name, for the HUD's machine icon.
    var machineDot: (String) -> NodeSetup.Dot = { _ in .grey }
    /// A screen's name as the system gives it; pictures of the HUD give a stand-in, so that
    /// they never show the name of the Mac that drew them.
    var screenName: (CGDirectDisplayID) -> String = SourcePickerModel.name(of:)
    /// The icon of the app with this process, as the source picker shows it; pictures of the
    /// HUD give a stand-in.
    var appIcon: (pid_t) -> NSImage? = { NSRunningApplication(processIdentifier: $0)?.icon }
    /// Active displays in Quartz points; tests may override to exercise multi-display persistence.
    var activeDisplays: () -> [DisplayBounds] = { DisplayBounds.active }
    /// Last observed display bounds, used to preserve display-local area position across rearrangements.
    var lastDisplays: [DisplayBounds] = []

    // MARK: - Parts

    /// What the session annotates and records, and the window it is limited to.
    let scope: SessionScope
    /// Where each note is on screen now, and whether it shows.
    let tracker: NoteTracker
    /// The element under the pointer.
    let hoverPicker: HoverPicker
    var hover: Picked? {
        get { hoverPicker.picked }
        set { hoverPicker.picked = newValue }
    }
    /// Draw mode: the canvas, and the notes that shapes become.
    let drawing: DrawingNotes
    /// Wireframe mode, on Draw's canvas: its tool, its window and the note of its components.
    let wireframe: WireframeMode
    /// The camera bubble of recording mode.
    let camera: CameraBubble
    /// The backgrounds that saved videos can sit on.
    let backgrounds: VideoBackgrounds
    /// Each clip's layout on its saved video, by the clip's video, once the preview changed it.
    @Published var layouts: [URL: ClipLayout] = [:]
    /// The clip of recording mode.
    lazy var clips: ClipRecorder = {
        let clips = ClipRecorder()
        clips.dispatch = { [weak self] event, data in
            self?.dispatch(event, with: data)
        }
        clips.keep = { [weak self] draft in
            self?.keepClip(draft)
        }
        clips.camera = self.camera
        return clips
    }()
    /// The source picker under the HUD while choosing.
    let sourcePicker = SourcePickerModel()
    /// Dimmed cutout overlay panels for selecting a rectangular screen region to record.
    lazy var areaSelection: AreaSelectionController = {
        let selection = AreaSelectionController()
        selection.onRecord = { [weak self] area in self?.recordSelectedArea(area) }
        selection.onAreaChanged = { [weak self] area in self?.areaSelectionChanged(area) }
        selection.onTogglePause = { [weak self] in self?.dispatch(.record) }
        selection.onStop = { [weak self] in self?.dispatch(.stop) }
        selection.onCancel = { [weak self] in self?.cancelAreaMode() }
        selection.onKey = { [weak self] event in self?.handleKey(event, in: .overlay(hoveredNote: nil)) ?? false }
        selection.matchesRecordShortcut = { [weak self] event in
            self?.shortcuts.inAppAction(keyCode: event.keyCode, modifiers: event.modifierFlags, isDrawing: false) == .pauseOrResume
        }
        selection.onRelinquishKey = { [weak self] in
            guard let self, self.isOpen, !self.commentBox.isOpen, self.previewCard.id == nil else {
                return
            }
            self.overlays.makeKey()
        }
        selection.isOverPanel = { [weak self] point in self?.isOverPanel(point) ?? false }
        selection.hintDisplayID = { [weak self] in self?.hud.display }
        return selection
    }()
    /// What the HUD says for a moment: a notice, the note after a pause, the confirmation after Send.
    let notices = Notices()
    /// The bar under the HUD that offers Tilde's browser for a page in another browser.
    let browserOffer = BrowserOffer()
    /// The preview's Save video and its toast.
    lazy var savedVideos = SavedVideos(notices: notices)
    /// Where sessions are saved while in progress and kept afterwards.
    let archive: SessionArchive
    let saver: SessionSaver
    var sender = ReportSender()
    /// Comments typed into the preview or the browser's notes panel, until typing pauses.
    let typedComments = TypedComments()
    /// A change to Draw's shapes saves them once changes pause.
    let drawSaveTime = Countdown()
    /// Draw's shapes with no comment yet, as the saved record has them.
    var liveDrawGroup: SessionRecord.Note?
    /// Changes when the live group is taken, so a read of the shapes that was under way then
    /// does not bring it back.
    var liveDrawToken = UUID()
    /// Keeps Draw's shapes as a note after Draw ends; Send and Esc wait for it.
    var keepingDraw: Task<Void, Never>? {
        didSet {
            if (keepingDraw != nil) != (oldValue != nil) {
                objectWillChange.send()
            }
        }
    }
    /// Identifies the latest `keepingDraw` task so an older save never hides the canvas early.
    var keepingDrawToken = UUID()
    /// Increments on Clear All and Restore so an in-flight drawing capture never appends stale notes.
    var draftsEpoch = 0
    /// Recovery backup of the outgoing Draw group while `keepingDraw` finishes capturing its images.
    var pendingDrawBackup: SessionRecord.Note?
    /// Recovery backup of the outgoing Draw group while `movingDraw` finishes capturing on display switch.
    var movingDrawBackup: SessionRecord.Note?
    var editWireframeTask: Task<Void, Never>?
    /// A saved drawing note waiting to restore once an active clip finishes switching to Draw.
    var pendingEditDraft: Draft.ID?
    /// Draw's canvas is on its way to the pointer's screen; Send and Quit wait for it.
    var movingDraw: Task<Void, Never>? {
        didSet {
            if (movingDraw != nil) != (oldValue != nil) {
                objectWillChange.send()
            }
        }
    }
    /// Identifies the latest `movingDraw` task so Clear All / Restore cannot be clobbered.
    var movingDrawToken = UUID()
    /// Draw's shapes that ↩ has not finished, as the canvas counted them at the last Esc.
    var countedShapes = 0
    /// The note that the delete question asks about.
    var deleteAsked: Draft.ID?
    /// The id that the open comment has in the saved record, until it is a note.
    var composerNoteID = UUID()
    /// The double tap, the hold key and the answers to a question.
    let keyMonitors: KeyMonitors
    let picker: ElementPicker

    // The session's windows show the session: a part that has one makes it with the
    // controller, the first time it shows.
    /// The comment box next to a new note, while `flow` has it open.
    lazy var commentBox = CommentBox { [unowned self] in CommentPanel(controller: self) }
    /// The preview card on a note, while `flow` has it open.
    lazy var previewCard = PreviewCard { [unowned self] in PreviewPanel(controller: self, defaults: defaults) }
    /// Where the HUD is: floating, or in the toolbar of Tilde's browser.
    lazy var hud = HUDPlacement(browser: browser) { [unowned self] in HUDPanel(controller: self) }
    /// What is new in this release: the offer under the HUD and its tour.
    lazy var onboarding = HUDOnboarding(controller: self, defaults: defaults)
    private enum DeactivationGuard {
        case idle
        case armed(observer: NSObjectProtocol, timeout: Countdown)
    }

    nonisolated(unsafe) private var deactivationGuard = DeactivationGuard.idle
    private var keepsActiveThroughDeactivation: Bool {
        if case .armed = deactivationGuard { return true }
        return false
    }
    lazy var overlays = OverlayStack(browser: browser) { [unowned self] frame, level, isWindowSized in
        OverlayWindow(frame: frame, level: level, isWindowSized: isWindowSized, controller: self)
    }

    let store: SessionStore
    let browser: BrowserController
    let shortcuts: ShortcutStore
    /// Keeps how the user last chose a window, the mode that was on last and the preview's
    /// size across launches.
    let defaults: UserDefaults
    let log = Logger(subsystem: "dev.tilde.app", category: "annotate")
    private var subscription: AnyCancellable?
    /// The app that was in front when an agent's session opened Tilde's browser. The session
    /// ends with the browser closed and this app in front again, so the user is back in the chat.
    var returnApp: NSRunningApplication?
    nonisolated(unsafe) private var spaceObserver: NSObjectProtocol?
    nonisolated(unsafe) private var screenObserver: NSObjectProtocol?
    /// The next session that starts from Tilde is limited to the browser window.
    var scopesNextLocalSessionToBrowser = false
    /// Draw or Wireframe was on in the session on screen.
    var usedCanvas = false
    /// Held while a session is on screen; see `stayAwake()`.
    var activity: NSObjectProtocol?
    /// How many sessions in a row ended with no use of Draw or Wireframe.
    var sessionsWithoutCanvas: Int {
        defaults.integer(forKey: "SessionsWithoutCanvas")
    }
    /// Whether a session loads the canvas when it starts, so that the first drawing does not
    /// wait for its page. The page costs a few hundred megabytes for as long as it stays, so
    /// a user whose last 5 sessions had no drawing gets it only when Draw or Wireframe starts.
    var loadsCanvasAhead: Bool {
        defaults.object(forKey: "SessionsWithoutCanvas") != nil && sessionsWithoutCanvas == 0
    }

    init(store: SessionStore, browser: BrowserController, archive: SessionArchive, defaults: UserDefaults) {
        self.store = store
        self.browser = browser
        self.archive = archive
        saver = SessionSaver(archive: archive)
        self.defaults = defaults
        shortcuts = ShortcutStore(defaults: defaults)
        keyMonitors = KeyMonitors(shortcuts: shortcuts)
        picker = ElementPicker(browser: browser)
        hoverPicker = HoverPicker(picker: picker)
        scope = SessionScope(picker: picker, browser: browser)
        drawing = DrawingNotes(picker: picker)
        wireframe = WireframeMode(canvas: drawing.panel, picker: picker, browser: browser)
        camera = CameraBubble(defaults: defaults)
        backgrounds = VideoBackgrounds(defaults: defaults)
        tracker = NoteTracker(windows: picker.windows, browser: browser)
        flow.choosesInPicker = defaults.bool(forKey: "ChoosesInPicker")

        subscription = store.$sessions
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.syncWithStore() }
        browser.controller = self
        joinParts()
        spaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.activeSpaceChanged() }
        }
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.screensChanged() }
        }
        // Now, before a first session saves its mode: by that the onboarding knows a new install.
        _ = onboarding
    }

    deinit {
        keyboardObservers.forEach(NotificationCenter.default.removeObserver)
        if let spaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(spaceObserver)
        }
        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        if case .armed(let observer, _) = deactivationGuard {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    /// A window of Tilde that closes as it starts a session, such as the setup checklist,
    /// hands the app's front place to another app. The session stays active through that
    /// one change, as a session that starts by the shortcut from another app is active.
    func keepActiveThroughNextDeactivation() {
        clearKeepActiveThroughDeactivation()
        guard NSApp?.isActive == true else {
            return
        }
        let observer = NotificationCenter.default.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
            // After the read of this same change, which is one turn later.
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.clearKeepActiveThroughDeactivation()
                }
            }
        }
        let timeout = Countdown()
        timeout.start(1) { [weak self] in
            self?.clearKeepActiveThroughDeactivation()
        }
        deactivationGuard = .armed(observer: observer, timeout: timeout)
    }

    private func clearKeepActiveThroughDeactivation() {
        if case .armed(let observer, let timeout) = deactivationGuard {
            NotificationCenter.default.removeObserver(observer)
            timeout.cancel()
        }
        deactivationGuard = .idle
    }

    /// Tells the flow when no window of Tilde has the keyboard and another app is in front.
    private func readKeyboardLeft() {
        guard isOpen, !isInactive, NSApp.keyWindow == nil, !NSApp.isActive, !FloatingPanel.isHandingBack, !keepsActiveThroughDeactivation else {
            return
        }
        dispatch(.keyboardLeft)
    }

    /// Gives each part what it asks of the session, and takes what it reports.
    private func joinParts() {
        // A click in another app takes the keyboard from Tilde's key panel: the session is
        // inactive then. Read a turn later: a window that resigns is still the key window
        // while its notice is sent, and another of Tilde's may take the keyboard from it.
        for name in [NSWindow.didResignKeyNotification, NSApplication.didResignActiveNotification] {
            keyboardObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self?.readKeyboardLeft()
                    }
                }
            })
        }
        FloatingPanel.onHandBackEnd = { [weak self] in self?.readKeyboardLeft() }
        FloatingPanel.staysInFront = { [weak self] in self?.hud.isInBrowser == true }
        camera.screen = { [weak self] in self?.hud.screen }
        saver.snapshot = { [weak self] in self?.snapshot }
        notices.onSentShown = { [weak self] operation in self?.dispatch(.sentShown(operation)) }
        typedComments.onPause = { [weak self] in self?.saveTypedComments() }
        // Nothing moves or is saved under a comment that is being written.
        commentBox.onChange = { [weak self] isOpen in
            self?.tracker.isHeld = isOpen
            self?.saver.isHeld = isOpen
            if isOpen {
                self?.composerNoteID = UUID()
            }
            self?.saver.saveSoon()
        }
        // The comment being written is saved as it is typed.
        commentBox.draft.onChange = { [weak self] in self?.saver.saveSoon() }

        scope.onChange = { [weak self] in self?.sourceChanged() }
        scope.onCheck = { [weak self] delta in self?.scopeChecked(movedBy: delta) }
        scope.onGone = { [weak self] in self?.scopeEnded() }
        scope.onFrontApp = { [weak self] pid in self?.frontmostAppChanged(to: pid) }
        scope.canChange = { [weak self] in self?.flow.canPick == true && self?.isPickingWindow == false }
        // The window never came on screen: the session covers everything.
        scope.onBrowserMissing = { [weak self] in self?.placeHUD() }

        // Also when the stack is the same: the browser's page notes can have come or gone.
        picker.windows.onRead = { [weak self] isChanged in
            self?.tracker.refreshCovers()
            self?.scope.windowsRead()
            self?.wireframe.windowsRead()
            if isChanged {
                self?.tracker.somethingChanged()
            }
        }
        picker.windows.onInput = { [weak self] in self?.tracker.somethingChanged() }

        hoverPicker.scope = { [weak self] in self?.scope.window }
        hoverPicker.shows = { [weak self] in
            guard let self else {
                return false
            }
            return !commentBox.isOpen && !isPickingWindow
        }
        hoverPicker.onScrollEnded = { [weak self] in self?.refreshHover() }

        keyMonitors.onDoubleTap = { [weak self] key in self?.doubleTapped(key) }
        keyMonitors.onHold = { [weak self] output in self?.holdChanged(output) }
        keyMonitors.onQuestionKey = { [weak self] keyCode, modifiers, window in
            self?.handleConfirmationKey(keyCode, modifiers: modifiers, in: window) == true
        }

        drawing.scope = { [weak self] in self?.scope.window }
        wireframe.scope = { [weak self] in self?.scope.window }
        wireframe.onShownNote = { [weak self] in self?.tracker.onCanvas = $0 }
        let canvas = drawing.panel
        canvas.isOnLabel = { [weak self] point in self?.tracker.label(at: point) != nil }
        // Only Tilde windows below the canvas (Settings, Setup, camera, toasts) need pass-through;
        // .screenSaver panels (HUD, comment, preview, tour) already receive events above the canvas.
        canvas.isOverTildeWindow = { [weak self] point in self?.picker.windows.isOverTildeWindow(point) == true }
        canvas.onEscape = { [weak self] in self?.escapePressed() }
        canvas.onEdited = { [weak self] in self?.updateEditedDrawing() }
        canvas.onCanvasChanged = { [weak self] in
            self?.drawChanged()
        }
        canvas.onWireframesChanged = { [weak self] hasWireframes in
            guard let self else {
                return
            }
            if hasWireframes, wireframe.shownNote != nil {
                wireframe.hasLoadedShownNote = true
            }
            if !hasWireframes, wireframe.trackedWindow != nil, wireframe.shownNote == nil {
                wireframe.resetWindow()
            }
        }
        canvas.onGroupChanged = { [weak self] in
            guard let self else {
                return
            }
            if wireframe.shownNote != nil, drawing.panel.hasGroup || drawing.panel.hasWireframes {
                wireframe.hasLoadedShownNote = true
            }
            objectWillChange.send()
        }
        canvas.onAddComment = { [weak self] in _ = self?.endDrawingGroup() }
        canvas.onComponentComment = { [weak self] target in self?.openComponentComment(target) }
        canvas.onClickAway = { [weak self] in
            self?.dispatch(.clickAway)
            // The click gave the canvas the keyboard; a question in the comment box needs it.
            if self?.commentBox.isOpen == true {
                self?.commentBox.focus()
            }
        }
        canvas.onPointer = { [weak self] in self?.canvasPointerMoved(to: $0) }
        canvas.onPress = { [weak self] in self?.canvasPressed(at: $0) ?? false }
        canvas.onKey = { [weak self] in self?.handleKey($0, in: .canvas) ?? false }
        canvas.isCommentOpen = { [weak self] in self?.commentBox.isOpen == true }
    }

    // MARK: - The flow

    /// What the flow's rules read of the notes and the comment being written, as they are now.
    var facts: SessionFlow.Facts {
        let pendingDraws = (keepingDraw != nil ? 1 : 0) + (movingDraw != nil ? 1 : 0)
        var facts = SessionFlow.Facts(notes: drafts.count + pendingDraws)
        facts.commentHasText = commentBox.hasText
        facts.commentIsOnDrawing = commentBox.pending?.drawingIDs.isEmpty == false || commentBox.wireframeComponent != nil
        facts.toolIsDown = isToolDown
        let hasWireframes = isDrawing && drawing.panel.hasWireframes
        facts.hasWireframes = hasWireframes
        facts.shapes = isDrawing && !hasWireframes && drawing.panel.hasGroup ? max(1, countedShapes) : 0
        facts.hasKeyboard = NSApp?.keyWindow != nil
        facts.inBrowser = hud.isInBrowser
        return facts
    }

    /// Whether the event would do anything now; a control that sends it is enabled only then.
    func accepts(_ event: SessionFlow.Event) -> Bool {
        flow.accepts(event, facts)
    }

    /// Send and ⌘↩ have something to send, and nothing is starting or finishing.
    var canSend: Bool {
        flow.canSend(facts)
    }

    /// Notes change only when the flow takes it: not under a question, while choosing or while
    /// the report is made.
    var canEditNotes: Bool {
        accepts(.editNote)
    }

    /// The one way the session's mode changes: the flow decides from the facts as they are
    /// now, then its effects run. `with` gives the data of the effects that need it, as what
    /// to do for them, such as showing the comment box that the caller built; one the flow
    /// does not return is dropped.
    func dispatch(_ event: SessionFlow.Event, with data: [SessionFlow.Effect: () -> Void] = [:]) {
        guard !isDispatching else {
            pendingDispatches.append((event, data))
            return
        }
        // A comment typed in the preview is saved before the event transitions the flow to a
        // question or a mode where notes cannot be edited.
        if event != .editNote {
            saveTypedComments()
        }
        isDispatching = true
        defer {
            isDispatching = false
        }
        runDispatch(event, with: data)
        while !pendingDispatches.isEmpty {
            let next = pendingDispatches.removeFirst()
            runDispatch(next.0, with: next.1)
        }
    }

    private func runDispatch(_ event: SessionFlow.Event, with data: [SessionFlow.Effect: () -> Void]) {
        dispatchCount += 1
        var next = flow
        let wasDeleteConfirmation = flow.session?.question == .deleteNote
        let effects = next.handle(event, facts)
        let questionChanged = next.session?.question != flow.session?.question
        if next.choosesInPicker != flow.choosesInPicker {
            defaults.set(next.choosesInPicker, forKey: "ChoosesInPicker")
        }
        if let startMode = next.startMode, startMode != flow.startMode {
            defaults.set(startMode.rawValue, forKey: "LastMode")
        }
        if next.mode != flow.mode {
            flowGeneration += 1
        }
        flow = next
        if flow.session?.isDrawing == true {
            usedCanvas = true
        }
        if questionChanged {
            keyMonitors.watchQuestion(confirmation != nil)
        }
        for effect in effects {
            if let withData = data[effect] {
                withData()
            } else {
                run(effect)
            }
        }
        // Clear confirmation payloads only AFTER effects consume them, and never let a
        // nested `.editNote` (from `saveTypedComments`) wipe a pending `askToDelete`.
        if (wasDeleteConfirmation || event == .requestDeleteNote) && confirmation != .deleteNote {
            deleteAsked = nil
        }
        if confirmation != .restore {
            restoreRecord = nil
        }
        if !isDrawing {
            if case .finishing(_, then: .switchTo(.draw)) = recording {
                // Keep `pendingEditDraft` until the clip finishes switching to Draw.
            } else {
                pendingEditDraft = nil
            }
        }
        syncChromeState()
        syncAreaOverlay()
    }

    private func run(_ effect: SessionFlow.Effect) {
        switch effect {
        // Their data comes with the event that returns them.
        case .showComment, .showPreview, .applySource, .finishSend, .adoptClip, .keepClip, .dropClip, .showPushFailure,
             .askRestore, .deleteNote, .editNote:
            assertionFailure("\(effect) came without the data of its event")
        case .applyPause: applyPause()
        case .closeComposer: discardComposer()
        case .saveComment: saveComment()
        case .closePreview: hidePreview()
        case .toggleList: toggleList()
        case .showCanvas: showCanvas()
        case .putToolDown:
            drawing.putToolDown()
            updateOverlayInput()
        // The canvas's last change; never a saved note.
        case .discardShapes:
            discardDrawnShapes()
        case .undoShape:
            drawing.panel.undoCanvas()
        case .redoShape:
            drawing.panel.redoCanvas()
        case .openShapeComment:
            let sessionID = session?.id
            let epoch = draftsEpoch
            let previousDraw = keepingDraw
            let token = UUID()
            keepingDrawToken = token
            keepingDraw = Task {
                await previousDraw?.value
                if session?.id == sessionID, draftsEpoch == epoch, keepingDrawToken == token, isDrawing {
                    await addDrawingNote()
                }
                if keepingDrawToken == token {
                    keepingDraw = nil
                }
            }
        case .keepDrawing:
            drawing.panel.endEditing()
            drawing.panel.stopDrawing()
            hover = nil
            if !commentBox.isOpen {
                // Shapes and wireframe components with no comment yet stay as a note.
                let hasShapes = drawing.panel.hasGroup || drawing.panel.hasWireframes
                let replaces = wireframe.shownNote
                let hadLoadedReplaces = wireframe.hasLoadedShownNote && !drawing.panel.hasPendingRestore
                let targetWindow = wireframe.trackedWindow
                wireframe.shownNote = nil
                wireframe.hasLoadedShownNote = false
                drawing.panel.cancelPendingRestore()
                wireframe.resetWindow()
                // Clear live Draw recovery state synchronously so a fast re-entry into Draw
                // cannot have its own recovery state wiped by this outgoing task, while keeping
                // the outgoing backup until the capture finishes so Quit never loses it.
                drawSaveTime.cancel()
                let outgoingBackup = liveDrawGroup
                liveDrawGroup = nil
                liveDrawToken = UUID()
                // If Done ran while a restored edit was still loading/in-flight on WKWebView,
                // discard any shapes that land on the canvas without touching the saved note.
                if !hasShapes, replaces != nil, !hadLoadedReplaces {
                    drawing.panel.discardNewShapes()
                }
                // For a loaded edit with an active canvas, always flush `takeNewShapes` (which
                // commits any open Draw text editor) before concluding the canvas is empty.
                let shouldCheckEmptyLoadedEdit = !hasShapes && replaces != nil && hadLoadedReplaces
                if shouldCheckEmptyLoadedEdit, !drawing.panel.hasActiveCanvas, let replaces,
                   drafts.contains(where: { $0.id == replaces })
                {
                    removeDraft(replaces)
                }
                let shouldTake = hasShapes || (shouldCheckEmptyLoadedEdit && drawing.panel.hasActiveCanvas)
                if shouldTake || keepingDraw != nil {
                    if let outgoingBackup {
                        pendingDrawBackup = outgoingBackup
                    }
                    let sessionID = session?.id
                    let epoch = draftsEpoch
                    var takenStream: AsyncStream<DrawingPanel.Drawing?>?
                    if shouldTake {
                        let (stream, continuation) = AsyncStream.makeStream(of: DrawingPanel.Drawing?.self)
                        takenStream = stream
                        // Synchronously take and hold the ending Draw session's shapes so a fast
                        // re-entry into Draw cannot lose its own new shapes to this task.
                        drawing.panel.takeNewShapes { drawn in
                            continuation.yield(drawn)
                            continuation.finish()
                        }
                    }
                    let previousDraw = keepingDraw
                    let token = UUID()
                    keepingDrawToken = token
                    keepingDraw = Task {
                        await previousDraw?.value
                        if let takenStream {
                            var iterator = takenStream.makeAsyncIterator()
                            if let taken = await iterator.next() ?? nil, !taken.ids.isEmpty {
                                if session?.id == sessionID, draftsEpoch == epoch {
                                    if keepingDrawToken == token {
                                        pendingDrawBackup = recoveryBackup(for: taken, id: outgoingBackup?.id ?? replaces ?? UUID())
                                    }
                                    await keepDrawingDraft(
                                        of: taken, replacing: replaces, on: targetWindow, expectedEpoch: epoch
                                    ) { [self] in
                                        if keepingDrawToken == token {
                                            pendingDrawBackup = nil
                                        }
                                    }
                                } else {
                                    drawing.panel.remove(taken.ids)
                                }
                            } else if let replaces, hadLoadedReplaces, session?.id == sessionID, draftsEpoch == epoch,
                                      drafts.contains(where: { $0.id == replaces })
                            {
                                removeDraft(replaces)
                            }
                        }
                        if keepingDrawToken == token {
                            pendingDrawBackup = nil
                            keepingDraw = nil
                            if !isDrawing {
                                wireframe.reset()
                                drawing.panel.hide()
                            }
                        }
                    }
                } else {
                    pendingDrawBackup = nil
                    wireframe.reset()
                    drawing.panel.hide()
                }
            }
            // The canvas has had the keyboard: Esc and ⌘↩ belong to the overlay again.
            makeOverlayKey()
        case .keepKeyboard:
            // The next Esc must reach Tilde; a click in another app gives that app the keyboard.
            // A comment that is open, as after Done in Wireframe, keeps the keyboard.
            if !hud.isInBrowser, !commentBox.isOpen {
                overlays.makeKey()
            }
        case .giveKeyboardBack:
            // In Tilde's browser the page takes the keyboard from the overlay: the browser
            // stays in front, and no other app comes forward.
            if hud.isInBrowser, !isInactive, let window = browser.window {
                window.makeKey()
            } else {
                otherApp.giveKeyboard()
            }
        case .comeForward: takeKeyboard()
        case .takeKeyboard: makeOverlayKey()
        case .showEscapeNotice: notices.showPause(.escape)
        case .showOtherAppNotice: notices.showPause(.otherApp)
        case .clearNotice: notices.clearPause()
        case .endSession: end()
        case .cancelSession: cancelSession()
        case .clearDrafts:
            draftsEpoch += 1
            drawSaveTime.cancel()
            liveDrawGroup = nil
            liveDrawToken = UUID()
            keepingDrawToken = UUID()
            keepingDraw = nil
            movingDrawToken = UUID()
            movingDraw = nil
            pendingDrawBackup = nil
            movingDrawBackup = nil
            pendingEditDraft = nil
            let hadShownNote = wireframe.shownNote != nil
            wireframe.shownNote = nil
            wireframe.hasLoadedShownNote = false
            drawing.panel.cancelPendingRestore()
            if hadShownNote {
                drawing.panel.discardNewShapes()
            }
            drafts.forEach(ClipRecorder.deleteVideo)
            drafts = []
        case .deleteAskedNote:
            if let id = deleteAsked {
                deleteAsked = nil
                // After this event: deleting is an event of its own.
                Task { deleteDraft(id) }
            }
        case .restoreDrafts:
            if let record = restoreRecord {
                replaceDrafts(with: record)
            }
        case .startLocalSession: startLocal()
        case .showHUD: hud.show()
        case .hideBrowser: browser.hide()
        case .showBrowser: browser.show(on: hud.screen)
        case .hideHUD: hud.hide()
        case .plainClicksOn:
            PlainClickTap.start(removing: keyMonitors.holdFlag)
        case .plainClicksOff:
            PlainClickTap.stop()
        case .enterRecording:
            hover = nil
            scope.enterRecording()
            let displays = activeDisplays()
            lastDisplays = displays
            if scope.source == nil, defaults.bool(forKey: ScreenArea.usesSavedKey),
               let saved = ScreenArea.load(from: defaults, displays: displays)
            {
                scope.set(.area(saved))
            }
            takeKeyboard()
        case .exitRecording:
            clips.discard()
            scope.exitRecording()
            frontmostAppChanged(to: NSWorkspace.shared.frontmostApplication?.processIdentifier)
        case .startClip: startClip()
        case .pauseClip: clips.pause()
        case .resumeClip: clips.resume()
        case .finishClip:
            if case .finishing(let operation, _) = recording {
                clips.finish(operation: operation)
            }
        case .showStartFailure: notices.show(.recordingFailed)
        case .showSaveFailure: notices.show(.recordingNotSaved)
        case .showSourceGone: notices.show(.recordingStopped)
        case .startPicking:
            hud.showsList = false
            hover = nil
            pickingChanged()
        case .stopPicking:
            hover = nil
            sourcePicker.stopLoading()
            pickingChanged()
        case .openPicker: openPicker()
        case .openBrowser: openBrowser(at: nil)
        case .closePicker:
            hover = nil
            sourcePicker.stopLoading()
        case .startAreaSelection:
            hover = nil
            sourcePicker.stopLoading()
            onboarding.did(.screenAreaPicked)
            syncAreaOverlay()
            placeHUD()
            areaSelection.makeKey()
        case .stopAreaSelection:
            syncAreaOverlay()
        case .startSend: startSend()
        case .showSendFailure: notices.show(.reportNotSaved)
        }
    }

    /// Esc, and the picker's "Select on screen" and "All apps".
    func escapePressed() {
        // In the picker, Esc first goes from an app's windows back to the apps.
        if isSourcePickerOpen, sourcePicker.openApp != nil {
            sourcePicker.openApp = nil
            return
        }
        if isPickingArea {
            cancelAreaMode()
            return
        }
        if recording == .ready, isAreaClipSource, confirmation == nil, !commentBox.isOpen, previewCard.id == nil {
            cancelAreaMode()
            return
        }
        // In Draw without wireframes, Esc depends on how many shapes ↩ has not finished.
        if isDrawing, !drawing.panel.hasWireframes, drawing.panel.hasGroup, confirmation == nil, !commentBox.isOpen {
            let sessionID = session?.id
            let generation = flowGeneration
            drawing.panel.newShapes { [weak self] drawn in
                guard let self, self.session?.id == sessionID, self.flowGeneration == generation, isDrawing else {
                    return
                }
                self.countedShapes = drawn.map { DrawingShapes.count(of: $0.shapes) } ?? 0
                self.dispatch(.escape)
            }
            return
        }
        dispatch(.escape)
    }

    /// A draft save, drawing capture, or image write waits for completion.
    var hasWaitingDraftSave: Bool {
        drawSaveTime.isPending || keepingDraw != nil || movingDraw != nil || saver.hasPendingImageSave
    }

    /// Before Tilde quits: flushes pending draft reads and awaits in-flight drawing and image saves.
    func saveWaitingDrafts(_ done: @escaping @MainActor () -> Void) {
        let hadDraftTimer = drawSaveTime.isPending
        let pendingDraws = [keepingDraw, movingDraw].compactMap { $0 }
        drawSaveTime.runNow()
        Task {
            await Self.waitUpTo(.seconds(2), for: pendingDraws)
            if hadDraftTimer {
                // Allow the canvas JS round-trip to queue its `saver.save()`.
                try? await Task.sleep(for: .milliseconds(250))
            }
            await saver.flushPendingImageSaves(timeout: .milliseconds(500))
            done()
        }
    }

    /// Waits for `tasks` to finish, resuming after `timeout` even if an underlying task is stuck.
    static func waitUpTo(_ timeout: Duration, for tasks: [Task<Void, Never>]) async {
        guard !tasks.isEmpty else {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let resumed = OSAllocatedUnfairLock(initialState: false)
            @Sendable func resumeOnce() {
                let shouldResume = resumed.withLock { already in
                    guard !already else {
                        return false
                    }
                    already = true
                    return true
                }
                if shouldResume {
                    continuation.resume()
                }
            }
            Task {
                for task in tasks {
                    await task.value
                }
                resumeOnce()
            }
            Task {
                try? await Task.sleep(for: timeout)
                resumeOnce()
            }
        }
    }

    /// ↩ in Draw: ends the group, or, when Tilde has not heard of it yet, as right after a
    /// release, asks the page for its comment once the release has settled. False outside Draw.
    func returnInDraw() -> Bool {
        guard isDrawing, !isDrawingPaused, !commentBox.isOpen else {
            return false
        }
        if !endDrawingGroup() {
            drawing.panel.endGroup()
        }
        return true
    }

    /// Ends Draw's group of shapes and opens its one comment. False when there is none to end.
    func endDrawingGroup() -> Bool {
        guard drawing.panel.hasGroup, accepts(.shapeFinished) else {
            return false
        }
        dispatch(.shapeFinished)
        return true
    }

    /// Opens the compact source dropdown for an onboarding tour without overwriting the user's
    /// saved `ChoosesInPicker` preference.
    func openSourceDropdownWithoutChangingPreference() {
        guard isSourcePickerOpen, accepts(.escape) else {
            return
        }
        let savedFlowPreference = flow.choosesInPicker
        let savedDefaultsValue = defaults.object(forKey: "ChoosesInPicker")
        dispatch(.escape)
        flow.choosesInPicker = savedFlowPreference
        if let savedDefaultsValue {
            defaults.set(savedDefaultsValue, forKey: "ChoosesInPicker")
        } else {
            defaults.removeObject(forKey: "ChoosesInPicker")
        }
    }

}

#if DEBUG
extension AnnotationController {
    /// Puts the controller in a given state without opening any window, for the contract's
    /// pictures and the behaviour tests. Debug builds only.
    func setStateForTesting(
        session: SessionStore.Session?,
        drafts: [Draft] = [],
        mode: SessionFlow.Mode = .open(SessionFlow.Open()),
        hover: Picked? = nil,
        pending: Pending? = nil,
        previewID: Draft.ID? = nil,
        source: RecordingSource? = nil,
        isHUDInBrowser: Bool = false,
        pauseNotice: PauseNotice? = nil,
        browserAccessoryURL: URL? = nil,
        restoreRecord: SessionRecord? = nil,
        sentText: String = "",
        notice: Notice? = nil,
        clipClock: (since: Date, before: TimeInterval) = (Date(), 0)
    ) {
        self.session = session
        self.drafts = drafts
        // How the user chooses a window is theirs, not the session's.
        let choosesInPicker = flow.choosesInPicker
        flow = SessionFlow(mode: mode)
        flow.choosesInPicker = choosesInPicker
        self.hover = hover
        commentBox.setStateForTesting(pending: pending)
        previewCard.setStateForTesting(id: previewID)
        scope.setStateForTesting(source: source)
        hud.setStateForTesting(isInBrowser: isHUDInBrowser)
        browserOffer.setStateForTesting(url: browserAccessoryURL)
        self.restoreRecord = restoreRecord
        notices.setStateForTesting(notice: notice, pause: pauseNotice, sentText: sentText)
        clips.clock = clipClock
    }
}
#endif
