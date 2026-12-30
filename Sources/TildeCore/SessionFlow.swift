import Foundation

/// What a session does next: a pure function of its mode, an event and the facts of the
/// session's data. The mode is the one source of truth for what the session on screen does;
/// the controller keeps it, runs the effects, and holds the data that goes with it (the notes,
/// the comment, the preview's note, the recorder). Every user action and every async result
/// goes through `handle(_:_:)`.
/// Tests/Contract/transitions pins this table.
public struct SessionFlow: Equatable, Sendable {
    public var mode: Mode = .open(Open())
    /// A click on the source button opens the picker at once, as the user last chose from it,
    /// instead of clicking on screen. The flow changes it; the controller keeps it across
    /// launches.
    public var choosesInPicker = false
    /// The last async operation started (a clip start or stop, a send, a confirmation); its
    /// result counts only while the mode still waits for that operation.
    public var lastOperation = 0

    /// What the rules read of the data that the controller owns. It gives them with each event.
    public struct Facts: Equatable, Sendable {
        /// The number of notes.
        public var notes = 0
        /// The comment being written has text, and is on a drawing.
        public var commentHasText = false
        public var commentIsOnDrawing = false
        /// Draw has no tool chosen.
        public var toolIsDown = false
        /// How many Draw shapes have not been finished by ↩ yet.
        public var shapes = 0
        /// The canvas currently holds wireframe components (Esc puts the tool down rather than discarding them).
        public var hasWireframes = false
        /// A window of Tilde has the keyboard. False while the session is active only after a
        /// click in another app: the start shortcut then brings Tilde forward.
        public var hasKeyboard = true
        /// The session is in Tilde's browser, whose window has the keyboard and takes Tilde's
        /// keys: no other app takes it, so the session never goes inactive there.
        public var inBrowser = false

        /// Unfinished shapes or wireframe components currently on Draw's canvas.
        public var hasCanvasWork: Bool {
            shapes > 0 || hasWireframes
        }

        public init(
            notes: Int = 0, commentHasText: Bool = false, commentIsOnDrawing: Bool = false,
            toolIsDown: Bool = false, hasWireframes: Bool = false
        ) {
            self.notes = notes
            self.commentHasText = commentHasText
            self.commentIsOnDrawing = commentIsOnDrawing
            self.toolIsDown = toolIsDown
            self.hasWireframes = hasWireframes
        }
    }

    public enum Mode: Equatable, Sendable {
        case idle
        /// A session on screen.
        case open(Open)
        /// Send was pressed: the report is being made; `returnTo` is the session if it fails.
        case sending(operation: Int, returnTo: Open)
        /// The confirmation after Send, until `sentShown` of the same operation.
        case sent(operation: Int)
    }

    /// A session on screen.
    public struct Open: Equatable, Sendable {
        public var activity = Activity.annotating
        /// Why annotating is paused; empty while annotating. Kept through recording mode and
        /// choosing a window, so the session comes back to the same pause.
        public var pauses: Set<PauseReason> = []
        /// The drawing canvas is open (Draw mode, including wireframe components).
        public var isDrawing = false
        public var panel: Panel?
        public var question: Question?
        /// The pause gave the keyboard to the app in front, so the start shortcut resumes it.
        /// Not after Esc, where the HUD keeps the keyboard and its keys choose the mode.
        public var resumesOnStart = false
        /// The session is inactive: another app has the keyboard, and Tilde takes none of its
        /// keys. Tilde gave it away, by the start shortcut or the pause command, or the user
        /// took it, by a click in another app or a change of app. The one record of that: the
        /// HUD greys, its controls and Tilde's panels stop, and Esc goes to the other app.
        /// Only while annotating is paused; the start shortcut or a click on the HUD ends it,
        /// and so does the session's app coming back in front.
        public var isInactive = false

        public init(
            activity: Activity = .annotating, pauses: Set<PauseReason> = [], isDrawing: Bool = false, panel: Panel? = nil,
            question: Question? = nil
        ) {
            self.activity = activity
            self.pauses = pauses
            self.isDrawing = isDrawing
            self.panel = panel
            self.question = question
        }

        /// A clip that a cancel would lose: recording, paused or being saved.
        public var holdsClip: Bool {
            switch activity {
            case .recording(.recording), .recording(.paused), .recording(.finishing): true
            default: false
            }
        }

        /// A clip not stopped yet, which leaving recording mode would throw away.
        public var clipInProgress: Bool {
            activity == .recording(.recording) || activity == .recording(.paused)
        }

        /// Whether the session's source can change now: not while a clip keeps its source.
        public var canPick: Bool {
            switch activity {
            case .annotating, .recording(.ready), .picking: true
            case .recording: false
            }
        }
    }

    public enum PickKind: String, Equatable, Sendable {
        case onScreen
        case picker
        case area
    }

    public enum Activity: Equatable, Sendable {
        case annotating
        case recording(Clip)
        /// Choosing what to record, in recording mode with no clip in progress; the session
        /// goes back there after the choice.
        case picking(PickKind)
    }

    /// The mode a new session starts in: the one that was on last. Recording mode needs a
    /// source, so it counts as no mode.
    public enum StartMode: String, Sendable {
        case annotating, draw
        case noMode = "none"

        /// The mode to start in: the saved one, and no mode until one is saved, so a first
        /// session takes no click that the user did not mean for it. A
        /// session in Tilde's browser starts with no mode, so the user can type an address
        /// and browse first.
        public init(saved: String?, inBrowser: Bool) {
            let normalized = saved == "wireframe" ? "draw" : saved
            let last = normalized.flatMap(StartMode.init(rawValue:)) ?? .noMode
            self = inBrowser ? .noMode : last
        }

        /// The event that turns the mode on in a session that began, which has no mode.
        public var event: Event? {
            switch self {
            case .annotating: .toggleAnnotating
            case .draw: .startDrawing
            case .noMode: nil
            }
        }
    }

    /// The clip of recording mode.
    public enum Clip: Equatable, Sendable {
        case ready
        case starting(operation: Int)
        case recording
        case paused
        /// Stop was pressed; the clip is being saved, then goes to the list, and the session
        /// does `then`.
        case finishing(operation: Int, then: AfterClip)
    }

    /// What the session does once a stopped clip is saved.
    public enum AfterClip: Equatable, Sendable {
        /// Stays in recording mode, ready for the next clip.
        case stay
        case send
        /// Leaves recording mode for the mode whose button was pressed while the clip recorded.
        case switchTo(OtherMode)
    }

    /// A mode that recording mode leaves for from the HUD's buttons and their keys.
    public enum OtherMode: String, Sendable {
        case annotating, draw
    }

    public enum PauseReason: String, Codable, Hashable, Comparable, Sendable {
        /// The pause button, the pause shortcut or Esc.
        case user
        /// Another app is in front of a session limited to one window; ends when the window's
        /// app (or Tilde) comes back to the front.
        case otherApp
        /// The hold key is down, so the mouse and keyboard work as usual.
        case hold

        public static func < (first: PauseReason, second: PauseReason) -> Bool {
            first.rawValue < second.rawValue
        }
    }

    /// A panel over the session.
    public enum Panel: String, Codable, Sendable {
        case comment
        case preview
    }

    /// A question in the pill, before something is lost.
    public enum Question: String, Codable, Sendable {
        case clearAll
        case cancelSession
        /// Throw away the comment being written; asked on the comment box.
        case discardComment
        /// Leave recording mode and throw away the clip that is not stopped.
        case discardRecording
        /// Replace the notes on screen with a saved session's.
        case restore
        /// Delete the note shown in the preview; asked by its Delete button and keys.
        case deleteNote
        /// Throw away Draw's shapes that ↩ has not finished, when there is more than one; asked by Esc.
        case discardShapes
    }

    public enum Event: Equatable, Sendable {
        case begin
        /// The session ended elsewhere, such as the agent cancelling it.
        case ended
        case escape, togglePause, resume, startShortcut, requestClearAll, requestCancel, confirm, dismissConfirmation
        /// The preview's Delete button, Delete or Backspace: asks before the note goes.
        case requestDeleteNote
        /// The Annotate button and its key: annotation mode on, from any other mode, or off.
        case toggleAnnotating
        /// History's or the menu's Restore, and the menu's Open Browser, while a session is on screen.
        case restore, openBrowser
        /// A note deleted, or its comment changed, from the list, the preview or the browser.
        case deleteNote, editNote
        case holdBegan, holdEnded, otherAppInFront, scopeAppInFront
        /// No window of Tilde has the keyboard any more: a click in another app took it.
        case keyboardLeft
        /// A press on the inactive HUD: the session is active, with its mode paused as it is,
        /// so that the button under the press then acts as on an active HUD.
        case activate
        case openComment, clickAway, submitComment, openPreview, closePreview, toggleList
        /// `finishDrawing` is Done in Draw mode.
        case startDrawing, finishDrawing, undoDrawing, redoDrawing, shapeFinished
        case toggleRecordingMode, record, stop
        case clipStarted(Int), clipStartFailed(Int), clipFinished(Int), clipFailed(Int)
        /// The recorded window, screen or phone stopped sending frames.
        case captureStopped
        /// The window that the session is limited to closed.
        case windowClosed
        /// A click on the recording bar's source button, and the menu's Record a Specific Window:
        /// choosing what to record starts, or ends with no change. Then "Use window picker" or
        /// "Select screen area" in the source dropdown.
        case pickSource, openSourceDropdown, openPicker, selectArea
        /// A window, a screen, an area or a phone was chosen to record; `chooseAndRecord`
        /// applies a selected screen area and starts recording right away.
        case choose, chooseAndRecord
        case send, sendFinished(Int), sendFailed(Int), sentShown(Int), pushFailed
    }

    public enum Effect: String, Codable, Sendable {
        case applyPause, closeComposer, saveComment, showComment, showPreview, closePreview, toggleList
        case showCanvas, keepDrawing, undoShape, redoShape, openShapeComment
        /// No tool draws in Draw mode.
        case putToolDown
        /// Draw's shapes that ↩ has not finished leave the canvas.
        case discardShapes
        case keepKeyboard, giveKeyboardBack, takeKeyboard
        /// Tilde comes in front of the other apps with the keyboard.
        case comeForward
        case showEscapeNotice, showOtherAppNotice, clearNotice
        /// Tilde's browser leaves the screen while its session is inactive, and comes back.
        case hideBrowser, showBrowser
        case endSession, cancelSession, clearDrafts, restoreDrafts, startLocalSession, showHUD
        /// Delete the note that the delete question asked about.
        case deleteAskedNote
        /// Keep the saved session that the restore question asks about.
        case askRestore
        case deleteNote, editNote
        case plainClicksOn, plainClicksOff
        /// Into recording mode, and out of it, throwing away a clip in progress.
        case enterRecording, exitRecording
        case startClip, pauseClip, resumeClip, finishClip
        /// A started clip records on, and a stopped one goes to the list; a result nobody waits
        /// for any more throws its recorder or file away.
        case adoptClip, keepClip, dropClip
        case showStartFailure, showSaveFailure, showSourceGone
        case startPicking, stopPicking, openPicker, closePicker, startAreaSelection, stopAreaSelection, applySource, openBrowser
        case startSend, finishSend, showSendFailure, showPushFailure, hideHUD
    }

    // MARK: - Reading the mode

    /// The session on screen, also while it is sending.
    public var session: Open? {
        switch mode {
        case .open(let open), .sending(_, let open): open
        case .idle, .sent: nil
        }
    }

    /// Whether annotating takes the overlay's clicks: annotating with no pause, or choosing on
    /// screen / in the picker. Area selection uses its own overlay panels.
    public var overlayTakesInput: Bool {
        guard case .open(let open) = mode else {
            return false
        }
        switch open.activity {
        case .annotating: return open.pauses.isEmpty
        case .picking(.onScreen), .picking(.picker): return true
        case .picking(.area), .recording: return false
        }
    }

    /// Annotation mode: annotating, with no pause and no canvas; also while its report is made.
    public var isAnnotating: Bool {
        guard let open = session else {
            return false
        }
        return open.activity == .annotating && open.pauses.isEmpty && !open.isDrawing
    }

    /// The mode on screen, which the next session starts in; nil while there is none to keep:
    /// no session, a report being made, choosing a source, or a pause by the hold key or
    /// another app.
    public var startMode: StartMode? {
        guard case .open(let open) = mode else {
            return nil
        }
        if open.isDrawing {
            return .draw
        }
        switch open.activity {
        case .recording:
            return .noMode
        case .picking:
            return nil
        case .annotating:
            if open.pauses.isEmpty {
                return .annotating
            }
            return open.pauses.contains(.user) ? .noMode : nil
        }
    }

    public var clip: Clip? {
        if case .open(let open) = mode, case .recording(let clip) = open.activity {
            return clip
        }
        return nil
    }

    /// Recording mode, also while choosing the source of its next clip.
    public var isRecordMode: Bool {
        switch session?.activity {
        case .recording, .picking: true
        default: false
        }
    }

    public var isPicking: Bool {
        if case .open(let open) = mode, case .picking = open.activity {
            return true
        }
        return false
    }

    /// A clip that a cancel would lose: recording, paused or being saved.
    public var holdsClip: Bool {
        session?.holdsClip ?? false
    }

    /// Whether the session's source can change now: Tilde's browser can limit the session, a
    /// restore can open its page and recording mode can choose. The source of a clip in
    /// progress stays until Stop.
    public var canPick: Bool {
        guard case .open(let open) = mode else {
            return false
        }
        return open.canPick
    }

    /// Whether the event would do anything now: change the mode or have an effect. A control
    /// that sends it is enabled only then.
    public func accepts(_ event: Event, _ facts: Facts) -> Bool {
        var next = self
        let effects = next.handle(event, facts)
        return !effects.isEmpty || next != self
    }

    /// Send and ⌘↩ have something to send, and nothing is starting or finishing.
    public func canSend(_ facts: Facts) -> Bool {
        guard case .open(let open) = mode, !isPicking, open.question == nil else {
            return false
        }
        switch open.activity {
        case .recording(.starting), .recording(.finishing): return false
        default: return facts.notes > 0 || facts.hasCanvasWork || holdsClip || open.panel == .comment
        }
    }

    // MARK: - Rules

    /// Set by a rule that leaves the session on screen, for sending or for its end; `handle`
    /// takes it as the new mode.
    private var leaving: Mode?
    /// The facts of the event that `handle` works on, as the event changes them: a saved clip
    /// is a note. They are no part of the state: `handle` takes them away again.
    private var facts = Facts()

    public init(mode: Mode = .open(Open()), lastOperation: Int = 0) {
        self.mode = mode
        self.lastOperation = lastOperation
    }

    private mutating func nextOperation() -> Int {
        lastOperation += 1
        return lastOperation
    }

    public mutating func handle(_ event: Event, _ facts: Facts) -> [Effect] {
        self.facts = facts
        defer {
            self.facts = Facts()
        }
        switch mode {
        case .idle:
            return handleWithoutSession(event)
        case .sent(let operation):
            if event == .sentShown(operation) {
                mode = .idle
                return [.hideHUD]
            }
            return handleWithoutSession(event)
        case .sending(let operation, var returnTo):
            let effects = handleSending(event, operation: operation, returnTo: &returnTo)
            if case .sending = mode {
                mode = .sending(operation: operation, returnTo: returnTo)
            }
            return effects
        case .open(var open):
            let effects: [Effect]
            if case .picking(let kind) = open.activity {
                effects = handlePicking(event, kind: kind, &open)
            } else if open.question != nil, !Self.isAnswer(event) {
                // A question waits for its answer; nothing else acts under it.
                effects = []
            } else {
                effects = handleOpen(event, &open)
            }
            dropStaleQuestion(&open)
            if !open.pauses.contains(.user) {
                open.resumesOnStart = false
            }
            if open.activity != .annotating || open.pauses.isDisjoint(with: [.user, .otherApp]) {
                open.isInactive = false
            }
            mode = leaving ?? .open(open)
            leaving = nil
            return effects
        }
    }

    /// A session starts only when none is on screen.
    private mutating func handleWithoutSession(_ event: Event) -> [Effect] {
        switch event {
        case .begin:
            // Annotation mode never turns on by itself: a session starts with no mode, the
            // HUD on screen and the apps below taking clicks, until the user turns it on.
            mode = .open(Open(pauses: [.user]))
            return []
        case .startShortcut:
            return [.startLocalSession]
        case .pushFailed:
            mode = .sent(operation: nextOperation())
            return [.showPushFailure]
        case .clipStarted, .clipFinished:
            return [.dropClip]
        default:
            return []
        }
    }

    /// While the report is made, only its own results act, and the hold key and the session's
    /// end still count; notes do not change.
    private mutating func handleSending(_ event: Event, operation: Int, returnTo: inout Open) -> [Effect] {
        switch event {
        case .sendFinished(operation):
            mode = .sent(operation: nextOperation())
            return [.finishSend]
        case .sendFailed(operation):
            mode = .open(returnTo)
            return [.showSendFailure]
        case .holdEnded:
            return endHold(&returnTo)
        case .ended:
            mode = .idle
            return [.endSession]
        case .clipStarted, .clipFinished:
            return [.dropClip]
        default:
            return []
        }
    }

    /// The events a question takes: its answers, Esc, the session's end, and results and
    /// changes from outside that no one asked for, such as the hold key or a clip saved.
    private static func isAnswer(_ event: Event) -> Bool {
        switch event {
        case .confirm, .dismissConfirmation, .escape, .ended, .holdEnded, .otherAppInFront, .scopeAppInFront,
             .clipStarted, .clipStartFailed, .clipFinished, .clipFailed, .captureStopped, .windowClosed:
            return true
        default:
            return false
        }
    }

    private func hasCancelableWork(in open: Open) -> Bool {
        facts.notes > 0 || open.holdsClip || (open.isDrawing && facts.hasCanvasWork)
    }

    /// A question about something that is gone, such as a clip saved meanwhile, goes too.
    private func dropStaleQuestion(_ open: inout Open) {
        let isAboutSomething = switch open.question {
        case .discardRecording: open.clipInProgress
        case .discardComment: open.panel == .comment
        case .clearAll: facts.notes > 0
        case .cancelSession: hasCancelableWork(in: open)
        case .deleteNote: facts.notes > 0
        case .discardShapes: open.isDrawing && facts.shapes > 0 && !facts.hasWireframes
        case .restore, nil: true
        }
        if !isAboutSomething {
            open.question = nil
        }
    }

    /// While choosing, only the source button, Esc (or the picker's Back), the picker, area
    /// selection, a choice and the buttons of the modes act, and the front app and hold key keep
    /// the pause the session goes back to; nothing else does anything.
    private mutating func handlePicking(_ event: Event, kind: PickKind, _ open: inout Open) -> [Effect] {
        let back = Activity.recording(.ready)
        let stop: [Effect] = kind == .area ? [.stopAreaSelection, .stopPicking] : [.stopPicking]
        switch event {
        case .escape:
            // One level back at a time: the open picker returns to clicking on screen; on-screen
            // choosing and area selection cancel back to recording ready.
            switch kind {
            case .picker:
                open.activity = .picking(.onScreen)
                choosesInPicker = false
                return [.closePicker]
            case .onScreen:
                open.activity = back
                return [.stopPicking]
            case .area:
                open.activity = back
                return [.stopAreaSelection, .stopPicking]
            }
        case .pickSource:
            open.activity = back
            return stop
        case .openSourceDropdown:
            guard kind == .picker else {
                return []
            }
            open.activity = .picking(.onScreen)
            return [.closePicker]
        case .openPicker:
            guard kind != .picker else {
                return []
            }
            open.activity = .picking(.picker)
            choosesInPicker = true
            return (kind == .area ? [.stopAreaSelection] : []) + [.openPicker]
        case .selectArea:
            guard kind != .area else {
                return []
            }
            open.activity = .picking(.area)
            return (kind == .picker ? [.closePicker] : []) + [.startAreaSelection]
        case .toggleRecordingMode:
            // Choosing ends with no change, and the toggle goes back to annotating.
            open.activity = back
            return stop + handleOpen(.toggleRecordingMode, &open)
        case .toggleAnnotating, .startDrawing:
            // Choosing ends with no change, and recording mode leaves for that mode.
            var ready = open
            ready.activity = back
            let switched = handleOpen(event, &ready)
            guard !switched.isEmpty else {
                return []
            }
            open = ready
            return stop + switched
        case .choose:
            open.activity = back
            return [.applySource] + stop
        case .chooseAndRecord:
            guard kind == .area else {
                return []
            }
            open.activity = .recording(.starting(operation: nextOperation()))
            return [.applySource, .stopAreaSelection, .stopPicking, .startClip]
        case .holdEnded:
            return endHold(&open)
        case .scopeAppInFront:
            return endOtherAppPause(&open)
        case .ended:
            leaving = .idle
            return [.endSession]
        case .clipStarted, .clipFinished:
            return [.dropClip]
        default:
            return []
        }
    }

    private mutating func handleOpen(_ event: Event, _ open: inout Open) -> [Effect] {
        switch event {
        case .begin:
            return []
        case .ended:
            leaving = .idle
            return [.endSession]

        case .escape:
            return escape(&open)

        case .togglePause:
            return togglePause(&open)

        case .toggleAnnotating:
            return toggleAnnotating(&open)

        case .resume:
            guard open.activity == .annotating else {
                return []
            }
            return open.pauses.contains(.user) ? togglePause(&open) : endOtherAppPause(&open)

        case .startShortcut:
            // `resumesOnStart` alone: the pause command's pause in Tilde's browser, which keeps
            // the session active.
            let isAway = open.isInactive || open.resumesOnStart || !facts.hasKeyboard
            return isAway ? goActive(&open) : goInactive(&open)

        case .requestClearAll:
            guard facts.notes > 0 else {
                return []
            }
            if let ask = guardOpenComment(&open) {
                return ask
            }
            let closes = open.panel == .comment ? closePanel(&open) : []
            open.question = .clearAll
            return closes

        case .requestCancel:
            return requestCancel(&open)

        case .restore:
            // Into the session on screen, as for choosing a source; notes or drawings on screen ask first.
            guard open.canPick else {
                return []
            }
            if let ask = guardOpenComment(&open) {
                return ask
            }
            let hasWork = facts.notes > 0 || (open.isDrawing && facts.hasCanvasWork)
            let closes = finishDrawingAndPanel(&open)
            guard hasWork else {
                return closes + [.restoreDrafts]
            }
            open.question = .restore
            return closes + [.askRestore]

        case .openBrowser:
            // The browser limits the session to its window, as choosing it does.
            guard open.canPick else {
                return []
            }
            if let ask = guardOpenComment(&open) {
                return ask
            }
            open.isInactive = false
            return finishDrawingAndPanel(&open) + [.openBrowser]

        case .deleteNote:
            return facts.notes > 0 ? [.deleteNote] : []

        case .requestDeleteNote:
            // Only the preview asks it.
            guard facts.notes > 0, open.panel == .preview else {
                return []
            }
            open.question = .deleteNote
            return []

        case .editNote:
            return facts.notes > 0 ? [.editNote] : []

        case .confirm:
            return confirm(&open)

        case .dismissConfirmation:
            return dismiss(&open)

        case .holdBegan:
            // Not while typing a comment, where these keys are for the text, nor while wireframe
            // components are on screen, where ⌥ and a drag copies a component.
            guard open.activity == .annotating, open.panel == nil, open.pauses.isEmpty, !(open.isDrawing && facts.hasWireframes) else {
                return []
            }
            open.pauses.insert(.hold)
            return [.plainClicksOn, .applyPause]

        case .holdEnded:
            return endHold(&open)

        case .otherAppInFront:
            // Recording mode records whatever app is in front.
            guard open.activity == .annotating else {
                return []
            }
            return pauseForOtherApp(&open)

        case .scopeAppInFront:
            return endOtherAppPause(&open)

        case .activate:
            guard open.isInactive else {
                return []
            }
            open.isInactive = false
            let shows: [Effect] = facts.inBrowser ? [.showBrowser] : []
            return shows + (open.pauses.remove(.otherApp) != nil ? [.applyPause, .comeForward] : [.comeForward])

        case .keyboardLeft:
            // A mode that goes on has the keyboard back at once, as after the hold key.
            // Not in Tilde's browser, which keeps the keyboard in its window.
            if open.activity == .annotating, !open.pauses.contains(.hold), !facts.inBrowser {
                open.isInactive = true
            }
            return []

        case .openComment:
            guard open.panel != .comment else {
                return []
            }
            let closes: [Effect] = open.panel == .preview ? [.closePreview] : []
            open.panel = .comment
            return closes + [.showComment]

        case .clickAway:
            guard open.panel == .comment else {
                return []
            }
            // A shape is worth keeping without words; words are not thrown away unasked.
            if facts.commentIsOnDrawing, !facts.commentHasText {
                return submitComment(&open)
            }
            return leaveComment(&open)

        case .submitComment:
            return submitComment(&open)

        case .openPreview:
            guard open.panel != .comment else {
                return []
            }
            open.panel = .preview
            return [.showPreview]

        case .closePreview:
            return closePreview(&open)

        case .toggleList:
            return [.toggleList]

        case .startDrawing:
            if case .recording = open.activity {
                return leaveRecording(for: .draw, &open)
            }
            guard open.activity == .annotating, !open.isDrawing else {
                return []
            }
            return openCanvas(&open)

        case .shapeFinished:
            return open.isDrawing && open.panel != .comment ? [.openShapeComment] : []

        case .undoDrawing:
            return open.isDrawing ? [.undoShape] : []

        case .redoDrawing:
            return open.isDrawing ? [.redoShape] : []

        case .finishDrawing:
            return leaveDrawing(&open)

        case .toggleRecordingMode:
            if case .recording = open.activity {
                return leaveRecording(&open)
            }
            // Recording mode starts ready on the current source (display or chosen window).
            return enterRecording(&open)

        case .record:
            return record(&open)

        case .stop:
            guard open.clipInProgress else {
                return []
            }
            open.activity = .recording(.finishing(operation: nextOperation(), then: .stay))
            return [.finishClip]

        case .clipStarted(let operation):
            guard open.activity == .recording(.starting(operation: operation)) else {
                return [.dropClip]
            }
            open.activity = .recording(.recording)
            return [.adoptClip]

        case .clipStartFailed(let operation):
            guard open.activity == .recording(.starting(operation: operation)) else {
                return []
            }
            open.activity = .recording(.ready)
            return [.showStartFailure]

        case .captureStopped:
            return endClipOfLostSource(&open)

        case .windowClosed:
            // A clip of the window ends with it; annotating covers everything again, with no
            // mode on.
            let ended = endClipOfLostSource(&open)
            guard open.activity == .annotating, open.pauses.isEmpty, open.question == nil else {
                return ended
            }
            return ended + togglePause(&open)

        case .clipFinished(let operation):
            guard case .recording(.finishing(operation, let then)) = open.activity else {
                return [.dropClip]
            }
            open.activity = .recording(.ready)
            facts.notes += 1
            return [.keepClip] + afterClip(then, &open)

        case .clipFailed(let operation):
            guard case .recording(.finishing(operation, _)) = open.activity else {
                return []
            }
            open.activity = .recording(.ready)
            return [.showSaveFailure]

        case .pickSource:
            // Only recording mode chooses a source, before Record: notes keep their own window.
            guard open.activity == .recording(.ready) else {
                return []
            }
            if let ask = guardOpenComment(&open) {
                return ask
            }
            return finishDrawingAndPanel(&open) + startPicking(&open)

        case .openSourceDropdown:
            // Opens the compact source dropdown without mutating `choosesInPicker` (used by onboarding tours).
            guard open.activity == .recording(.ready) else {
                return []
            }
            if let ask = guardOpenComment(&open) {
                return ask
            }
            let closes = finishDrawingAndPanel(&open)
            open.activity = .picking(.onScreen)
            return closes + [.startPicking]

        case .openPicker, .selectArea, .choose, .chooseAndRecord:
            return []

        case .send:
            return send(&open)

        case .sendFinished, .sendFailed, .sentShown, .pushFailed:
            return []
        }
    }

    private mutating func escape(_ open: inout Open) -> [Effect] {
        if open.panel == .comment {
            if open.question == .discardComment {
                return keepWriting(&open)
            }
            // ↩ finished the shapes: they stay as a note, also with no words.
            if facts.commentIsOnDrawing, !facts.commentHasText {
                return submitComment(&open)
            }
            return leaveComment(&open)
        }
        if open.question != nil {
            return dismiss(&open)
        }
        if open.panel == .preview {
            return closePreview(&open)
        }
        // Esc cancels: first Draw's shapes that ↩ has not finished. One shape goes at once;
        // more are work to lose, so it asks first. Then it puts the tool down, so that nothing draws; with no tool it ends Draw, as Done does. Only the pause command pauses it.
        if open.isDrawing {
            guard open.pauses.isEmpty else {
                return []
            }
            if !facts.hasWireframes, facts.shapes > 0 {
                guard facts.shapes > 1 else {
                    return [.discardShapes]
                }
                open.question = .discardShapes
                return [.clearNotice]
            }
            guard facts.toolIsDown else {
                return [.putToolDown]
            }
            return leaveDrawing(&open)
        }
        if case .recording = open.activity {
            return leaveRecording(&open)
        }
        if open.pauses.isEmpty {
            open.pauses.insert(.user)
            return [.applyPause, .showEscapeNotice, .keepKeyboard]
        }
        return requestCancel(&open)
    }

    private func requestCancel(_ open: inout Open) -> [Effect] {
        if let ask = guardOpenComment(&open) {
            return ask
        }
        let closes = open.panel == .comment ? closePanel(&open) : []
        guard hasCancelableWork(in: open) else {
            return closes + [.clearNotice, .cancelSession]
        }
        open.question = .cancelSession
        return closes + [.clearNotice]
    }

    private func dismiss(_ open: inout Open) -> [Effect] {
        if open.question == .discardComment {
            return keepWriting(&open)
        }
        open.question = nil
        return []
    }

    /// The pause command, the same from the HUD, the menu and the shortcut: annotating pauses
    /// and resumes; recording mode pauses and resumes the clip.
    private func togglePause(_ open: inout Open) -> [Effect] {
        switch open.activity {
        case .recording(.recording):
            open.activity = .recording(.paused)
            return [.pauseClip]
        case .recording(.paused):
            open.activity = .recording(.recording)
            return [.resumeClip]
        case .recording, .picking:
            return []
        case .annotating:
            break
        }
        // A pause keeps Draw; its canvas leaves the screen while the session is inactive.
        if open.pauses.contains(.user) {
            let shows: [Effect] = open.isInactive && facts.inBrowser ? [.showBrowser] : []
            // Annotate pressed on purpose resumes, whatever app was last in front.
            open.pauses.remove(.user)
            open.pauses.remove(.otherApp)
            return shows + [.applyPause, .takeKeyboard]
        }
        open.pauses.insert(.user)
        open.resumesOnStart = true
        // In Tilde's browser the session stays active: the browser has the keyboard.
        open.isInactive = !facts.inBrowser
        return [.applyPause, .giveKeyboardBack, .takeKeyboard]
    }

    /// The start shortcut while Tilde has the keyboard: the session goes inactive. The mode on
    /// screen pauses, as the pause command does, and the app behind takes the keyboard. A
    /// clip records on, and a session with no mode on only gives the keyboard away.
    private func goInactive(_ open: inout Open) -> [Effect] {
        guard open.activity == .annotating else {
            return [.giveKeyboardBack]
        }
        open.isInactive = true
        // Tilde's browser leaves the screen first, so that the app behind takes the keyboard.
        let hides: [Effect] = facts.inBrowser ? [.hideBrowser] : []
        guard !open.pauses.contains(.user) else {
            return hides + [.giveKeyboardBack]
        }
        open.pauses.insert(.user)
        open.resumesOnStart = true
        return [.applyPause] + hides + [.giveKeyboardBack]
    }

    /// The start shortcut while another app has the keyboard: the session is active again.
    /// Tilde takes the keyboard, and the mode that went inactive resumes as it was.
    private func goActive(_ open: inout Open) -> [Effect] {
        // Tilde's browser, which left the screen with the inactive session, comes back.
        let shows: [Effect] = open.isInactive && facts.inBrowser ? [.showBrowser] : []
        open.isInactive = false
        // The pause for the other app ends with it: Tilde is in front again.
        let wasForOtherApp = open.pauses.remove(.otherApp) != nil
        guard open.activity == .annotating, open.resumesOnStart, open.pauses.contains(.user) else {
            return shows + (wasForOtherApp ? [.applyPause, .comeForward] : [.showHUD, .comeForward])
        }
        open.pauses.remove(.user)
        return shows + [.applyPause, .comeForward]
    }

    /// Annotation mode on: from Draw, recording mode, a pause or no mode. Off: no mode.
    private mutating func toggleAnnotating(_ open: inout Open) -> [Effect] {
        if case .recording = open.activity {
            return leaveRecording(for: .annotating, &open)
        }
        guard open.activity == .annotating else {
            return []
        }
        if open.isDrawing {
            if let ask = guardOpenComment(&open) {
                return ask
            }
            return finishDrawingAndPanel(&open) + startAnnotating(&open)
        }
        // A pause for another app ends too, as for the pause by the user.
        if open.pauses.contains(.otherApp) {
            return startAnnotating(&open)
        }
        return togglePause(&open)
    }

    private func startAnnotating(_ open: inout Open) -> [Effect] {
        open.pauses.remove(.user)
        open.pauses.remove(.otherApp)
        return [.applyPause, .takeKeyboard]
    }

    /// Draw is a mode of its own: the canvas opens from annotation mode and from no mode.
    private func openCanvas(_ open: inout Open) -> [Effect] {
        if let ask = guardOpenComment(&open) {
            return ask
        }
        let closes = closePanel(&open)
        open.isDrawing = true
        guard open.pauses.contains(.user) else {
            return closes + [.showCanvas]
        }
        open.pauses.remove(.user)
        return closes + [.applyPause, .showCanvas]
    }

    /// Another mode's button or key in recording mode: a clip in progress is stopped and kept,
    /// as Stop keeps it, and the mode comes once it is saved. Nothing while a clip starts or
    /// is saved.
    private mutating func leaveRecording(for other: OtherMode, _ open: inout Open) -> [Effect] {
        switch open.activity {
        case .recording(.ready), .recording(.recording), .recording(.paused):
            break
        default:
            return []
        }
        if let ask = guardOpenComment(&open) {
            return ask
        }
        guard open.clipInProgress else {
            return exitRecording(&open) + enter(other, &open)
        }
        open.activity = .recording(.finishing(operation: nextOperation(), then: .switchTo(other)))
        return [.finishClip]
    }

    private func enter(_ other: OtherMode, _ open: inout Open) -> [Effect] {
        switch other {
        case .annotating: startAnnotating(&open)
        case .draw: openCanvas(&open)
        }
    }

    /// After a clip is saved: send, or leave for another mode. A question or a comment with
    /// text keeps the session in recording mode, ready.
    private mutating func afterClip(_ then: AfterClip, _ open: inout Open) -> [Effect] {
        switch then {
        case .stay:
            return []
        case .send:
            return send(&open)
        case .switchTo(let other):
            guard open.question == nil, !(open.panel == .comment && facts.commentHasText) else {
                return []
            }
            return exitRecording(&open) + enter(other, &open)
        }
    }

    /// The source went away: the clip ends at its last frame and goes to the list.
    private mutating func endClipOfLostSource(_ open: inout Open) -> [Effect] {
        guard open.clipInProgress else {
            return []
        }
        open.activity = .recording(.finishing(operation: nextOperation(), then: .stay))
        return [.finishClip, .showSourceGone]
    }

    /// Done in Draw: saves any open comment first, keeps the drawing, and ends in no mode; Tilde
    /// keeps the keyboard for its keys.
    private func leaveDrawing(_ open: inout Open) -> [Effect] {
        guard open.isDrawing else {
            return []
        }
        let submitted = open.panel == .comment ? submitComment(&open) : []
        let finished = finishDrawing(&open)
        open.pauses.insert(.user)
        open.isInactive = false
        return submitted + finished + [.applyPause, .keepKeyboard]
    }

    /// The leading button in recording mode: starts a clip, pauses it, resumes it.
    private mutating func record(_ open: inout Open) -> [Effect] {
        switch open.activity {
        case .recording(.ready):
            open.activity = .recording(.starting(operation: nextOperation()))
            return [.startClip]
        case .recording(.recording), .recording(.paused):
            return togglePause(&open)
        default:
            return []
        }
    }

    private func enterRecording(_ open: inout Open) -> [Effect] {
        guard open.activity == .annotating else {
            return []
        }
        if let ask = guardOpenComment(&open) {
            return ask
        }
        let closes = finishDrawingAndPanel(&open)
        open.activity = .recording(.ready)
        return closes + [.enterRecording]
    }

    private func startPicking(_ open: inout Open) -> [Effect] {
        open.activity = .picking(choosesInPicker ? .picker : .onScreen)
        return [.startPicking] + (choosesInPicker ? [.openPicker] : [])
    }

    /// Esc and the record toggle: back to no mode; a clip that is not stopped is lost, so
    /// that asks first. A clip being saved finishes first.
    private func leaveRecording(_ open: inout Open) -> [Effect] {
        switch open.activity {
        case .recording(.recording), .recording(.paused):
            if let ask = guardOpenComment(&open) {
                return ask
            }
            let closes = open.panel == .comment ? closePanel(&open) : []
            open.question = .discardRecording
            return closes
        case .recording(.ready), .recording(.starting):
            return exitRecording(&open)
        default:
            return []
        }
    }

    private func exitRecording(_ open: inout Open) -> [Effect] {
        let closes = closePanel(&open)
        open.activity = .annotating
        open.pauses.insert(.user)
        return closes + [.exitRecording, .applyPause]
    }

    private func confirm(_ open: inout Open) -> [Effect] {
        guard let asked = open.question else {
            return []
        }
        open.question = nil
        switch asked {
        case .clearAll:
            return closePanel(&open) + [.clearDrafts]
        case .cancelSession:
            return [.cancelSession]
        case .discardComment:
            open.pauses.remove(.user)
            open.panel = nil
            return [.closeComposer, .applyPause]
        case .discardRecording:
            return exitRecording(&open)
        case .restore:
            return closePanel(&open) + [.restoreDrafts]
        case .deleteNote:
            return [.deleteAskedNote]
        case .discardShapes:
            return [.discardShapes]
        }
    }

    /// Send, ⌘↩ and a comment's send: a comment goes to the list first, and a clip in progress
    /// is stopped and saved first; then the report is made.
    private mutating func send(_ open: inout Open) -> [Effect] {
        guard case .open = mode, !open.activity.isPicking, open.question == nil else {
            return []
        }
        switch open.activity {
        case .recording(.starting), .recording(.finishing):
            return []
        default:
            break
        }
        var effects: [Effect] = []
        if open.panel == .comment {
            // The comment becomes a note.
            effects = submitComment(&open)
            facts.notes = max(facts.notes, 1)
        }
        if open.clipInProgress {
            open.activity = .recording(.finishing(operation: nextOperation(), then: .send))
            return effects + [.finishClip]
        }
        guard facts.notes > 0 || facts.hasCanvasWork else {
            return effects
        }
        effects += finishDrawingAndPanel(&open)
        leaving = .sending(operation: nextOperation(), returnTo: open)
        return effects + [.startSend]
    }

    private func submitComment(_ open: inout Open) -> [Effect] {
        guard open.panel == .comment else {
            return []
        }
        open.panel = nil
        open.question = nil
        return [.saveComment]
    }

    /// A question or mode switch never overwrites a comment with text: asks about it first.
    private func guardOpenComment(_ open: inout Open) -> [Effect]? {
        guard open.panel == .comment, facts.commentHasText else {
            return nil
        }
        return leaveComment(&open)
    }

    /// Leaving a comment with text asks first, and pauses, so that the screen can be used
    /// meanwhile; the comment waits. An empty comment just goes.
    private func leaveComment(_ open: inout Open) -> [Effect] {
        guard facts.commentHasText else {
            open.panel = nil
            return [.closeComposer]
        }
        open.question = .discardComment
        if open.activity == .annotating {
            open.pauses.insert(.user)
        }
        return [.applyPause]
    }

    private func keepWriting(_ open: inout Open) -> [Effect] {
        open.question = nil
        open.pauses.remove(.user)
        return [.applyPause]
    }

    private func closePreview(_ open: inout Open) -> [Effect] {
        guard open.panel == .preview else {
            return []
        }
        open.panel = nil
        return [.closePreview]
    }

    private func finishDrawing(_ open: inout Open) -> [Effect] {
        guard open.isDrawing else {
            return []
        }
        open.isDrawing = false
        return [.keepDrawing]
    }

    /// Closes the preview, or an empty comment; a comment with text is resolved before.
    private func closePanel(_ open: inout Open) -> [Effect] {
        switch open.panel {
        case .preview:
            open.panel = nil
            return [.closePreview]
        case .comment:
            open.panel = nil
            return [.closeComposer]
        case nil:
            return []
        }
    }

    private func finishDrawingAndPanel(_ open: inout Open) -> [Effect] {
        // Shapes already taken by a drawing or wireframe comment stay as a note even without text.
        let closes = (open.panel == .comment && facts.commentIsOnDrawing) ? submitComment(&open) : closePanel(&open)
        return closes + finishDrawing(&open)
    }

    private func endHold(_ open: inout Open) -> [Effect] {
        guard open.pauses.contains(.hold) else {
            return []
        }
        open.pauses.remove(.hold)
        return [.plainClicksOff, .applyPause]
    }

    private func pauseForOtherApp(_ open: inout Open) -> [Effect] {
        // Tilde's browser is hidden with its inactive session: the app in front is the
        // user's choice, and the session waits as it is.
        if facts.inBrowser {
            guard !open.isInactive else {
                return []
            }
        } else {
            open.isInactive = true
        }
        guard !open.pauses.contains(.otherApp) else {
            return []
        }
        open.pauses.insert(.otherApp)
        return [.applyPause, .showOtherAppNotice]
    }

    private func endOtherAppPause(_ open: inout Open) -> [Effect] {
        guard open.pauses.contains(.otherApp) else {
            return []
        }
        open.pauses.remove(.otherApp)
        return [.applyPause]
    }
}

extension SessionFlow.Activity {
    public var isPicking: Bool {
        if case .picking = self {
            return true
        }
        return false
    }
}

extension SessionFlow.Mode {
    /// Concise mode label for diagnostic logs.
    public var logLabel: String {
        switch self {
        case .idle:
            return "idle"
        case .sending:
            return "sending"
        case .sent:
            return "sent"
        case .open(let open):
            let base: String
            if open.isDrawing {
                base = "draw"
            } else {
                switch open.activity {
                case .annotating:
                    base = "annotating"
                case .recording(let clip):
                    let clipLabel: String
                    switch clip {
                    case .ready: clipLabel = "ready"
                    case .starting: clipLabel = "starting"
                    case .recording: clipLabel = "recording"
                    case .paused: clipLabel = "paused"
                    case .finishing: clipLabel = "finishing"
                    }
                    base = "recording(\(clipLabel))"
                case .picking(let kind):
                    base = "picking(\(kind.rawValue))"
                }
            }
            var qualifiers: [String] = []
            if open.isInactive {
                qualifiers.append("inactive")
            }
            if !open.pauses.isEmpty, open.activity == .annotating {
                let list = open.pauses.sorted().map(\.rawValue).joined(separator: ",")
                qualifiers.append("paused:\(list)")
            }
            if let panel = open.panel {
                qualifiers.append("panel:\(panel.rawValue)")
            }
            if let question = open.question {
                qualifiers.append("question:\(question.rawValue)")
            }
            return qualifiers.isEmpty ? base : "\(base)[\(qualifiers.joined(separator: " "))]"
        }
    }
}

extension SessionFlow.Event {
    /// Whether this event is a direct user/HUD action whose refusal should be logged.
    public var isHUDAction: Bool {
        switch self {
        case .escape, .togglePause, .resume, .startShortcut, .requestClearAll, .requestCancel,
             .confirm, .dismissConfirmation, .requestDeleteNote, .toggleAnnotating, .restore,
             .openBrowser, .deleteNote, .editNote, .activate, .openComment, .clickAway,
             .submitComment, .openPreview, .closePreview, .toggleList, .startDrawing,
             .finishDrawing, .undoDrawing, .redoDrawing, .toggleRecordingMode, .record, .stop,
             .pickSource, .openSourceDropdown, .openPicker, .selectArea, .choose, .chooseAndRecord,
             .send:
            return true
        case .begin, .ended, .holdBegan, .holdEnded, .otherAppInFront, .scopeAppInFront,
             .keyboardLeft, .shapeFinished, .clipStarted, .clipStartFailed, .clipFinished,
             .clipFailed, .captureStopped, .windowClosed, .sendFinished, .sendFailed,
             .sentShown, .pushFailed:
            return false
        }
    }
}

extension SessionFlow {
    /// Concise reason why `event` was refused in the current mode and facts, or nil if accepted.
    public func refusalReason(for event: Event, facts: Facts) -> String? {
        if accepts(event, facts) {
            return nil
        }
        switch mode {
        case .idle:
            return "sessionIdle"
        case .sending:
            return "sending"
        case .sent:
            return "sentConfirmation"
        case .open(let open):
            if let question = open.question {
                return "questionOpen(\(question.rawValue))"
            }
            if case .picking(let kind) = open.activity {
                return "picking(\(kind.rawValue))"
            }
            if open.panel == .comment {
                return "commentOpen"
            }
            if !open.canPick, event == .restore || event == .openBrowser || event == .pickSource || event == .openPicker || event == .selectArea {
                return "clipInProgress"
            }
            if facts.notes == 0, event == .requestClearAll || event == .deleteNote || event == .requestDeleteNote || event == .editNote {
                return "noNotes"
            }
            if event == .send, !canSend(facts) {
                return "cannotSend"
            }
            if open.isInactive {
                return "sessionInactive"
            }
            return "notAllowedInMode"
        }
    }
}
