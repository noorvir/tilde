import TildeCore
import AppKit
import os

extension AnnotationController {
    // MARK: - Drawing

    func showCanvas() {
        hover = nil
        drawing.start()
        updateOverlayInput()
        if let pendingID = pendingEditDraft {
            pendingEditDraft = nil
            if let draft = drafts.first(where: { $0.id == pendingID }), let saved = WireframeMode.Saved(draft) {
                restoreSavedDrawing(saved, of: draft)
            }
        }
    }

    func setDrawingTool(_ tool: String) {
        drawing.setTool(tool)
        updateOverlayInput()
        if commentBox.isOpen {
            commentBox.focus()
        }
    }

    func setDrawingColor(_ color: String) {
        drawing.setColor(color)
        if commentBox.isOpen {
            commentBox.focus()
        }
    }

    /// Makes a note of what was just drawn (Draw shapes, wireframe components, or both).
    func addDrawingNote() async {
        let sessionID = session?.id
        let epoch = draftsEpoch
        let generation = flowGeneration
        let replaces = wireframe.shownNote
        let targetWindow = wireframe.trackedWindow
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        guard let drawn = await drawing.panel.takeNewShapes(), !drawn.ids.isEmpty else {
            if session?.id == sessionID, flowGeneration == generation, !commentBox.isOpen {
                drawing.panel.endEditing()
                if isDrawing, !isDrawingPaused {
                    drawing.panel.resumeDrawing()
                }
            }
            return
        }
        wireframe.shownNote = nil
        wireframe.resetWindow()
        let hasWireframes = DrawingShapes.containsWireframe(drawn.shapes)
        let note: NewNote?
        if hasWireframes {
            note = await wireframe.captureNote(of: drawn, window: targetWindow)
        } else {
            note = await drawing.note(of: drawn)
        }
        guard let note else {
            drawing.panel.remove(drawn.ids)
            return
        }
        guard session?.id == sessionID, draftsEpoch == epoch else {
            drawing.panel.remove(note.drawingIDs)
            return
        }
        if let replaces {
            keepWireframe(note, replacing: replaces)
            return
        }
        guard isDrawing, flowGeneration == generation else {
            // Mode switched while taking the shapes: keep them as a note rather than dropping them.
            if hasWireframes {
                keepWireframe(note, replacing: nil)
            } else {
                add(Pending(note, browser: browser, withContext: false), comment: "", isUnfinished: false)
                drawing.panel.remove(note.drawingIDs)
                saver.save()
            }
            return
        }
        openComposer(note)
        if !hasWireframes {
            drawing.panel.editShapes(note.drawingIDs)
        }
    }

    /// Builds a crash-recovery record for untaken Draw/wireframe shapes without taking screenshots.
    func recoveryBackup(for drawn: DrawingPanel.Drawing, id: UUID) -> SessionRecord.Note {
        if DrawingShapes.containsWireframe(drawn.shapes) {
            return wireframe.draftRecord(of: drawn, id: id)
        }
        let center = CGPoint(x: drawn.bounds.midX, y: drawn.bounds.midY)
        let screen = NSScreen.screens.first { $0.frame.flipped.contains(center) }?.frame.flipped ?? drawn.bounds
        return SessionRecord.Note(
            id: id, comment: "", target: .drawing(shapes: DrawingShapes.encode(drawn.shapes, origin: screen.origin, element: nil)),
            frame: drawn.bounds, marker: CGPoint(x: drawn.bounds.maxX, y: drawn.bounds.minY), chip: "Drawing", anchor: nil, isUnfinished: true
        )
    }

    /// Each change to the canvas saves untaken shapes half a second after changes stop, so that a
    /// crash keeps them as an unfinished note in the saved session.
    func drawChanged() {
        guard isDrawing else {
            return
        }
        let token = liveDrawToken
        drawSaveTime.start(0.5) { [weak self] in
            self?.drawing.panel.newShapes { [weak self] drawn in
                guard let self, isDrawing, liveDrawToken == token else {
                    return
                }
                let id = liveDrawGroup?.id ?? wireframe.shownNote ?? UUID()
                liveDrawGroup = drawn.map { self.recoveryBackup(for: $0, id: id) }
                saver.save()
            }
        }
    }

    /// Esc in Draw (with no wireframe components): discards untaken shapes and their crash draft,
    /// cancelling any active Edit Drawing session without deleting the original saved note.
    func discardDrawnShapes() {
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        wireframe.shownNote = nil
        wireframe.hasLoadedShownNote = false
        drawing.panel.cancelPendingRestore()
        drawing.panel.discardNewShapes()
        saver.save()
    }

    /// Draw ended with shapes or wireframe components that have no comment yet: saves them as a
    /// note with their pictures.
    func keepDrawingDraft(
        of taken: DrawingPanel.Drawing,
        replacing replaces: Draft.ID? = nil,
        on targetWindow: ElementPicker.WindowInfo? = nil,
        expectedEpoch: Int? = nil,
        onBeforeCommit: () -> Void = {}
    ) async {
        let sessionID = session?.id
        let epoch = expectedEpoch ?? draftsEpoch
        guard sessionID != nil, draftsEpoch == epoch else {
            drawing.panel.remove(taken.ids)
            return
        }
        if DrawingShapes.containsWireframe(taken.shapes) {
            let note = await wireframe.captureNote(of: taken, window: targetWindow)
            guard session?.id == sessionID, draftsEpoch == epoch else {
                drawing.panel.remove(note.drawingIDs)
                return
            }
            onBeforeCommit()
            keepWireframe(note, replacing: replaces)
            return
        }
        guard let note = await drawing.note(of: taken), session?.id == sessionID, draftsEpoch == epoch else {
            drawing.panel.remove(taken.ids)
            return
        }
        onBeforeCommit()
        if let replaces {
            keepWireframe(note, replacing: replaces)
            return
        }
        add(Pending(note, browser: browser, withContext: false), comment: "", isUnfinished: false)
        drawing.panel.remove(note.drawingIDs)
        saver.save()
    }

    /// Draw's canvas is on one screen. The pointer on another screen takes the canvas there, so
    /// that a drag draws on it; shapes with no comment yet stay behind as a note. A wireframe or
    /// restored drawing being edited stays on its screen.
    func moveDrawToPointersScreen() {
        let pointer = NSEvent.mouseLocation
        guard isDrawing, !drawing.panel.hasWireframes, wireframe.shownNote == nil, !drawing.panel.hasPendingRestore,
              pauses.isEmpty, !commentBox.isOpen, movingDraw == nil,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }),
              let from = drawing.panel.activeScreenFrame, from != screen.frame else {
            return
        }
        let sessionID = session?.id
        let epoch = draftsEpoch
        drawSaveTime.cancel()
        let outgoingBackup = liveDrawGroup
        liveDrawGroup = nil
        liveDrawToken = UUID()
        if let outgoingBackup {
            movingDrawBackup = outgoingBackup
        }
        let token = UUID()
        movingDrawToken = token
        movingDraw = Task {
            defer {
                if movingDrawToken == token {
                    movingDrawBackup = nil
                    movingDraw = nil
                }
            }
            let left = drawing.panel.hasGroup ? await drawing.panel.takeNewShapes() : nil
            if session?.id == sessionID, isDrawing, !drawing.panel.hasWireframes, wireframe.shownNote == nil, pauses.isEmpty, !commentBox.isOpen {
                drawing.start()
            }
            if let left, !left.ids.isEmpty {
                if session?.id == sessionID, draftsEpoch == epoch {
                    if movingDrawToken == token {
                        movingDrawBackup = recoveryBackup(for: left, id: outgoingBackup?.id ?? UUID())
                    }
                    await keepDrawingDraft(of: left, replacing: nil, expectedEpoch: epoch) { [self] in
                        if movingDrawToken == token {
                            movingDrawBackup = nil
                        }
                    }
                } else {
                    drawing.panel.remove(left.ids)
                }
            }
        }
    }

    /// The shape of the open comment changed: its link and the comment box go with it.
    func updateEditedDrawing() {
        guard let ids = commentBox.pending?.drawingIDs, !ids.isEmpty else {
            return
        }
        hover = nil
        Task {
            guard let edit = await drawing.edit(of: ids), var pending = commentBox.pending, pending.drawingIDs == ids, pending.take(edit) else {
                return
            }
            commentBox.follow(pending)
        }
    }

    // MARK: - Wireframe notes

    @discardableResult
    private func keepWireframe(_ note: NewNote, replacing id: Draft.ID?) -> Draft.ID? {
        if let id {
            guard let index = drafts.firstIndex(where: { $0.id == id }) else {
                // Edited note was deleted while capture was in flight; do not resurrect it.
                drawing.panel.remove(note.drawingIDs)
                return nil
            }
            if let session, note.captures != nil {
                saver.forgetImages(of: id, in: session.id)
            }
            tracker.unfollow(id)
            drafts[index] = drafts[index].redrawn(as: note, browser: browser)
            drafts[index].isUnfinished = false
            if let tracked = note.tracked {
                tracker.follow(id, element: tracked)
            }
            drawing.panel.remove(note.drawingIDs)
            saver.save()
            return id
        }
        var new = note
        new.captures = note.captures ?? Captures(image: nil, contextImage: nil)
        let kept = add(Pending(new, browser: browser, withContext: false), comment: "", isUnfinished: false)
        drawing.panel.remove(note.drawingIDs)
        saver.save()
        return kept
    }

    /// Restores a wireframe note's shapes in Draw mode so editing replaces that note.
    func editWireframe(_ id: Draft.ID) {
        guard let draft = drafts.first(where: { $0.id == id }), let saved = WireframeMode.Saved(draft) else {
            return
        }
        editWireframeTask?.cancel()
        editWireframeTask = nil
        if isDrawing, wireframe.shownNote == id {
            dispatch(.closePreview)
            return
        }
        dispatch(.closePreview)
        let sessionID = session?.id
        if isDrawing, drawing.panel.hasGroup || wireframe.shownNote != nil || keepingDraw != nil {
            dispatch(.finishDrawing)
        }
        if let pending = keepingDraw {
            let generation = flowGeneration
            editWireframeTask = Task {
                await pending.value
                guard !Task.isCancelled,
                      session?.id == sessionID,
                      flowGeneration == generation,
                      let fresh = drafts.first(where: { $0.id == id }),
                      let freshSaved = WireframeMode.Saved(fresh)
                else {
                    return
                }
                openWireframeForEditing(freshSaved, of: fresh)
            }
            return
        }
        openWireframeForEditing(saved, of: draft)
    }

    private func openWireframeForEditing(_ saved: WireframeMode.Saved, of draft: Draft) {
        if !isDrawing {
            pendingEditDraft = draft.id
            dispatch(.startDrawing)
            // If `.startDrawing` entered Draw synchronously, `showCanvas()` already restored it.
            // If a clip is still finishing (`then: .switchTo(.draw)`), `pendingEditDraft` stays
            // queued until `showCanvas()` runs after clip finalization.
            return
        }
        if isDrawingPaused {
            dispatch(.resume)
        }
        if isDrawing {
            pendingEditDraft = nil
            restoreSavedDrawing(saved, of: draft)
        }
    }

    private func restoreSavedDrawing(_ saved: WireframeMode.Saved, of draft: Draft) {
        let targetScreen = Self.screen(for: saved, of: draft, picker: picker)
        if let targetScreen, drawing.panel.activeScreenFrame != targetScreen.frame {
            drawing.start(on: targetScreen)
            updateOverlayInput()
        }
        if DrawingShapes.containsWireframe(saved.shapes) {
            setDrawingTool("wireframe")
        } else if drawing.isWireframeTool || drawing.isToolDown {
            setDrawingTool("arrow")
        }
        let originOverride: CGPoint?
        if targetScreen == nil, let activeFrame = (drawing.panel.activeScreenFrame ?? NSScreen.main?.frame ?? NSScreen.screens.first?.frame)?.flipped {
            originOverride = WireframeMode.originOnScreen(for: saved, of: draft, picker: picker, activeScreen: activeFrame)
        } else {
            originOverride = nil
        }
        wireframe.show(saved, of: draft, originOverride: originOverride)
    }

    /// The screen containing `saved`'s restored bounds in Quartz coordinates, or nil when none matches.
    static func screen(for saved: WireframeMode.Saved, of draft: Draft, picker: ElementPicker, screens: [NSScreen] = NSScreen.screens) -> NSScreen? {
        let windowOrigin = saved.isOnWindow ? draft.sourceWindow.flatMap { picker.currentWindow(number: $0)?.frame.origin } : nil
        let origin = windowOrigin ?? saved.origin
        let localBounds = DrawingShapes.bounds(of: saved.shapes)
        let globalBounds = localBounds.offsetBy(dx: origin.x, dy: origin.y)
        let center = CGPoint(x: globalBounds.midX, y: globalBounds.midY)
        return screens.first { $0.frame.flipped.contains(center) }
            ?? screens.first { $0.frame.flipped.intersects(globalBounds) }
    }
}
