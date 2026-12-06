import TildeCore
import AppKit
import os

extension AnnotationController {
    // MARK: - Session lifecycle

    func syncWithStore() {
        let active = store.active
        guard active?.id != session?.id else {
            return
        }

        if let active {
            begin(active)
        } else if isOpen {
            dispatch(.ended)
        }
    }

    func begin(_ session: SessionStore.Session) {
        self.session = session
        browserOffer.reset()
        drafts = []
        hover = nil
        commentBox.close()
        previewCard.close()
        hud.showsList = false
        scope.reset()
        PageIdentity.askAppsToDescribeWebContent()
        if loadsCanvasAhead {
            drawing.panel.prepare()
        }
        log.notice("session \(session.id, privacy: .public) started for \(session.client, privacy: .public)")

        var created = Date()
        if let record = pendingRestore {
            pendingRestore = nil
            if record.id == session.id {
                created = record.created
            }
            drafts = SessionSaver.drafts(from: record, archive: archive, into: session.id)
        }
        liveDrawGroup = nil
        // The drafts that the last Send left come into this session.
        if let carried = defaults.string(forKey: Self.carriedDraftsKey), carried != session.id {
            defaults.removeObject(forKey: Self.carriedDraftsKey)
            if var record = archive.record(carried) {
                record.notes = record.notes.filter { $0.isUnfinished == true }
                drafts += SessionSaver.drafts(from: record, archive: archive, into: session.id)
            }
        }
        saver.start(created: created)
        keyMonitors.startHold()
        startSessionKeyTap()
        picker.windows.start()
        MainThreadWatch.start()
        stayAwake()
        saver.save()

        if session.url != nil, !session.isLocal, let frontmost = NSWorkspace.shared.frontmostApplication, frontmost != .current {
            returnApp = frontmost
        }
        // A session begins with no mode, then goes into the mode that was on last. One in
        // the browser stays with no mode, so the user can type an address and browse first;
        // Annotate in the HUD (or the pause shortcut) starts annotating.
        let isInBrowser = session.url != nil || (session.isLocal && scopesNextLocalSessionToBrowser)
        scopesNextLocalSessionToBrowser = false
        let startMode = SessionFlow.StartMode(saved: defaults.string(forKey: "LastMode"), inBrowser: isInBrowser)
        dispatch(.begin)

        layoutOverlays()
        if isInBrowser {
            // The HUD shows once the browser's window is on screen, in its toolbar.
            openBrowser(at: session.url)
        } else {
            placeHUD()
        }
        if let event = startMode.event {
            dispatch(event)
        } else if !isInBrowser {
            // With no mode the apps below take the clicks, but the keyboard is Tilde's, as after
            // Esc or Done: Esc, ↩ and the HUD's keys reach it without a click on the HUD, also
            // when another app was in front. A click in another app gives that app the keyboard.
            overlays.makeKey()
        }
    }

    /// Updates the lock-protected key snapshot read by `SessionKeyTap` off the main thread.
    func syncSessionKeyTap() {
        sessionKeyTap?.keySnapshot = SessionKeyTap.KeySnapshot(
            flow: flow,
            isSessionOpen: session != nil,
            wireframesOn: wireframes.isOn,
            isCommentOpen: commentBox.pending != nil,
            shortcuts: shortcuts.shortcuts
        )
    }

    /// Takes the session's single keys from other apps without blocking the event tap on main.
    private func startSessionKeyTap() {
        let tap = SessionKeyTap { [weak self] event, snapshot, front in
            let modifiers = event.flags.intersection([.maskCommand, .maskControl, .maskAlternate])
            guard modifiers.isEmpty else {
                return false
            }
            // Only a key of the session asks the app in front what has its keyboard.
            guard let result = SessionKeyTap.match(event, snapshot: snapshot) else {
                return false
            }
            guard KeyFocus.current(front: front) == .other else {
                return false
            }
            if !result.isRepeat {
                let matched = result.matched
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        guard let self else {
                            return
                        }
                        switch matched {
                        case .returnInDraw:
                            _ = self.returnInDraw()
                        case .session(let key):
                            self.perform(key)
                        }
                    }
                }
            }
            return true
        }
        sessionKeyTap = tap
        syncSessionKeyTap()
        tap.start()
    }

    /// While a session is on screen, macOS must not slow Tilde down as an app that is not in
    /// front and does nothing (App Nap): its timers follow the windows of the app in front,
    /// and the notes and components on them must not lag.
    private func stayAwake() {
        guard activity == nil else {
            return
        }
        activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "A session is on screen")
    }

    /// Closes the session on screen. After Send the HUD shows the confirmation for a moment;
    /// otherwise it goes at once.
    func end() {
        stopAnnotating()
        defaults.set(usedCanvas ? 0 : sessionsWithoutCanvas + 1, forKey: "SessionsWithoutCanvas")
        usedCanvas = false
        saver.stop()
        session = nil
        gaveKeyboardBack = false
        holdsKeyboard = false
        drafts = []
        layouts = [:]
        scope.reset()
        browserOffer.reset()

        if let returnApp {
            self.returnApp = nil
            browser.close()
            // The browser's HUD goes with it, so the confirmation shows in the floating one.
            hud.leaveBrowser(showing: sentConfirmation != nil)
            NSApp.yieldActivation(to: returnApp)
            ElementPicker.bringToFront(returnApp)
        }

        if case .sent(let operation) = mode {
            notices.endSent(operation, after: 1.6)
        } else {
            hud.hide()
        }
    }

    /// Closes everything that annotates: the overlays, the comment, the preview, the hover and
    /// the input monitors. The HUD stays, for the confirmation after Send.
    func stopAnnotating() {
        clips.discard()
        keyMonitors.stopHold()
        sessionKeyTap?.stop()
        sessionKeyTap = nil
        PlainClickTap.stop()
        dispatch(.holdEnded)
        picker.windows.stop()
        MainThreadWatch.stop()
        if let activity {
            ProcessInfo.processInfo.endActivity(activity)
        }
        activity = nil
        tracker.stop()
        notices.clearPause()
        // A session can end in wireframe mode, such as by Cancel: the canvas stays for the next
        // session, and must not stay in the mode.
        wireframe.end()
        drawing.panel.endSession()
        commentBox.close()
        previewCard.close()
        overlays.close()
        hover = nil
    }

    /// Starts a session from Tilde itself. Its feedback goes to the clipboard and the inbox.
    /// While a session is on screen, brings the HUD forward instead.
    func startLocal() {
        if session != nil {
            hud.show()
            return
        }
        _ = store.start(client: "You", url: nil, isLocal: true)
    }

    /// Opens Tilde's browser and annotates only in it: a new session from Tilde, which starts
    /// paused, or the session on screen.
    func annotateInBrowser() {
        if session != nil {
            dispatch(.openBrowser)
            return
        }
        scopesNextLocalSessionToBrowser = true
        _ = store.start(client: "You", url: nil, isLocal: true)
    }

    func cancelSession() {
        guard let session else {
            return
        }
        log.notice("session \(session.id, privacy: .public) cancelled")
        // A cancelled session keeps its notes in History, stopped recordings included; only a
        // clip still in progress goes, with the session's end.
        saver.save(state: .cancelled)
        store.finish(session.id, with: .cancelled)
        dispatch(.ended)
    }

    // MARK: - Sending

    /// Makes the report: waits for the captures, then saves it to the inbox. "Sent" or
    /// "Copied" shows only once that is done; a failure leaves the session as it was.
    func startSend() {
        guard let session, case .sending(let operation, _) = mode else {
            return
        }
        Task {
            // Draw's shapes become a draft first, so the next session takes them.
            await keepingDraw?.value
            // A draft is not sent until Done or its comment finishes it.
            let notes = drafts.filter { !$0.isUnfinished }
            guard !notes.isEmpty else {
                log.error("nothing to send: every note is a draft")
                dispatch(.sendFailed(operation))
                return
            }
            let report: ReportSender.Report
            do {
                report = try await sender.save(notes, of: session)
            } catch {
                log.error("could not save feedback to inbox: \(error.localizedDescription, privacy: .public)")
                dispatch(.sendFailed(operation))
                return
            }
            dispatch(.sendFinished(operation), with: [.finishSend: { [self] in
                finishSend(session, report)
            }])
        }
    }

    private func finishSend(_ session: SessionStore.Session, _ report: ReportSender.Report) {
        log.notice("session \(session.id, privacy: .public) sent with \(report.feedback.annotations.count) annotations")
        if session.isLocal {
            sender.copy(report)
            notices.showSent("Copied", status: .done)
        } else {
            notices.showSent("Sent to \(session.client)", status: .done)
        }
        saver.save(state: .sent, reportFolder: report.folder)
        // Drafts were not sent: the next session takes them.
        if drafts.contains(where: \.isUnfinished) {
            defaults.set(session.id, forKey: Self.carriedDraftsKey)
        }
        store.finish(session.id, with: .sent(report.feedback, folder: report.folder))
        end()

        // A copy's images go to the remote machines in the background, while they are on; a
        // machine they do not reach gets its own short warning.
        guard session.isLocal, defaults.bool(forKey: NodeSetup.enabledKey) else {
            return
        }
        Task {
            let failed = await sender.push(report)
            guard !failed.isEmpty else {
                return
            }
            dispatch(.pushFailed, with: [.showPushFailure: { [self] in
                notices.showSent(RemotePush.failure(failed), status: .failed)
                if case .sent(let operation) = mode {
                    hud.showPanel()
                    notices.endSent(operation, after: 4)
                }
            }])
        }
    }

    // MARK: - Saving and restoring

    /// The session on screen as it is now, for its saved record.
    var snapshot: SessionSaver.Snapshot? {
        guard let session else {
            return nil
        }
        var unfinished: [SessionSaver.Unfinished] = []
        if let pending = commentBox.pending {
            let note = SessionRecord.Note(
                id: composerNoteID, comment: commentBox.text, target: pending.target, frame: pending.frame, marker: pending.marker, chip: pending.chip,
                anchor: pending.anchor, isUnfinished: true
            )
            unfinished.append(SessionSaver.Unfinished(note: note, capture: pending.capture))
        }
        if let liveDrawGroup {
            unfinished.append(SessionSaver.Unfinished(note: liveDrawGroup, capture: nil))
        }
        return SessionSaver.Snapshot(
            session: session, drafts: drafts, pageURL: scope.isBrowser ? browser.pageURL : nil, scopeApp: scope.name, unfinished: unfinished
        )
    }

    /// Brings back a saved session's notes, also a sent one, to edit and send again: into the
    /// session on screen, or a new session from Tilde (in the browser at its page, for a
    /// browser session). An unfinished or cancelled one is marked restored, so it is not
    /// offered again; a sent one stays sent.
    func restore(_ record: SessionRecord) {
        if session != nil {
            // Notes on screen are replaced only after the HUD asks; the saved session is kept
            // only when the flow takes the restore.
            dispatch(.restore, with: [
                .askRestore: { [self] in
                    restoreRecord = record
                    placeHUD()
                },
                .restoreDrafts: { [self] in
                    restoreRecord = record
                    replaceDrafts(with: record)
                    placeHUD()
                },
            ])
            return
        }
        saver.markRestored(record)
        pendingRestore = record
        _ = store.start(client: "You", url: record.pageURL.flatMap(URL.init(string:)), isLocal: true)
    }

    /// The session on screen takes a saved session's notes, in their order, and its page in
    /// Tilde's browser.
    func replaceDrafts(with record: SessionRecord) {
        saver.markRestored(record)
        if let session {
            drafts = SessionSaver.drafts(from: record, archive: archive, into: session.id)
        }
        if let page = record.pageURL.flatMap(URL.init(string:)), browser.pageURL != record.pageURL {
            openBrowser(at: page)
        }
    }

    /// Starts an agent's unfinished session again under its own id, with its notes, when the
    /// agent waits for it after Tilde restarted. Returns whether it did.
    func reattach(_ id: String, node: String?) -> Bool {
        guard let record = archive.record(id), record.state == .active, !record.isLocal, record.node == node else {
            return false
        }
        pendingRestore = record
        _ = store.start(id: record.id, client: record.client, node: record.node, url: record.pageURL.flatMap(URL.init(string:)))
        return true
    }

}
