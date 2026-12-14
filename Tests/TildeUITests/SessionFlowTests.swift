import TildeCore
@testable import TildeUI
import Testing

/// Rules that hold in every state of the session flow, for every event; the contract rows
/// name the single rules.
struct SessionFlowTests {
    typealias Open = SessionFlow.Open

    /// A state of the flow with the facts of the session's data.
    struct State {
        let flow: SessionFlow
        let facts: SessionFlow.Facts

        var mode: SessionFlow.Mode { flow.mode }
    }

    /// Every kind of state: each activity, with and without pauses, a panel, each canvas and each
    /// question; sending; Sent; no session. Operation 3 is the one under way.
    static let states: [State] = {
        let activities: [SessionFlow.Activity] = [
            .annotating, .recording(.ready), .recording(.starting(operation: 3)), .recording(.recording), .recording(.paused),
            .recording(.finishing(operation: 3, then: .stay)), .recording(.finishing(operation: 3, then: .send)),
            .recording(.finishing(operation: 3, then: .switchTo(.draw))),
            .picking(.onScreen), .picking(.picker), .picking(.area),
        ]
        var opens: [Open] = []
        for activity in activities {
            for pauses in [[], [SessionFlow.PauseReason.user], [.hold, .otherApp]] as [Set<SessionFlow.PauseReason>] {
                for panel in [nil, SessionFlow.Panel.comment, .preview] {
                    for question in [nil, SessionFlow.Question.clearAll, .cancelSession, .discardComment, .discardRecording, .restore] {
                        opens.append(Open(activity: activity, pauses: pauses, panel: panel, question: question))
                    }
                }
            }
        }
        opens.append(Open(isDrawing: true))
        opens.append(Open(pauses: [.user], isDrawing: true))
        opens.append(inactive(Open(pauses: [.user], isDrawing: true), resumes: true))
        // Inactive: after the start shortcut or the pause command, and after Esc and then the
        // start shortcut, which resumes no mode.
        opens.append(inactive(Open(pauses: [.user]), resumes: true))
        opens.append(inactive(Open(pauses: [.user]), resumes: false))
        let modes = opens.map(SessionFlow.Mode.open) + opens.prefix(18).map { .sending(operation: 3, returnTo: $0) }
            + [.sent(operation: 3), .idle]
        // With and without notes, and with and without text in the comment: the first
        // comment of a session has text and no note yet.
        let states = modes.flatMap { mode in
            [(0, false), (0, true), (2, false), (2, true)].map { notes, hasText in
                State(flow: SessionFlow(mode: mode, lastOperation: 3), facts: SessionFlow.Facts(notes: notes, commentHasText: hasText))
            }
        }
        return states.filter(isReachable)
    }()

    private static func inactive(_ open: Open, resumes: Bool) -> Open {
        var open = open
        open.isInactive = true
        open.resumesOnStart = resumes
        return open
    }

    /// Only states a session can be in: a question is about something that is there.
    private static func isReachable(_ state: State) -> Bool {
        if case .sending(_, let returnTo) = state.mode {
            // Send takes no question with it.
            return returnTo.question == nil
        }
        guard case .open(let open) = state.mode, let question = open.question else {
            return true
        }
        // Choosing holds no question, and only the comment's own is asked while it is open.
        if open.activity.isPicking || (open.panel == .comment && question != .discardComment) {
            return false
        }
        switch question {
        case .discardRecording: return open.clipInProgress
        case .discardComment: return open.panel == .comment && state.facts.commentHasText
        case .clearAll: return state.facts.notes > 0
        case .cancelSession: return state.facts.notes > 0 || open.holdsClip || (open.isDrawing && (state.facts.hasWireframes || state.facts.shapes > 0))
        case .restore: return true
        case .deleteNote: return state.facts.notes > 0 && open.panel == .preview
        case .discardShapes: return open.isDrawing && state.facts.shapes > 1 && !state.facts.hasWireframes
        }
    }

    static let events: [SessionFlow.Event] = [
        .begin, .ended, .escape, .togglePause, .toggleAnnotating, .resume, .startShortcut,
        .requestClearAll, .requestCancel, .requestDeleteNote, .confirm, .dismissConfirmation, .restore, .openBrowser, .deleteNote, .editNote, .holdBegan, .holdEnded, .otherAppInFront,
        .scopeAppInFront, .keyboardLeft, .activate, .openComment, .clickAway, .submitComment, .openPreview, .closePreview, .toggleList,
        .startDrawing, .finishDrawing, .undoDrawing, .redoDrawing, .shapeFinished,
        .toggleRecordingMode, .record, .stop,
        .clipStarted(3), .clipStarted(2), .clipStartFailed(3), .clipStartFailed(2), .clipFinished(3), .clipFinished(2),
        .clipFailed(3), .clipFailed(2), .captureStopped, .windowClosed, .pickSource, .openSourceDropdown, .openPicker, .selectArea, .choose, .chooseAndRecord,
        .send, .sendFinished(3), .sendFinished(2), .sendFailed(3), .sendFailed(2), .sentShown(3), .sentShown(2), .pushFailed,
    ]

    /// Runs every event in every state; `check` gets the state before, the event, the state
    /// after and the effects.
    private func everyTransition(_ check: (State, SessionFlow.Event, SessionFlow, [SessionFlow.Effect]) -> Void) {
        for state in Self.states {
            for event in Self.events {
                var next = state.flow
                let effects = next.handle(event, state.facts)
                check(state, event, next, effects)
            }
        }
    }

    private static func isOutside(_ event: SessionFlow.Event) -> Bool {
        switch event {
        case .ended, .holdEnded, .otherAppInFront, .scopeAppInFront, .clipStarted, .clipStartFailed, .clipFinished, .clipFailed, .captureStopped,
             .windowClosed:
            true
        default:
            false
        }
    }

    // MARK: - Inactive

    /// Inactive is only ever a pause of annotating, by the user or for another app: no event
    /// leaves a session inactive in recording mode, while choosing, or with a mode going on.
    @Test func anInactiveSessionIsAnnotatingAndPaused() {
        everyTransition { state, event, next, _ in
            guard let open = next.session, open.isInactive else {
                return
            }
            #expect(open.activity == .annotating && !open.pauses.isDisjoint(with: [.user, .otherApp]), "\(state.mode) + \(event) gave \(open)")
        }
    }

    /// The start shortcut, and so a click on the HUD, makes an inactive session active,
    /// wherever the keyboard is: also with Tilde's browser or Settings as the key window.
    @Test func theStartShortcutMakesAnInactiveSessionActive() {
        for state in Self.states {
            guard case .open(let open) = state.mode, open.isInactive else {
                continue
            }
            for hasKeyboard in [true, false] {
                var facts = state.facts
                facts.hasKeyboard = hasKeyboard
                var next = state.flow
                let effects = next.handle(.startShortcut, facts)
                #expect(next.session?.isInactive == false && effects.contains(.comeForward), "\(open) gave \(effects)")
                #expect(next.session?.pauses.contains(.user) == !open.resumesOnStart)
            }
        }
    }

    /// A press on a button of the inactive HUD: the session is active with the mode still
    /// paused, and the button's own event then acts once. Annotate resumes; it does not
    /// resume and pause again.
    @Test func aPressOnTheInactiveHUDActivatesBeforeItsButtonActs() {
        var open = Self.inactive(Open(pauses: [.user]), resumes: true)
        open.isDrawing = false
        var flow = SessionFlow(mode: .open(open))
        #expect(flow.handle(.activate, SessionFlow.Facts()) == [.comeForward])
        #expect(flow.session?.isInactive == false && flow.session?.pauses == [.user])
        #expect(flow.handle(.toggleAnnotating, SessionFlow.Facts()) == [.applyPause, .takeKeyboard])
        #expect(flow.session?.pauses.isEmpty == true && flow.session?.isInactive == false)

        // On no button, the release resumes as the start shortcut does.
        var background = SessionFlow(mode: .open(open))
        _ = background.handle(.activate, SessionFlow.Facts())
        #expect(background.handle(.startShortcut, SessionFlow.Facts()) == [.applyPause, .comeForward])
        #expect(background.session?.pauses.isEmpty == true)
    }

    /// Every way to resume makes an inactive session active: the pause command, Annotate and
    /// the menu's Resume, not only the start shortcut.
    @Test func aResumeMakesAnInactiveSessionActive() {
        for state in Self.states {
            guard case .open(let open) = state.mode, open.isInactive else {
                continue
            }
            for event in [SessionFlow.Event.togglePause, .toggleAnnotating, .resume] {
                var next = state.flow
                _ = next.handle(event, state.facts)
                #expect(next.session?.isInactive == false, "\(open) + \(event)")
            }
        }
    }

    /// A click in another app takes the keyboard from a paused session, and another app in
    /// front pauses one: both make the session inactive, as the start shortcut does.
    @Test func anotherAppWithTheKeyboardMakesTheSessionInactive() {
        var paused = SessionFlow(mode: .open(Open(pauses: [.user])))
        #expect(paused.handle(.keyboardLeft, SessionFlow.Facts()).isEmpty)
        #expect(paused.session?.isInactive == true)
        // The start shortcut then only brings Tilde forward: Esc paused, and its keys choose the mode.
        #expect(paused.handle(.startShortcut, SessionFlow.Facts()) == [.showHUD, .comeForward])
        #expect(paused.session?.isInactive == false && paused.session?.pauses == [.user])

        var annotating = SessionFlow(mode: .open(Open()))
        #expect(annotating.handle(.otherAppInFront, SessionFlow.Facts()) == [.applyPause, .showOtherAppNotice])
        #expect(annotating.session?.isInactive == true)
        // The session's app in front again resumes it, and so does the start shortcut.
        var back = annotating
        #expect(back.handle(.scopeAppInFront, SessionFlow.Facts()) == [.applyPause])
        #expect(back.session?.isInactive == false && back.session?.pauses.isEmpty == true)
        #expect(annotating.handle(.startShortcut, SessionFlow.Facts()) == [.applyPause, .comeForward])
        #expect(annotating.session?.isInactive == false && annotating.session?.pauses.isEmpty == true)

        // The hold key lets a click through to the app, and annotating goes on after it.
        var held = SessionFlow(mode: .open(Open(pauses: [.hold])))
        _ = held.handle(.keyboardLeft, SessionFlow.Facts())
        #expect(held.session?.isInactive == false)
    }

    /// In Tilde's browser only the start shortcut makes the session inactive, and hides the
    /// browser with it. After each other event the browser's window has the keyboard, and
    /// its toolbar must take the click that resumes.
    @Test func onlyTheStartShortcutMakesASessionInTildesBrowserInactive() {
        for state in Self.states {
            guard state.flow.session?.isInactive != true else {
                continue
            }
            var facts = state.facts
            facts.inBrowser = true
            for event in Self.events {
                var next = state.flow
                let effects = next.handle(event, facts)
                if event == .startShortcut, next.session?.isInactive == true {
                    #expect(effects.contains(.hideBrowser), "\(state.mode) + \(event)")
                    continue
                }
                #expect(next.session?.isInactive != true, "\(state.mode) + \(event)")
            }
        }
    }

    /// Recording mode has no inactive state: the start shortcut gives the keyboard away and
    /// the clip and Tilde's panels stay as they are.
    @Test func recordingModeNeverGoesInactive() {
        var flow = SessionFlow(mode: .open(Open(activity: .recording(.recording))))
        #expect(flow.handle(.startShortcut, SessionFlow.Facts()) == [.giveKeyboardBack])
        #expect(flow.session?.isInactive == false)
    }

    /// A question waits for its answer: under it, only the answers, Esc, the session's end
    /// and changes from outside act.
    @Test func aQuestionBlocksEveryOtherEvent() {
        everyTransition { state, event, next, effects in
            guard case .open(let open) = state.mode, open.question != nil, !open.activity.isPicking else {
                return
            }
            if [.confirm, .dismissConfirmation, .escape].contains(event) || Self.isOutside(event) {
                return
            }
            #expect(next == state.flow && effects.isEmpty, "\(open) + \(event) gave \(effects)")
        }
    }

    /// While the report is made, only its own results, the hold key and the session's end act;
    /// an older result changes nothing and throws away a clip.
    @Test func nothingActsWhileSending() {
        everyTransition { state, event, next, effects in
            guard case .sending = state.mode else {
                return
            }
            switch event {
            case .sendFinished(3), .sendFailed(3), .holdEnded, .ended:
                return
            case .clipStarted, .clipFinished:
                #expect(next == state.flow && effects == [.dropClip], "\(event) gave \(effects)")
            default:
                #expect(next == state.flow && effects.isEmpty, "\(event) gave \(effects)")
            }
        }
    }

    /// A result of an operation that is not under way changes nothing, and only throws away
    /// its recorder or file.
    @Test func aStaleResultOnlyDropsItsClip() {
        everyTransition { state, event, next, effects in
            switch event {
            case .clipStarted(2), .clipFinished(2):
                #expect(next == state.flow && (effects == [.dropClip] || effects.isEmpty), "\(state.mode) + \(event) gave \(effects)")
            case .clipStartFailed(2), .clipFailed(2), .sendFinished(2), .sendFailed(2), .sentShown(2):
                #expect(next == state.flow && effects.isEmpty, "\(state.mode) + \(event) gave \(effects)")
            default:
                break
            }
        }
    }

    /// While choosing, only the source button, Esc, the picker, a choice, the buttons of the
    /// modes, the hold key, the front app and the session's end act.
    @Test func choosingTakesOnlyItsEvents() {
        everyTransition { state, event, next, effects in
            guard case .open(let open) = state.mode, open.activity.isPicking else {
                return
            }
            switch event {
            case .escape, .pickSource, .openSourceDropdown, .openPicker, .selectArea, .choose, .chooseAndRecord, .toggleRecordingMode, .toggleAnnotating, .startDrawing, .holdEnded,
                 .otherAppInFront, .scopeAppInFront, .ended:
                return
            case .clipStarted, .clipFinished:
                #expect(next == state.flow && effects == [.dropClip], "\(event) gave \(effects)")
            default:
                #expect(next == state.flow && effects.isEmpty, "\(open) + \(event) gave \(effects)")
            }
        }
    }

    @Test func aSessionStartsOnlyFromNone() {
        everyTransition { state, event, next, _ in
            guard case .begin = event else {
                return
            }
            switch state.mode {
            case .idle, .sent:
                #expect(next.session != nil)
            case .open, .sending:
                #expect(next == state.flow)
            }
        }
    }

    /// The pill shows a question only while ↩ on it still does what it says, to something that
    /// is there: notes to clear, a session with notes or a clip to close, words to discard, a
    /// clip in progress to throw away, notes to replace.
    @Test func aQuestionIsAskedOnlyWhileReturnStillLosesSomething() {
        everyTransition { state, event, next, kept in
            guard case .open(let open) = next.mode, let question = open.question, state.mode != next.mode else {
                return
            }
            // A clip that the event saved is a note by now.
            var facts = state.facts
            if kept.contains(.keepClip) {
                facts.notes += 1
            }
            var answered = next
            let effects = answered.handle(.confirm, facts)
            let context = "\(state.mode) + \(event)"
            switch question {
            case .clearAll: #expect(effects.contains(.clearDrafts) && facts.notes > 0, "\(context)")
            case .cancelSession: #expect(effects.contains(.cancelSession) && (facts.notes > 0 || open.holdsClip), "\(context)")
            case .discardComment: #expect(effects.contains(.closeComposer) && facts.commentHasText, "\(context)")
            case .discardRecording: #expect(effects.contains(.exitRecording) && open.clipInProgress, "\(context)")
            case .restore: #expect(effects.contains(.restoreDrafts), "\(context)")
            case .deleteNote: #expect(effects == [.deleteAskedNote] && facts.notes > 0, "\(context)")
            case .discardShapes: #expect(effects == [.discardShapes] && facts.shapes > 1, "\(context)")
            }
        }
    }

    /// No question opens over a comment but the comment's own, so ↩ typed in the comment never
    /// answers a question about the session.
    @Test func aQuestionNeverOpensOverAComment() {
        everyTransition { state, event, next, _ in
            guard case .open(let open) = next.mode, open.panel == .comment, let question = open.question else {
                return
            }
            #expect(question == .discardComment, "\(state.mode) + \(event) asks \(question) over a comment")
        }
    }

    /// Esc on a question about the session dismisses it and changes nothing else.
    @Test func escOnAQuestionOnlyDismissesIt() {
        everyTransition { state, event, next, effects in
            guard event == .escape, case .open(var open) = state.mode, let question = open.question, question != .discardComment,
                  !open.activity.isPicking
            else {
                return
            }
            open.question = nil
            #expect(next.mode == .open(open) && effects.isEmpty, "\(state.mode) + Esc gave \(next.mode), \(effects)")
        }
    }

    /// An effect whose data the caller gives comes only from the event that gives it, so the
    /// caller never misses it.
    @Test func aDataEffectComesOnlyFromItsOwnEvent() {
        everyTransition { state, event, _, effects in
            for effect in effects {
                let isOwn = switch (effect, event) {
                case (.showComment, .openComment), (.showPreview, .openPreview), (.applySource, .choose), (.applySource, .chooseAndRecord), (.finishSend, .sendFinished),
                     (.adoptClip, .clipStarted), (.keepClip, .clipFinished), (.dropClip, .clipStarted), (.dropClip, .clipFinished),
                     (.showPushFailure, .pushFailed), (.askRestore, .restore), (.deleteNote, .deleteNote), (.editNote, .editNote):
                    true
                case (.showComment, _), (.showPreview, _), (.applySource, _), (.finishSend, _), (.adoptClip, _), (.keepClip, _),
                     (.dropClip, _), (.showPushFailure, _), (.askRestore, _), (.deleteNote, _), (.editNote, _):
                    false
                default:
                    true
                }
                #expect(isOwn, "\(state.mode) + \(event) gave \(effect)")
            }
        }
    }

    /// Area selection owns its own panels: OverlayStack never takes input during `.picking(.area)`,
    /// and every transition leaving `.picking(.area)` (other than `.ended`, whose `stopAnnotating`
    /// closes the panels) emits `.stopAreaSelection`.
    @Test func areaSelectionNeverLeaksOverlayOrInput() {
        everyTransition { state, event, next, effects in
            guard case .open(let open) = state.mode, open.activity == .picking(.area) else {
                return
            }
            #expect(!state.flow.overlayTakesInput)
            let stillPickingArea = next.session?.activity == .picking(.area)
            if !stillPickingArea && event != .ended {
                #expect(effects.contains(.stopAreaSelection), "\(state.mode) + \(event) left area selection without .stopAreaSelection: \(effects)")
            }
        }
    }
}
