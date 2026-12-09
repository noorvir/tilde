import TildeCore
import AppKit
import os

extension AnnotationController {
    // MARK: - Windows and the keyboard

    /// The HUD goes in the browser's toolbar while the session is limited to the browser, and
    /// floats over the screen otherwise.
    func placeHUD() {
        guard session != nil, isOpen else {
            return
        }
        hud.place(inBrowser: scope.isBrowser, isPicking: isPickingWindow)
    }

    func toggleList() {
        if scope.isBrowser {
            browser.showsNotes.toggle()
        } else {
            hud.showsList.toggle()
        }
    }

    /// Opens the browser's notes panel with a note selected, such as from its card on the page.
    func showNoteInPanel(_ id: Draft.ID) {
        browser.showsNotes = true
        browser.selectedNote = id
    }

    /// One overlay per screen above everything, or one on the scoped window just above it.
    /// While choosing a source, every screen has one.
    func layoutOverlays() {
        let isNew = overlays.layout(on: isPickingWindow ? nil : scope.window)
        if isNew {
            applyPause()
        }
    }

    /// Puts the overlays in step with `overlayTakesInput`, and lets the pointer through them
    /// while the tool is down; without input, nothing is hovered and a pick in progress is
    /// dropped.
    func updateOverlayInput() {
        let takesInput = overlayTakesInput && !isToolDown
        overlays.takesInput = takesInput
        if !takesInput {
            hoverPicker.stop()
        }
    }

    /// Puts the overlays in step with the pause state; every start, resume and scope change
    /// goes through here. Resuming puts the overlay back above its window, which a click in
    /// that window (such as on the browser's Annotate button) raised over it.
    func applyPause() {
        if pauses.isEmpty {
            notices.clearPause()
        }
        hoverPicker.logNext()
        log.notice("annotating \(self.pauses.isEmpty ? "on" : "paused", privacy: .public) (\(String(describing: self.pauses), privacy: .public), overlays \(self.overlays.count))")
        hover = nil
        if isDrawing {
            drawing.setPaused(!pauses.isEmpty)
            // The canvas takes the keyboard when it resumes; an open comment keeps it.
            if pauses.isEmpty, commentBox.pending != nil {
                commentBox.focus()
            }
        }
        overlays.orderAbove(scope.window?.number)
        makeOverlayKey()
    }

    /// The overlays cover every screen while choosing, and the floating HUD shows the picker.
    func pickingChanged() {
        guard isOpen, !overlays.isEmpty else {
            return
        }
        layoutOverlays()
        placeHUD()
        makeOverlayKey()
    }

    /// A click on the floating HUD gives Tilde the keyboard, so Esc and ↩ reach it next: the
    /// overlay, or in Draw and Wireframe the canvas, which has their keys. The HUD is a
    /// non-activating panel: without this, keys stay with the app in front.
    func takeKeyboard() {
        // An inactive session is active again, as with the start shortcut, whose rule then
        // calls this again. The HUD's controls are off until then, so the click does no more.
        if isInactive {
            dispatch(.startShortcut)
            return
        }
        guard session != nil else {
            return
        }
        // Before Tilde comes forward: macOS shows a Space with a window of the app it activates.
        overlays.moveToShownSpace()
        // In recording mode the overlay takes the keys (Space records) without Tilde coming
        // forward: an app that is not active shows no hover effects in the clip.
        if recording != nil {
            overlays.makeKey()
            return
        }
        keyboardTurn += 1
        NSApp.activate(ignoringOtherApps: true)
        // An open comment box takes the typing, as before the session went inactive.
        if commentBox.pending != nil {
            commentBox.focus()
        } else if !focusCanvas() {
            overlays.makeKey()
        }
    }

    /// The user's app takes the keyboard from Tilde's key window. Tilde has it in one of two
    /// ways, and macOS gives it back in a different way for each:
    /// - A key panel over the app in front, as at a session's start: Tilde steps back. A
    ///   request to bring that app forward does nothing, as it is in front already.
    /// - Tilde itself in front, as after a click on the HUD or the start shortcut: the last
    ///   other app comes forward, which macOS allows only once Tilde yields to it.
    /// The way that fits is tried first, and the other one if a window of Tilde still has the
    /// keyboard after it.
    func giveKeyboardToOtherApp() {
        // A window of Tilde that is not the session's has the keyboard, such as Tilde's
        // browser or Settings: it keeps it, and no other app comes in front of it.
        if let key = NSApp.keyWindow, !(key is FloatingPanel) {
            return
        }
        keyboardTurn += 1
        let front = NSWorkspace.shared.frontmostApplication
        let isOtherAppInFront = front.map { $0 != .current && $0.isActive } ?? false
        let other = lastOtherApp.flatMap { $0.isTerminated ? nil : $0 } ?? (front == .current ? nil : front) ?? Self.appOfTopWindow()
        let ways: [KeyboardReturn] = isOtherAppInFront ? [.stepBack, .bringForward] : [.bringForward, .stepBack]
        returnKeyboard(ways, to: other)
    }

    /// The app of the window on top of the others, apart from Tilde's: for when no app came
    /// forward since Tilde started.
    private static func appOfTopWindow() -> NSRunningApplication? {
        let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] ?? []
        for window in windows where window[kCGWindowLayer] as? Int == 0 {
            if let pid = window[kCGWindowOwnerPID] as? pid_t, pid != getpid(), let app = NSRunningApplication(processIdentifier: pid) {
                return app
            }
        }
        return nil
    }

    /// Tilde has a key window, or is the app in front with none, as after its comment box,
    /// which brought it forward, left the screen: then no app has the keyboard.
    private var hasKeyboardStill: Bool {
        NSApp.keyWindow != nil || NSWorkspace.shared.frontmostApplication == .current
    }

    private enum KeyboardReturn: String {
        case stepBack, bringForward
    }

    private func returnKeyboard(_ ways: [KeyboardReturn], to other: NSRunningApplication?) {
        guard let way = ways.first, hasKeyboardStill else {
            return
        }
        let turn = keyboardTurn
        switch way {
        case .stepBack:
            NSApp.deactivate()
        case .bringForward:
            if let other {
                NSApp.yieldActivation(to: other)
                other.activate()
            }
        }
        // macOS takes the keyboard away a moment later, or not at all.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
            MainActor.assumeIsolated {
                // Not once the keyboard changed hands again.
                guard let self, self.keyboardTurn == turn else {
                    return
                }
                let isGiven = !self.hasKeyboardStill
                self.log.notice("keyboard given back by \(way.rawValue, privacy: .public) to \(other?.bundleIdentifier ?? "the app in front", privacy: .public): \(isGiven)")
                self.returnKeyboard(isGiven ? [] : Array(ways.dropFirst()), to: other)
            }
        }
    }

    /// Gives keyboard focus (Esc, ⌘↩) to the overlay under the pointer, unless the comment box
    /// or the preview has it or annotating is paused. In recording mode too, after a source is
    /// chosen, so Space records: the overlay takes keys there but not the pointer.
    func makeOverlayKey() {
        guard overlayTakesInput || recording != nil, commentBox.pending == nil, previewCard.id == nil else {
            return
        }
        if !focusCanvas() {
            overlays.makeKey()
        }
    }

    /// In Draw and Wireframe the canvas, not the overlay, takes the keyboard and so the
    /// pointer's moves: the cursor ring shows at once, and the screen behind shows no hover
    /// highlight. False when the canvas is not open, or is paused.
    @discardableResult
    func focusCanvas() -> Bool {
        guard isDrawing, !isDrawingPaused else {
            return false
        }
        drawing.panel.focus()
        return true
    }

    /// A change of Space, such as to an app in full screen, makes the front app of the new
    /// Space key. Tilde's panels are on every Space: while the session takes the keyboard, the
    /// one that had it takes it back, so Esc and Tilde's keys never reach that app, as on the
    /// Space before.
    func activeSpaceChanged() {
        guard overlayTakesInput else {
            return
        }
        if commentBox.pending != nil {
            commentBox.focus()
        } else if previewCard.id != nil {
            previewCard.focus()
        } else {
            makeOverlayKey()
        }
    }

    // MARK: - Source and scope

    /// The frontmost app changed: pause or resume, and put the overlay back above its window.
    func frontmostAppChanged(to pid: pid_t?) {
        let waits = SessionScope.autoPauses(frontmost: pid, scopePID: scope.window?.pid, ownPID: ProcessInfo.processInfo.processIdentifier)
        if waits != pauses.contains(.otherApp) {
            log.notice("\(waits ? "auto-paused" : "auto-resumed", privacy: .public) for frontmost pid \(pid ?? 0, privacy: .public)")
            dispatch(waits ? .otherAppInFront : .scopeAppInFront)
        }
        overlays.orderAbove(scope.window?.number)
    }

    /// The choice of what the next clip records, in the picker or by a click on screen.
    func choose(_ source: RecordingSource) {
        dispatch(.choose, with: [.applySource: { [self] in
            scope.choose(source)
        }])
        bringSpaceForward(of: source)
    }

    /// A window in full screen on a Space that does not show: its app comes forward with that
    /// Space, so the clip, a capture of the display, has the window.
    private func bringSpaceForward(of source: RecordingSource) {
        guard case .window(let window) = source, !ElementPicker.isOnScreen(window.number),
              let app = NSRunningApplication(processIdentifier: window.pid)
        else {
            return
        }
        ElementPicker.bringToFront(app)
    }

    func openPicker() {
        sourcePicker.tab = .screens
        sourcePicker.openApp = nil
        hover = nil
        sourcePicker.load(browserWindow: browser.windowNumber)
    }

    /// The session has another source: the front app now counts for the new window, and the
    /// overlays and the HUD go where it is.
    func sourceChanged() {
        dispatch(.scopeAppInFront)
        hover = nil
        if isOpen, !overlays.isEmpty {
            layoutOverlays()
        }
        placeHUD()
        saver.saveSoon()
    }

    /// The scoped window was checked: what is on it goes along when it moved.
    func scopeChecked(movedBy delta: CGVector?) {
        guard let window = scope.window else {
            return
        }
        if let delta {
            hover = hover?.moved(by: delta)
        }
        overlays.follow(window)
        if delta != nil {
            tracker.windowMoved()
            clips.follow(windowFrame: window.frame)
        }
    }

    /// The scoped window closed: annotations cover everything again, with no mode on.
    func scopeEnded() {
        dispatch(.windowClosed)
        scope.set(nil)
        notices.show(.windowClosed)
    }

    /// Opens `url` (or just the browser) in Tilde's browser and limits the session to its
    /// window.
    func openBrowser(at url: URL?) {
        browser.show(url)
        // With no page yet, the address field takes the keyboard instead of a blank page.
        if url == nil, !browser.hasPage {
            browser.openLocation(nil)
        }
        scope.limitToBrowser()
    }

    /// The browser accessory bar shows only while annotating outside Tilde's browser, and comes
    /// back there.
    var showsBrowserAccessory: Bool {
        browserOffer.url != nil && !isRecordMode && !isPickingWindow && !hud.isInBrowser
    }

    /// The browser accessory bar's open button: Tilde's browser opens the page and limits the
    /// session to it, as for an agent's start_annotation with a url. The notes stay.
    func openBrowserFromAccessory() {
        guard let url = browserOffer.take() else {
            return
        }
        dispatch(.openBrowser, with: [.openBrowser: { [self] in
            openBrowser(at: url)
        }])
    }

}
