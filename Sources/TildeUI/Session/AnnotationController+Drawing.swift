import TildeCore
import AppKit
import os

extension AnnotationController {
    // MARK: - Drawing

    func showCanvas() {
        hover = nil
        drawing.start()
        updateOverlayInput()
    }

    func setDrawingTool(_ tool: String) {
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

    /// Makes a note of what was just drawn. Nothing drawn: nothing happens.
    func addDrawingNote() async {
        let sessionID = session?.id
        let generation = flowGeneration
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        guard let note = await drawing.takeNote() else {
            if session?.id == sessionID, flowGeneration == generation, commentBox.pending == nil {
                drawing.panel.endEditing()
                if isDrawing, !isWireframe, !isDrawingPaused {
                    drawing.panel.resumeDrawing()
                }
            }
            return
        }
        guard session?.id == sessionID else {
            drawing.panel.remove(note.drawingIDs)
            return
        }
        guard isDrawing, !isWireframe, flowGeneration == generation else {
            // Mode switched while taking the shapes: keep them as an unfinished draft rather than dropping them.
            add(Pending(note, browser: browser, withContext: false), comment: "", isUnfinished: true)
            saver.save()
            return
        }
        openComposer(note)
        drawing.panel.editShapes(note.drawingIDs)
    }

    /// Each change to Draw's shapes saves those with no comment yet, half a second after
    /// changes stop, so that a crash keeps them: the next start has them as a draft note.
    func drawChanged() {
        guard isDrawing, !isWireframe else {
            return
        }
        let token = liveDrawToken
        drawSaveTime.start(0.5) { [weak self] in
            self?.drawing.panel.newShapes { [weak self] drawn in
                guard let self, isDrawing, !isWireframe, liveDrawToken == token else {
                    return
                }
                let id = liveDrawGroup?.id ?? UUID()
                liveDrawGroup = drawn.map { drawn in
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

    /// Esc in Draw: the shapes that no comment has taken yet leave the canvas, and the draft
    /// that a crash would keep of them goes too.
    func discardDrawnShapes() {
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        drawing.panel.discardNewShapes()
        saver.save()
    }

    /// Draw ended with shapes that have no comment yet: they become an unfinished note, which
    /// its comment in the preview finishes. Saved to disk at once. `taken`: the shapes, already
    /// read from the canvas before the live group moved on.
    func keepDrawingDraft(of taken: DrawingPanel.Drawing) async {
        let sessionID = session?.id
        guard sessionID != nil, let note = await drawing.note(of: taken), session?.id == sessionID else {
            return
        }
        add(Pending(note, browser: browser, withContext: false), comment: "", isUnfinished: true)
        saver.save()
    }

    /// Draw's canvas is on one screen. The pointer on another screen takes the canvas there, so
    /// that a drag draws on it; shapes with no comment yet stay behind as an unfinished note.
    /// A wireframe stays on the window it is on.
    func moveDrawToPointersScreen() {
        let pointer = NSEvent.mouseLocation
        guard isDrawing, !isWireframe, pauses.isEmpty, commentBox.pending == nil, movingDraw == nil,
              let screen = NSScreen.screens.first(where: { $0.frame.contains(pointer) }),
              let from = drawing.panel.activeScreenFrame, from != screen.frame else {
            return
        }
        let sessionID = session?.id
        // Clear live Draw recovery state synchronously before moving to the new screen.
        drawSaveTime.cancel()
        liveDrawGroup = nil
        liveDrawToken = UUID()
        movingDraw = Task {
            // The canvas moves at once; the note of the shapes left behind, whose pictures take
            // time, is made after.
            let left = drawing.panel.hasGroup ? await drawing.panel.takeNewShapes() : nil
            if session?.id == sessionID, isDrawing, !isWireframe, pauses.isEmpty, commentBox.pending == nil {
                drawing.start()
                updateOverlayInput()
            }
            if session?.id == sessionID, let left, !left.ids.isEmpty {
                await keepDrawingDraft(of: left)
            }
            movingDraw = nil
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

    // MARK: - Wireframe

    func showWireframe() {
        wireframeActivation = UUID()
        hover = nil
        wireframe.start()
        updateOverlayInput()
        focusCanvas()
    }

    func setWireframeTool(_ tool: String) {
        wireframe.setTool(tool)
        updateOverlayInput()
        focusCanvas()
    }

    /// Done: the components become one note, with no comment box, as each component has its
    /// own comment; or they replace the note that they were shown from. Then the mode ends.
    /// Nothing drawn: the mode only ends.
    func takeWireframe() async {
        let sessionID = session?.id
        let activation = wireframeActivation
        let replaces = wireframe.shownNote
        wireframeSaveTime.cancel()
        let taken = await wireframe.take(replacing: replaces)
        guard session?.id == sessionID else {
            if let taken {
                drawing.panel.remove(taken.note.drawingIDs)
            }
            return
        }
        if let taken {
            keepWireframe(taken.note, replacing: taken.replaces, isUnfinished: false)
        }
        if isWireframe, wireframeActivation == activation {
            dispatch(.wireframeTaken)
        }
    }

    /// The mode ends: the components that Done did not take stay as the wireframe's draft. The
    /// canvas shows them until their pictures are made.
    func keepWireframeAtEnd() {
        let sessionID = session?.id
        let id = wireframe.shownNote
        let previous = keepingWireframe
        let (stream, continuation) = AsyncStream.makeStream(of: NewNote?.self)
        // Must execute synchronously before `wireframe.end()` queues `setWireframe(null)`.
        wireframe.readDraft(taking: true) { note in
            continuation.yield(note)
            continuation.finish()
        }
        keepingWireframe = Task {
            await previous?.value
            var iterator = stream.makeAsyncIterator()
            guard let note = await iterator.next() ?? nil else {
                return
            }
            guard session?.id == sessionID else {
                drawing.panel.remove(note.drawingIDs)
                return
            }
            keepWireframe(note, replacing: id, isUnfinished: true)
        }
    }

    /// Every change to the components saves the wireframe's draft half a second after changes
    /// stop, so that a quit or a crash loses nothing.
    func wireframeChanged() {
        guard isWireframe, !wireframe.isTaking else {
            return
        }
        let sessionID = session?.id
        let activation = wireframeActivation
        wireframeSaveTime.start(0.5) { [weak self] in
            guard let self, self.session?.id == sessionID, isWireframe, !wireframe.isTaking, wireframeActivation == activation else {
                return
            }
            let id = wireframe.shownNote
            wireframe.readDraft { [weak self] note in
                // Done, another note edit, or the mode's end came before the page's answer.
                guard let self, self.session?.id == sessionID, isWireframe, !wireframe.isTaking, wireframeActivation == activation, wireframe.shownNote == id else {
                    return
                }
                // Every component deleted: a draft goes; a sent or finished note waits for Done.
                guard let note else {
                    if let id, let index = drafts.firstIndex(where: { $0.id == id }), drafts[index].isUnfinished {
                        drafts.remove(at: index)
                        if wireframe.shownNote == id {
                            wireframe.shownNote = nil
                        }
                        saver.save()
                    }
                    return
                }
                let kept = keepWireframe(note, replacing: id, isUnfinished: true)
                // The next change updates the same draft, and Done replaces it.
                if wireframe.shownNote == nil {
                    wireframe.shownNote = kept
                }
            }
        }
    }

    /// Keeps the components as a note: `id`'s, drawn again, or a new one. A note that comes
    /// with no pictures keeps the ones it has, or has none until the mode's end makes them.
    /// `isUnfinished`: a draft, which Done finishes. Saved to disk at once.
    @discardableResult
    private func keepWireframe(_ note: NewNote, replacing id: Draft.ID?, isUnfinished: Bool) -> Draft.ID {
        guard let id, let index = drafts.firstIndex(where: { $0.id == id }) else {
            var new = note
            // Without this, the note takes pictures of its own, as a note of an element does.
            new.captures = note.captures ?? Captures(image: nil, contextImage: nil)
            let kept = add(Pending(new, browser: browser, withContext: false), comment: "", isUnfinished: isUnfinished)
            saver.save()
            return kept
        }
        // The note keeps its id, and so the names of its saved pictures: the old ones go.
        if let session, note.captures != nil {
            saver.forgetImages(of: id, in: session.id)
        }
        drafts[index] = drafts[index].redrawn(as: note)
        drafts[index].isUnfinished = isUnfinished
        drawing.panel.remove(note.drawingIDs)
        saver.save()
        return id
    }

    /// Shows a wireframe note's components again, to edit them: Done then replaces that note,
    /// with new pictures, and keeps its comment.
    func editWireframe(_ id: Draft.ID) {
        guard !isWireframe, let draft = drafts.first(where: { $0.id == id }), let saved = WireframeMode.Saved(draft) else {
            return
        }
        dispatch(.closePreview)
        dispatch(.startWireframe)
        if isWireframe {
            wireframe.show(saved, of: draft)
        }
    }

}
