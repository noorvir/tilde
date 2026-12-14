import TildeCore
import AppKit
import os

extension AnnotationController {
    // MARK: - Drawing

    func showCanvas() {
        hover = nil
        if drawing.tool == "wireframe", !wireframes.isOn {
            drawing.setTool("arrow")
        }
        drawing.start()
        updateOverlayInput()
    }

    func setDrawingTool(_ tool: String) {
        if tool == "wireframe", !wireframes.isOn {
            return
        }
        drawing.setTool(tool)
        updateOverlayInput()
        if commentBox.pending != nil {
            commentBox.focus()
        }
    }

    func setDrawingColor(_ color: String) {
        drawing.setColor(color)
        if commentBox.pending != nil {
            commentBox.focus()
        }
    }

    /// Makes a note of what was just drawn (Draw shapes, wireframe components, or both).
    func addDrawingNote() async {
        let sessionID = session?.id
        let generation = flowGeneration
        let replaces = wireframe.shownNote
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        guard let drawn = await drawing.panel.takeNewShapes(), !drawn.ids.isEmpty else {
            if session?.id == sessionID, flowGeneration == generation, commentBox.pending == nil {
                drawing.panel.endEditing()
                if isDrawing, !isDrawingPaused {
                    drawing.panel.resumeDrawing()
                }
            }
            return
        }
        let hasWireframes = DrawingShapes.containsWireframe(drawn.shapes)
        let note: NewNote?
        if hasWireframes {
            note = await wireframe.captureNote(of: drawn)
        } else {
            note = await drawing.note(of: drawn)
        }
        guard let note else {
            drawing.panel.remove(drawn.ids)
            return
        }
        guard session?.id == sessionID else {
            drawing.panel.remove(note.drawingIDs)
            return
        }
        if hasWireframes, let replaces {
            wireframe.shownNote = nil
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
                liveDrawGroup = drawn.map { drawn in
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
                saver.save()
            }
        }
    }

    /// Esc in Draw (with no wireframe components): discards untaken shapes and their crash draft.
    func discardDrawnShapes() {
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        drawing.panel.discardNewShapes()
        saver.save()
    }

    /// Draw ended with shapes or wireframe components that have no comment yet: saves them as a
    /// note with their pictures.
    func keepDrawingDraft(of taken: DrawingPanel.Drawing, replacing replaces: Draft.ID? = nil) async {
        let sessionID = session?.id
        guard sessionID != nil else {
            drawing.panel.remove(taken.ids)
            return
        }
        if DrawingShapes.containsWireframe(taken.shapes) {
            let note = await wireframe.captureNote(of: taken)
            guard session?.id == sessionID else {
                drawing.panel.remove(note.drawingIDs)
                return
            }
            keepWireframe(note, replacing: replaces)
            return
        }
        guard let note = await drawing.note(of: taken), session?.id == sessionID else {
            drawing.panel.remove(taken.ids)
            return
        }
        add(Pending(note, browser: browser, withContext: false), comment: "", isUnfinished: false)
        drawing.panel.remove(note.drawingIDs)
        saver.save()
    }

    /// Draw's canvas is on one screen. The pointer on another screen takes the canvas there, so
    /// that a drag draws on it; shapes with no comment yet stay behind as a note. A wireframe
    /// stays on the window it is on.
    func moveDrawToPointersScreen() {
        let pointer = NSEvent.mouseLocation
        guard isDrawing, !drawing.panel.hasWireframes, pauses.isEmpty, commentBox.pending == nil, movingDraw == nil,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }),
              let from = drawing.panel.activeScreenFrame, from != screen.frame else {
            return
        }
        let sessionID = session?.id
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        movingDraw = Task {
            defer { movingDraw = nil }
            let left = drawing.panel.hasGroup ? await drawing.panel.takeNewShapes() : nil
            if session?.id == sessionID, isDrawing, !drawing.panel.hasWireframes, pauses.isEmpty, commentBox.pending == nil {
                drawing.start()
            }
            if let left, !left.ids.isEmpty {
                if session?.id == sessionID {
                    await keepDrawingDraft(of: left)
                } else {
                    drawing.panel.remove(left.ids)
                }
            }
        }
    }

    /// The shapes of the open comment changed: its data and what its label points to follow.
    func updateEditedDrawing() {
        guard let pending = commentBox.pending, !pending.drawingIDs.isEmpty else {
            return
        }
        let ids = pending.drawingIDs
        Task {
            guard let edit = await drawing.edit(of: ids),
                  var current = commentBox.pending, current.drawingIDs == ids, current.take(edit) else {
                return
            }
            commentBox.pending = current
        }
    }

    // MARK: - Wireframe notes

    @discardableResult
    private func keepWireframe(_ note: NewNote, replacing id: Draft.ID?) -> Draft.ID {
        guard let id, let index = drafts.firstIndex(where: { $0.id == id }) else {
            var new = note
            new.captures = note.captures ?? Captures(image: nil, contextImage: nil)
            let kept = add(Pending(new, browser: browser, withContext: false), comment: "", isUnfinished: false)
            drawing.panel.remove(note.drawingIDs)
            saver.save()
            return kept
        }
        if let session, note.captures != nil {
            saver.forgetImages(of: id, in: session.id)
        }
        drafts[index] = drafts[index].redrawn(as: note)
        drafts[index].isUnfinished = false
        drawing.panel.remove(note.drawingIDs)
        saver.save()
        return id
    }

    /// Restores a wireframe note's shapes in Draw mode so editing replaces that note.
    func editWireframe(_ id: Draft.ID) {
        guard let draft = drafts.first(where: { $0.id == id }), let saved = WireframeMode.Saved(draft) else {
            return
        }
        dispatch(.closePreview)
        if !isDrawing {
            dispatch(.startDrawing)
        }
        if isDrawing {
            if wireframes.isOn {
                setDrawingTool("wireframe")
            }
            wireframe.show(saved, of: draft)
        }
    }
}
