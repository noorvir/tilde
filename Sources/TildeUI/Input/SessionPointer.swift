import AppKit

/// What the pointer does on the overlay: it highlights the element under it, chooses a
/// source while choosing, and a click or a drag makes a new note. On the drawing canvas, it
/// finds what a shape or a wireframe's component snaps to, and a press opens a note's label.
extension AnnotationController {
    /// While choosing a source, a session limited to a window also takes the other windows.
    func allows(_ point: CGPoint) -> Bool {
        SessionScope.allows(point, scope: isPickingWindow ? nil : scope.window?.frame)
    }

    /// Whether a Quartz point is over the comment box or the preview, which have text fields.
    func isOverTextPanel(_ point: CGPoint) -> Bool {
        commentBox.contains(point.flipped) || previewCard.contains(point.flipped)
    }

    /// Whether an AppKit screen point is over any visible floating Tilde panel at or above the
    /// overlay level (HUD, tour, comment box, preview, or any future overlay-level panel).
    /// Lower-level Tilde windows such as Settings, Setup, toasts, and the camera bubble are
    /// handled in z-order by `WindowStack.isOverTildeWindow(_:)`.
    func isOverTildeChrome(_ appKitPoint: NSPoint) -> Bool {
        let browserWindow = browser.window
        for window in NSApp?.windows ?? [] {
            guard window.isVisible, window.isOnActiveSpace, window.alphaValue > 0.01, !window.ignoresMouseEvents,
                  window.level >= OverlayWindow.overlayLevel,
                  !(window is AnnotationSurface), window !== browserWindow,
                  window.frame.contains(appKitPoint)
            else {
                continue
            }
            if let chrome = window as? TildeChromeWindow {
                if chrome.containsChrome(appKitPoint) {
                    return true
                }
            } else {
                return true
            }
        }
        return false
    }

    /// Whether a Quartz point is over any of Tilde's own UI (HUD, tour, comment box, preview,
    /// camera bubble, toasts, Settings, Setup, or any future Tilde window): never annotated.
    func isOverPanel(_ point: CGPoint) -> Bool {
        isOverTildeChrome(point.flipped) || picker.windows.isOverTildeWindow(point)
    }

    /// Single shared rule for right-clicks across every mode: true only when `point` is over a
    /// Tilde-owned element (chrome, Tilde window, note marker, note card, or canvas item).
    func takesRightClick(at point: CGPoint, isOverNoteCard: Bool = false, isOverCanvasItem: Bool = false) -> Bool {
        RightClickHit(
            isOverTildeChrome: isOverTildeChrome(point.flipped),
            isOverTildeWindow: picker.windows.isOverTildeWindow(point),
            isOverNoteMarker: tracker.label(at: point) != nil,
            isOverNoteCard: isOverNoteCard,
            isOverCanvasItem: isOverCanvasItem
        ).takesRightClick
    }

    func mouseMoved(to point: CGPoint) {
        // In Draw and Wireframe nothing behind the shapes is highlighted.
        if isDrawing {
            hover = nil
            moveDrawToPointersScreen()
            return
        }
        guard !commentBox.isOpen, previewCard.id == nil else {
            return
        }
        hoverPicker.pointerMoved(isOverPanel: isOverPanel(point))
        if hoverPicker.isOverPanel || !allows(point) || tracker.label(at: point) != nil {
            hoverPicker.clear()
            return
        }
        if isPickingWindow {
            hover = isPickingOnScreen ? picker.windowTarget(at: point) : nil
            return
        }

        hoverPicker.pick(at: point)
    }

    /// Picks again under the pointer after the page moved under it, such as on scroll, so the
    /// hover highlight stays on the element.
    func refreshHover() {
        guard hover != nil else {
            return
        }
        mouseMoved(to: NSEvent.mouseLocation.flipped)
    }

    /// Scrolling always goes to the window under the pointer, as if Tilde were not there; the
    /// hover highlight then follows the page. Tilde's browser reports its own scrolling.
    func scroll(_ event: NSEvent, at point: CGPoint) {
        guard let window = picker.window(at: point) else {
            return
        }
        ScrollForwarder.forward(event, at: point, to: window)
        if window.number != browser.windowNumber {
            tracker.scrolled()
            hoverPicker.scrolled()
        }
    }

    func mouseExited() {
        hoverPicker.clear()
    }

    func click(at point: CGPoint) {
        if previewCard.id != nil {
            dispatch(.closePreview)
            return
        }
        if isPickingWindow {
            guard isPickingOnScreen else {
                return
            }
            // A window, or outside windows the screen.
            if let window = picker.window(at: point) {
                choose(.window(window))
            } else if let display = NSScreen.screens.first(where: { $0.frame.contains(point.flipped) })?.displayID {
                choose(.screen(display))
            }
            return
        }
        guard !isOverPanel(point), allows(point) else {
            return
        }
        if commentBox.isOpen {
            dispatch(.clickAway)
            return
        }

        if let existing = hover, existing.frame.contains(point) {
            var note = NewNote(existing, at: point)
            if existing.hoverElement != nil {
                let picker = self.picker
                note.enrichment = Task { await picker.complete(existing) }
            }
            openComposer(note)
            return
        }

        let sessionID = session?.id
        let generation = flowGeneration
        Task {
            let picked = await picker.pick(at: point, in: scope.window)
            guard self.session?.id == sessionID, self.flowGeneration == generation,
                  isOpen, !isDrawing, !isPickingWindow, pauses.isEmpty, !commentBox.isOpen,
                  let picked
            else {
                return
            }
            openComposer(NewNote(picked, at: point))
        }
    }

    func dragEnded(with rect: CGRect) {
        if previewCard.id != nil {
            dispatch(.closePreview)
            return
        }
        // While choosing, only a click chooses.
        if isPickingWindow {
            return
        }
        guard let rect = SessionScope.clamped(rect, scope: scope.window?.frame) else {
            return
        }
        if commentBox.isOpen {
            dispatch(.clickAway)
            return
        }
        let marker = CGPoint(x: rect.maxX, y: rect.minY)
        let window = scope.window ?? picker.window(at: CGPoint(x: rect.midX, y: rect.midY))
        let isOverBrowser = window?.number == browser.windowNumber
        let sessionID = session?.id
        let generation = flowGeneration
        Task {
            let anchor = isOverBrowser ? await browser.regionAnchor(for: rect) : nil
            guard self.session?.id == sessionID, self.flowGeneration == generation,
                  isOpen, !isDrawing, !isPickingWindow, pauses.isEmpty, !commentBox.isOpen
            else {
                return
            }
            openComposer(NewNote(target: .region, frame: rect, marker: marker, chip: "Region", window: window, anchor: anchor))
        }
    }

    // MARK: - The drawing canvas

    /// The pointer moved on the canvas, at a Quartz point: over a note's label nothing snaps;
    /// else wireframe drawing/editing snaps to layout lines.
    func canvasPointerMoved(to point: CGPoint) {
        let isOverLabel = tracker.label(at: point) != nil
        if isOverLabel {
            hover = nil
        }
        if !isOverLabel, drawing.isWireframeTool || drawing.panel.hasWireframes {
            drawing.panel.setOverLabel(false)
            wireframe.pointerMoved(to: point)
            return
        }
        drawing.pointerMoved(isOverLabel: isOverLabel)
    }

    /// A press on the canvas, at a Quartz point. True: it opened the preview of the note
    /// whose label is there, and the canvas does not get it.
    func canvasPressed(at point: CGPoint) -> Bool {
        if commentBox.wireframeComponent != nil || commentBox.pending?.chip == WireframeMode.chip {
            dispatch(.clickAway)
            if commentBox.isOpen {
                commentBox.focus()
            }
            return true
        }
        if drawing.isWireframeTool || drawing.panel.hasWireframes {
            wireframe.pressed(at: point)
        }
        guard let id = tracker.label(at: point) else {
            return false
        }
        preview(id)
        return true
    }
}
