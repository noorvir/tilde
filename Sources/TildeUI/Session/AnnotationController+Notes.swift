import TildeCore
import AppKit
import os

extension AnnotationController {
    // MARK: - Recording

    /// What Record records: the chosen source, or the screen with the HUD when there is none.
    var clipSource: RecordingSource {
        scope.source ?? .screen(hud.display ?? CGMainDisplayID())
    }

    var isAreaClipSource: Bool {
        if case .area = clipSource {
            return true
        }
        return false
    }

    /// The icon of the app whose window Record records; nil for a screen or a phone.
    var clipSourceAppIcon: NSImage? {
        guard case .window(let window) = clipSource else {
            return nil
        }
        return appIcon(window.pid)
    }

    /// The name of what Record records, such as "Studio Display", for the HUD.
    var clipSourceName: String {
        switch clipSource {
        case .screen(let display): screenName(display)
        case .area(let area): "Area \(Int(area.rect.width.rounded()))×\(Int(area.rect.height.rounded()))"
        case .window(let window): scope.name ?? window.app
        case .phone(let phone): phone.name
        }
    }

    func startClip() {
        guard case .starting(let operation) = recording, let session else {
            return
        }
        var source = clipSource
        if case .area(let area) = source, let valid = ScreenArea.resolve(area, in: activeDisplays()), valid != area {
            scope.set(.area(valid))
            source = .area(valid)
        }
        // The clip belongs to the session: it is in its folder, and goes with it.
        clips.start(
            source, windowName: scope.name, into: archive.newClip(in: session.id), browserWindow: browser.windowNumber, microphone: camera.microphone,
            recordsCamera: camera.isShowing, operation: operation
        )
    }

    /// A stopped clip goes to the list, and the preview opens on it once the flow is done with
    /// the stop.
    func keepClip(_ draft: Draft) {
        let sessionID = session?.id
        drafts.append(draft)
        pendingClipPreview = true
        Task { @MainActor in
            defer { self.pendingClipPreview = false }
            guard self.session?.id == sessionID,
                  self.drafts.contains(where: { $0.id == draft.id })
            else {
                return
            }
            self.onboarding.did(.clipSaved)
            guard self.isRecordMode, !self.isDrawing, !self.drawLifecycle.hasQueuedEdit else {
                return
            }
            self.preview(draft.id)
        }
    }

    // MARK: - Saved videos

    /// The camera file recorded beside a clip's video, if any.
    func cameraTrack(of video: URL) -> URL? {
        let file = ClipRecorder.cameraFile(of: video)
        return FileManager.default.fileExists(atPath: file.path) ? file : nil
    }

    /// Where a clip's parts go on its saved video; a clip starts with the last background
    /// chosen, and its camera in the bottom-left corner.
    func layout(of video: URL) -> ClipLayout {
        if let layout = layouts[video] {
            return layout
        }
        var layout = ClipLayout(background: backgrounds.last)
        if cameraTrack(of: video) != nil {
            layout.cameraCenter = CGPoint(x: 0.16, y: 0.74)
            layout.cameraShape = camera.shape
        }
        return layout
    }

    func setLayout(_ layout: ClipLayout, of video: URL) {
        layouts[video] = layout
        backgrounds.remember(layout.background)
    }


    // MARK: - Comments

    /// Opens the comment box for a new target and starts its screenshots.
    func openComposer(_ note: NewNote) {
        // The session may have moved on while the target was picked: then nothing opens.
        var isShown = false
        dispatch(.openComment, with: [.showComment: { [self] in
            isShown = true
            showComposer(note)
        }])
        if !isShown {
            note.captureTask?.cancel()
            note.enrichment?.cancel()
            drawing.panel.remove(note.drawingIDs)
        }
    }

    func showComposer(_ note: NewNote) {
        let pending = Pending(note, browser: browser, withContext: session?.capturesContext ?? false)
        hover = nil
        if let window = note.window, let page = pending.page {
            browserOffer.consider(window, page: page)
        }
        log.notice("comment opened for \(note.chip, privacy: .public)")
        commentBox.open(pending)
    }

    /// Opens the same native comment panel for an individual wireframe component.
    func openComponentComment(_ target: DrawingCanvas.ComponentCommentTarget) {
        if commentBox.isOpen {
            dispatch(.clickAway)
            if commentBox.isOpen {
                return
            }
        }
        dispatch(.openComment, with: [.showComment: { [self] in
            hover = nil
            log.notice("component comment opened for \(target.chip, privacy: .public)")
            commentBox.open(CommentBox.WireframeComponent(
                group: target.group, chip: target.chip, existingComment: target.comment, rect: target.rect
            ))
        }])
    }

    /// Puts the open comment in the list as a new note, or saves it on a wireframe component.
    func saveComment() {
        let comment = commentBox.text.trimmingCharacters(in: .whitespacesAndNewlines)
        if let component = commentBox.wireframeComponent {
            log.notice("component comment saved (\(comment.count) characters)")
            drawing.panel.setComponentComment(group: component.group, text: comment)
            hideComposer()
            return
        }
        guard let pending = commentBox.pending else {
            return
        }
        log.notice("comment submitted (\(comment.count) characters)")
        add(pending, comment: comment)
        hideComposer()
        onboarding.did(.noteSaved)
    }

    /// A new note in the list; its pictures join it once they are made. `isUnfinished`: a
    /// draft without its comment, which the preview finishes.
    @discardableResult
    func add(_ pending: Pending, comment: String, isUnfinished: Bool = false) -> Draft.ID {
        let capture = drawing.finish(pending, windowFrame: pending.sourceWindow.flatMap { tracker.windowFrames[$0] })
        var draft = Draft(pending, comment: comment, capture: capture)
        draft.isUnfinished = isUnfinished
        drafts.append(draft)
        if let tracked = pending.tracked {
            tracker.follow(draft.id, element: tracked)
        }
        if let enrichment = pending.enrichment {
            Task { [id = draft.id] in
                let completed = await enrichment.value
                guard let index = drafts.firstIndex(where: { $0.id == id }) else {
                    return
                }
                let current = drafts[index].annotation
                drafts[index].annotation = Annotation(
                    id: current.id, comment: current.comment, target: .element(completed.element), frame: current.frame,
                    image: current.image, contextImage: current.contextImage
                )
                if !completed.isWholeWindow, let tracked = completed.tracked {
                    tracker.follow(id, element: tracked)
                }
            }
        }
        Task { [id = draft.id] in
            let captures = await capture.value
            guard let index = drafts.firstIndex(where: { $0.id == id }) else {
                return
            }
            let current = drafts[index].annotation
            drafts[index].annotation = Annotation(
                id: current.id, comment: current.comment, target: current.target, frame: current.frame,
                image: captures.image, contextImage: captures.contextImage
            )
        }
        return draft.id
    }

    /// The preview's Delete button, Delete and Backspace ask first, for a note and for a clip
    /// alike.
    func askToDelete(_ id: Draft.ID) {
        deleteAsked = id
        dispatch(.requestDeleteNote)
    }

    func deleteDraft(_ id: Draft.ID) {
        dispatch(.deleteNote, with: [.deleteNote: { [self] in
            removeDraft(id)
        }])
    }

    func removeDraft(_ id: Draft.ID) {
        if previewCard.id == id {
            previewCard.step(1, in: drafts)
            if previewCard.id == id {
                dispatch(.closePreview)
            }
        }
        drafts.filter { $0.id == id }.forEach(ClipRecorder.deleteVideo)
        drafts.removeAll { $0.id == id }
        if let session {
            saver.forgetImages(of: id, in: session.id)
        }
    }

    /// Discards the open comment's data, including a new target's capture.
    func discardComposer() {
        if let pending = commentBox.pending {
            pending.capture.cancel()
            pending.enrichment?.cancel()
            drawing.panel.remove(pending.drawingIDs)
        }
        log.notice("comment discarded")
        hideComposer()
    }

    func hideComposer() {
        commentBox.close()
        drawing.panel.endEditing()
        if isDrawing {
            drawing.panel.resumeDrawing()
            return
        }
        // Keep the canvas visible while untaken shapes or an active capture still need it.
        if !drawing.panel.hasGroup && drawLifecycle.keeping == nil {
            drawing.panel.hide()
        }
        makeOverlayKey()
    }

    /// A key in a note's comment field: the note takes the text when typing pauses.
    func updateCommentSoon(_ id: Draft.ID, _ comment: String) {
        guard canEditNotes else {
            return
        }
        typedComments.typed(id, comment)
    }

    func saveTypedComments() {
        for (id, comment) in typedComments.take() {
            updateComment(id, comment)
        }
    }

    func updateComment(_ id: Draft.ID, _ comment: String) {
        dispatch(.editNote, with: [.editNote: { [self] in
            if let index = drafts.firstIndex(where: { $0.id == id }) {
                drafts[index].annotation.comment = comment
                // A recovered drawing draft is finished by its comment; a wireframe draft stays
                // unfinished until saved in Draw or Done.
                if !drafts[index].isWireframe, !comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    drafts[index].isUnfinished = false
                }
            }
        }])
    }

    // MARK: - Preview

    /// Opens the preview card on a draft. Closes an open comment box first.
    func preview(_ id: Draft.ID) {
        guard drafts.contains(where: { $0.id == id }) else {
            return
        }
        if commentBox.isOpen {
            dispatch(.clickAway)
            if commentBox.isOpen {
                return
            }
        }
        dispatch(.openPreview, with: [.showPreview: { [self] in
            hover = nil
            previewCard.open(id, in: drafts)
        }])
    }

    func hidePreview() {
        previewCard.close()
        makeOverlayKey()
    }
}
