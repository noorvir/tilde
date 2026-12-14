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
        let opensBrowser = session.url != nil || (session.isLocal && scopesNextLocalSessionToBrowser)
        if loadsCanvasAhead, !opensBrowser {
            drawing.panel.prepare()
        }
        log.notice("session \(session.id, privacy: .public) started for \(session.client, privacy: .public)")

        var created = Date()
        if let pending = pendingRestores.removeValue(forKey: session.id) {
            if pending.keepsCreated {
                created = pending.record.created
            }
            drafts = SessionSaver.drafts(from: pending.record, archive: archive, into: session.id)
        }
        liveDrawGroup = nil
        saver.start(created: created)
        keyMonitors.startHold()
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
            // The HUD shows once the browser's window is on screen.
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
        holdsKeyboard = false
        drafts = []
        layouts = [:]
        pendingEditDraft = nil
        scope.reset()
        browserOffer.reset()

        // Tilde's browser is open only during a session: it closes with the session, and
        // keeps its tabs for the next one.
        browser.close()
        hud.leaveBrowser()
        if let returnApp {
            self.returnApp = nil
            NSApp.yieldActivation(to: returnApp)
            ElementPicker.bringToFront(returnApp)
        }

        if case .sent(let operation) = mode {
            notices.endSent(operation, after: onboarding.sentDuration)
        } else {
            hud.hide()
        }
    }

    /// Closes everything that annotates: the overlays, the comment, the preview, the hover and
    /// the input monitors. The HUD stays, for the confirmation after Send.
    func stopAnnotating() {
        clips.discard()
        keyMonitors.stopHold()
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
        // Reset wireframe window-tracking and canvas interaction state on session end.
        editWireframeTask?.cancel()
        editWireframeTask = nil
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
        wireframe.reset()
        drawing.panel.endSession()
        commentBox.close()
        previewCard.close()
        areaSelection.close()
        overlays.close()
        hover = nil
    }

    /// Starts a session from Tilde itself. Its feedback goes to the clipboard and the inbox.
    /// While a session is on screen, brings the HUD forward instead.
    func startLocal() {
        if session != nil {
            if isInactive {
                dispatch(.startShortcut)
            } else {
                hud.show()
            }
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
            // Draw and Wireframe shapes finish capturing first so Send includes them.
            await keepingDraw?.value
            await movingDraw?.value
            guard self.session?.id == session.id,
                  case .sending(let activeOperation, _) = self.mode,
                  activeOperation == operation
            else {
                return
            }
            let notes = drafts
            guard !notes.isEmpty else {
                log.error("nothing to send")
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
        onboarding.did(.reportSent)
        if session.isLocal {
            sender.copy(report)
            notices.showSent(onboarding.sentNotice(base: "Copied"), status: .done)
        } else {
            notices.showSent(onboarding.sentNotice(base: "Sent to \(session.client)"), status: .done)
        }
        saver.save(state: .sent, reportFolder: report.folder)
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
        if let pendingDrawBackup {
            unfinished.append(SessionSaver.Unfinished(note: pendingDrawBackup, capture: nil))
        }
        if let movingDrawBackup {
            unfinished.append(SessionSaver.Unfinished(note: movingDrawBackup, capture: nil))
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
        let id = SessionStore.newID()
        pendingRestores[id] = PendingRestore(record: record, keepsCreated: false)
        _ = store.start(id: id, client: "You", url: record.pageURL.flatMap(URL.init(string:)), isLocal: true)
    }

    /// The session on screen takes a saved session's notes, in their order, and its page in
    /// Tilde's browser.
    func replaceDrafts(with record: SessionRecord) {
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
        pendingRestores[record.id] = PendingRestore(record: record, keepsCreated: true)
        _ = store.start(id: record.id, client: record.client, node: record.node, url: record.pageURL.flatMap(URL.init(string:)))
        return true
    }

}
