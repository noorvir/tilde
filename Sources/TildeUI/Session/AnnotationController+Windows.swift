import TildeCore
import AppKit
import os

extension AnnotationController {
    // MARK: - Windows and the keyboard

    /// Shows the HUD for the session and tells it whether the session is limited to the browser.
    func placeHUD() {
        guard session != nil, isOpen else {
            return
        }
        hud.place(inBrowser: scope.isBrowser, isPicking: isPickingWindow && !isPickingArea)
    }

    func toggleList() {
        if hud.showsList {
            hud.showsList = false
            return
        }
        if scope.isBrowser, !drafts.contains(where: { $0.anchor == nil }) {
            browser.showsNotes.toggle()
        } else {
            hud.showsList = true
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
            if pauses.isEmpty, commentBox.isOpen {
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

    /// A press on the floating HUD. Avoids activating the app or moving key focus synchronously
    /// during `mouseDown` so SwiftUI buttons on this non-activating panel fire on the first click.
    /// On an inactive HUD, flips inactive state synchronously so the button under the press acts
    /// as on an active HUD, and defers focus changes until release.
    func hudPressed() {
        let wasInactive = isInactive
        if wasInactive {
            dispatch(.activate, with: [.comeForward: {}])
        }
        activeHUDPress = HUDPress(dispatchCount: dispatchCount, wasInactive: wasInactive)
    }

    /// The press ended. After any button action on the HUD runs on release, restores active
    /// keyboard focus to Tilde (so clicking another app later reliably resigns key/active and
    /// turns the HUD inactive), or resumes an inactive session on empty HUD background.
    func hudReleased() {
        guard let press = activeHUDPress else {
            return
        }
        activeHUDPress = nil
        DispatchQueue.main.async { [self] in
            if press.wasInactive, dispatchCount == press.dispatchCount, flow.session?.resumesOnStart == true {
                dispatch(.startShortcut)
                return
            }
            if isRecordMode {
                guard isOpen, !isInactive, recording != nil || isPickingArea, !commentBox.isOpen, previewCard.id == nil else {
                    return
                }
                takeKeyboard()
                return
            }
            guard holdsKeyboard, isOpen, !isInactive else {
                return
            }
            let needsFocus = dispatchCount == press.dispatchCount || NSApp?.isActive != true || NSApp?.keyWindow == nil
            guard needsFocus else {
                return
            }
            // In a session limited to Tilde's browser, the browser's window has the keys, as
            // after a click on its toolbar: the overlay does not take them from it. The canvas
            // and an open comment take them as usual.
            if hud.isInBrowser, !isDrawing, !commentBox.isOpen, previewCard.id == nil, let window = browser.window {
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
                return
            }
            takeKeyboard()
        }
    }

    /// A click on the floating HUD gives Tilde the keyboard, so Esc and ↩ reach it next: the
    /// overlay, or in Draw and Wireframe the canvas, which has their keys. The HUD is a
    /// non-activating panel: without this, keys stay with the app in front.
    func takeKeyboard() {
        // An inactive session is active again, as with the start shortcut, whose rule then
        // calls this again.
        if isInactive {
            dispatch(.startShortcut)
            return
        }
        guard session != nil else {
            return
        }
        // Before Tilde comes forward: macOS shows a Space with a window of the app it activates.
        overlays.moveToShownSpace()
        // In recording mode (including area selection), keep Tilde non-activating and defer key
        // focus to the next turn so HUD button clicks always act on the very first click.
        if recording != nil || isPickingArea {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.isOpen, !self.commentBox.isOpen, self.previewCard.id == nil else {
                    return
                }
                if self.areaSelection.isInteractive {
                    self.areaSelection.makeKey()
                } else if self.recording != nil {
                    self.overlays.makeKey()
                }
            }
            return
        }
        otherApp.keyboardTaken()
        NSApp.activate(ignoringOtherApps: true)
        // An open comment box takes the typing, as before the session went inactive.
        if commentBox.isOpen {
            commentBox.focus()
        } else if areaSelection.isInteractive {
            areaSelection.makeKey()
        } else if !focusCanvas() {
            overlays.makeKey()
        }
    }

    /// Gives keyboard focus (Esc, ⌘↩) to the overlay under the pointer, unless the comment box
    /// or the preview has it or annotating is paused. In recording mode too, after a source is
    /// chosen, so Space records: the overlay takes keys there but not the pointer.
    func makeOverlayKey() {
        guard overlayTakesInput || recording != nil || areaSelection.isInteractive, !commentBox.isOpen, previewCard.id == nil else {
            return
        }
        if areaSelection.isInteractive {
            areaSelection.makeKey()
        } else if !focusCanvas() {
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
        guard overlayTakesInput || areaSelection.isInteractive else {
            return
        }
        if commentBox.isOpen {
            commentBox.focus()
        } else if previewCard.id != nil {
            previewCard.focus()
        } else if areaSelection.isInteractive {
            areaSelection.makeKey()
        } else {
            makeOverlayKey()
        }
    }

    /// Keeps the dimmed screen-area overlay and floating pill in step with the session state:
    /// interactive and adjustable when picking an area or Record-ready on an `.area` source,
    /// click-through with Pause/Stop while recording, and hidden whenever preview/comment/question
    /// is open, the session is inactive, or another source/mode is active.
    func syncAreaOverlay() {
        guard isOpen, !isInactive, !overlays.isEmpty, case .open(let open) = flow.mode,
              open.panel == nil, open.question == nil
        else {
            areaSelection.close()
            return
        }
        switch open.activity {
        case .picking(.area):
            let displays = activeDisplays()
            lastDisplays = displays
            let initial: ScreenArea?
            if case .area(let current) = scope.source {
                initial = ScreenArea.resolve(current, in: displays) ?? ScreenArea.load(from: defaults, displays: displays)
            } else {
                initial = ScreenArea.load(from: defaults, displays: displays)
            }
            areaSelection.present(.selecting(initial))
        case .recording(let clip):
            guard case .area(let area) = clipSource else {
                areaSelection.close()
                return
            }
            switch clip {
            case .ready:
                areaSelection.present(.adjustable(area))
            case .starting:
                areaSelection.present(.recording(area, .starting))
            case .recording:
                areaSelection.present(.recording(area, .recording))
            case .paused:
                areaSelection.present(.recording(area, .paused))
            case .finishing:
                areaSelection.present(.recording(area, .finishing))
            }
        case .annotating, .picking(.onScreen), .picking(.picker):
            areaSelection.close()
        }
    }

    /// Persists an adjusted screen area immediately on mouse-up so Cancel and app restarts keep
    /// the latest position, and updates the active source when already in Record-ready mode.
    func areaSelectionChanged(_ area: ScreenArea) {
        guard isPickingArea || recording == .ready else {
            return
        }
        let displays = activeDisplays()
        lastDisplays = displays
        ScreenArea.save(area, to: defaults, displays: displays)
        guard !isPickingArea, recording == .ready else {
            return
        }
        defaults.set(true, forKey: ScreenArea.usesSavedKey)
        if scope.source != .area(area) {
            scope.set(.area(area))
        }
    }

    /// Starts recording the selected area from either area-picking or Record-ready mode.
    func recordSelectedArea(_ area: ScreenArea) {
        if isPickingArea {
            chooseAndRecord(area)
            return
        }
        commitSavedArea(area)
        dispatch(.record)
    }

    private func commitSavedArea(_ area: ScreenArea) {
        let displays = activeDisplays()
        lastDisplays = displays
        ScreenArea.save(area, to: defaults, displays: displays)
        defaults.set(true, forKey: ScreenArea.usesSavedKey)
        if scope.source != .area(area) {
            scope.set(.area(area))
        }
    }

    /// Leaves area mode cleanly without trapping the user in the dimmed overlay.
    func cancelAreaMode() {
        if isPickingArea {
            // Cancelling "Select screen area" returns to Record-ready without wiping any
            // previously committed area source.
            dispatch(.escape)
            return
        }
        if recording == .ready, isAreaClipSource {
            defaults.set(false, forKey: ScreenArea.usesSavedKey)
            scope.set(nil)
            return
        }
        dispatch(.escape)
    }

    /// Display configuration changed: re-validate any selected recording area against active
    /// displays, preserving display-local coordinates and updating an active stream only when
    /// the area or its display frame actually moved.
    func screensChanged() {
        let previous = lastDisplays
        let displays = activeDisplays()
        lastDisplays = displays
        if !previous.isEmpty, displays == previous {
            return
        }
        if case .area(let area) = scope.source {
            if let valid = ScreenArea.resolve(area, from: previous, to: displays) {
                let areaMoved = valid != area
                if areaMoved {
                    scope.set(.area(valid))
                }
                if let display = displays.first(where: { $0.displayID == valid.displayID }) {
                    let previousDisplay = previous.first(where: { $0.displayID == valid.displayID })
                    if areaMoved || previousDisplay?.frame != display.frame {
                        clips.updateArea(valid, displayFrame: display.frame)
                    }
                }
            } else {
                scope.set(nil)
            }
        } else if isRecordMode, recording == .ready, scope.source == nil,
                  defaults.bool(forKey: ScreenArea.usesSavedKey),
                  let saved = ScreenArea.load(from: defaults, displays: displays)
        {
            scope.set(.area(saved))
        }
        areaSelection.screensChanged(from: previous, to: displays)
        syncAreaOverlay()
        if isOpen, !overlays.isEmpty {
            layoutOverlays()
        }
    }

    // MARK: - Source and scope

    /// The frontmost app changed: pause or resume, and put the overlay back above its window.
    func frontmostAppChanged(to pid: pid_t?) {
        let waits = SessionScope.autoPauses(frontmost: pid, scopePID: scope.window?.pid, ownPID: ProcessInfo.processInfo.processIdentifier)
        if isDispatching || waits != pauses.contains(.otherApp) {
            log.notice("\(waits ? "auto-paused" : "auto-resumed", privacy: .public) for frontmost pid \(pid ?? 0, privacy: .public)")
            dispatch(waits ? .otherAppInFront : .scopeAppInFront)
        }
        overlays.orderAbove(scope.window?.number)
    }

    /// The choice of what the next clip records, in the picker, by area selection, or by a click on screen.
    func choose(_ source: RecordingSource) {
        dispatch(.choose, with: [.applySource: { [self] in
            applyChosenSource(source)
        }])
        bringSpaceForward(of: source)
    }

    /// Applies a selected screen area and immediately starts recording it.
    func chooseAndRecord(_ area: ScreenArea) {
        dispatch(.chooseAndRecord, with: [.applySource: { [self] in
            applyChosenSource(.area(area))
        }])
    }

    private func applyChosenSource(_ source: RecordingSource) {
        onboarding.didChooseSource()
        if case .area(let area) = source {
            let displays = activeDisplays()
            lastDisplays = displays
            ScreenArea.save(area, to: defaults, displays: displays)
            defaults.set(true, forKey: ScreenArea.usesSavedKey)
        } else {
            defaults.set(false, forKey: ScreenArea.usesSavedKey)
        }
        scope.choose(source)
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
        if !isDispatching {
            syncAreaOverlay()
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
        overlays.follow(window, reorder: delta == nil)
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
    /// window. Only a session opens the browser.
    func openBrowser(at url: URL?) {
        guard session != nil else {
            return
        }
        // Check before `show` unparks a parked tab, which starts an async load over about:blank.
        let hadPage = browser.hasPage
        browser.show(url, on: hud.screen)
        // With no page yet, the address field takes the keyboard instead of a blank page.
        if url == nil, !hadPage {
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
