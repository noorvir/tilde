import AppKit
import TildeCore

/// Keeps the saved record of the session on screen current: it saves half a second after a
/// change, every 10 seconds, and before the Mac sleeps. It also turns a saved session back
/// into notes.
@MainActor
final class SessionSaver {
    /// The session on screen as it is now.
    struct Snapshot {
        let session: SessionStore.Session
        let drafts: [Draft]
        /// The page open in Tilde's browser, for a session there.
        let pageURL: String?
        /// The app of the window the session is limited to.
        let scopeApp: String?
        /// Work that is not a note yet, saved as unfinished notes so that a crash keeps it: the
        /// open comment with its typed text, and Draw's shapes with no comment yet.
        var unfinished: [Unfinished] = []
    }

    struct Unfinished {
        let note: SessionRecord.Note
        let capture: Task<Captures, Never>?
    }

    let archive: SessionArchive
    /// What to save; nil with no session on screen.
    var snapshot: () -> Snapshot? = { nil }
    /// While the comment box is open, the save every 10 seconds waits.
    var isHeld = false

    /// When the session on screen started.
    private var created = Date()
    private let saveTime = Countdown()
    private var checkpointTimer: Timer?
    private var sleepObserver: NSObjectProtocol?
    private var lastSavedRecord: SessionRecord?
    private var savedImageNames: Set<String> = []
    /// Increments on every `start`/`stop`, scoping `savedImageNames` to the active run.
    private var sessionRun = 0
    private struct SessionState {
        var latestNoteIDs: Set<UUID> = []
        var imageRevisions: [UUID: Int] = [:]
        var pendingCount = 0
    }

    /// Active session ID, used to prune completed session metadata once pending saves drain.
    private var activeSessionID: String?
    /// Per-session save state, pruned once a session is no longer active and its saves finish.
    private var sessions: [String: SessionState] = [:]
    /// Active image-save tasks tracked for flush-on-quit without blocking independent saves.
    private var pendingImageSaves: [UUID: Task<Void, Never>] = [:]

    var hasPendingImageSave: Bool {
        !pendingImageSaves.isEmpty
    }

    init(archive: SessionArchive) {
        self.archive = archive
    }

    /// Saves a session that started at `created` from now on, until `stop()`.
    func start(created: Date) {
        self.created = created
        let previous = activeSessionID
        activeSessionID = nil
        sessionRun += 1
        lastSavedRecord = nil
        savedImageNames = []
        if let previous {
            pruneSessionStateIfDrained(previous)
        }
        checkpointTimer?.invalidate()
        checkpointTimer = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isHeld else {
                    return
                }
                self.save(skipIfUnchanged: true)
            }
        }
        if sleepObserver == nil {
            sleepObserver = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willSleepNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.save()
                }
            }
        }
    }

    func stop() {
        checkpointTimer?.invalidate()
        checkpointTimer = nil
        saveTime.cancel()
        let finished = activeSessionID
        activeSessionID = nil
        sessionRun += 1
        lastSavedRecord = nil
        savedImageNames = []
        if let finished {
            pruneSessionStateIfDrained(finished)
        }
    }

    private func pruneSessionStateIfDrained(_ id: String) {
        guard id != activeSessionID, (sessions[id]?.pendingCount ?? 0) == 0 else {
            return
        }
        sessions.removeValue(forKey: id)
    }

    /// Removes a note's saved images from disk and from the in-memory cache so the next save
    /// writes the replacement pictures.
    func forgetImages(of note: UUID, in id: String) {
        sessions[id, default: SessionState()].imageRevisions[note, default: 0] += 1
        savedImageNames.remove(SessionArchive.imageName(note))
        savedImageNames.remove(SessionArchive.contextImageName(note))
        archive.forgetImages(of: note, in: id)
    }

    /// Waits for in-flight image-save tasks up to `timeout` (used during quit).
    func flushPendingImageSaves(timeout: Duration = .milliseconds(500)) async {
        let tasks = Array(pendingImageSaves.values)
        guard !tasks.isEmpty else {
            return
        }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            var waiter: Task<Void, Never>?
            var timer: Task<Void, Never>?
            let finish: @MainActor () -> Void = {
                guard !resumed else { return }
                resumed = true
                timer?.cancel()
                waiter?.cancel()
                continuation.resume()
            }
            waiter = Task { @MainActor in
                for task in tasks {
                    await task.value
                }
                finish()
            }
            timer = Task { @MainActor in
                try? await Task.sleep(for: timeout)
                finish()
            }
        }
    }

    /// Saves half a second after the last change, so a burst of changes is one write.
    func saveSoon() {
        guard snapshot() != nil else {
            return
        }
        saveTime.start(0.5) { [weak self] in
            self?.save()
        }
    }

    /// Saves the session on screen with its notes; images follow once their captures are done.
    func save(state: SessionRecord.State = .active, reportFolder: URL? = nil, skipIfUnchanged: Bool = false) {
        guard let snapshot = snapshot() else {
            return
        }
        let record = record(of: snapshot, state: state, reportFolder: reportFolder)
        let isSameAsLast = lastSavedRecord.map { prev in
            var normalized = record
            normalized.updated = prev.updated
            return normalized == prev
        } ?? false
        if skipIfUnchanged, isSameAsLast {
            return
        }
        lastSavedRecord = record
        archive.save(record)
        let noteIDs = record.notes.map(\.id)
        if !isSameAsLast {
            // Prune removed notes' PNGs immediately on the archive queue, never blocked by captures.
            archive.saveImages([:], of: record.id, notes: noteIDs)
            let keptNames = Set(noteIDs.flatMap { [SessionArchive.imageName($0), SessionArchive.contextImageName($0)] })
            savedImageNames.formIntersection(keptNames)
        }
        let previousActive = activeSessionID
        activeSessionID = record.id
        if let previousActive, previousActive != record.id {
            pruneSessionStateIfDrained(previousActive)
        }
        var state = sessions[record.id, default: SessionState()]
        state.latestNoteIDs = Set(noteIDs)
        let capturedImageRevisions = Dictionary(noteIDs.map { ($0, state.imageRevisions[$0] ?? 0) }, uniquingKeysWith: { first, _ in first })
        state.pendingCount += 1
        sessions[record.id] = state

        let archive = self.archive
        let run = sessionRun
        let token = UUID()
        let task = Task { [weak self] in
            defer {
                if let self {
                    self.pendingImageSaves.removeValue(forKey: token)
                    self.sessions[record.id]?.pendingCount -= 1
                    self.pruneSessionStateIfDrained(record.id)
                }
            }
            let alreadySaved = (self?.sessionRun == run) ? (self?.savedImageNames ?? []) : []
            var staged: [(noteID: UUID, key: String, data: Data)] = []
            for draft in snapshot.drafts {
                let imgKey = SessionArchive.imageName(draft.id)
                let ctxKey = SessionArchive.contextImageName(draft.id)
                if alreadySaved.contains(imgKey) && alreadySaved.contains(ctxKey) {
                    continue
                }
                let captures = await draft.capture.value
                if let img = captures.image {
                    staged.append((draft.id, imgKey, img))
                }
                if let ctx = captures.contextImage {
                    staged.append((draft.id, ctxKey, ctx))
                }
            }
            for unfinished in snapshot.unfinished {
                guard let captures = await unfinished.capture?.value else {
                    continue
                }
                let id = unfinished.note.id
                if let img = captures.image {
                    staged.append((id, SessionArchive.imageName(id), img))
                }
                if let ctx = captures.contextImage {
                    staged.append((id, SessionArchive.contextImageName(id), ctx))
                }
            }
            // Re-validate every staged image after all `await`s against per-session revisions
            // (even after `stop()`), deleted notes, and the live saved-name cache.
            let liveSaved = (self?.sessionRun == run) ? (self?.savedImageNames ?? []) : []
            let liveState = self?.sessions[record.id]
            var images: [String: Data] = [:]
            for item in staged {
                if let liveState {
                    if (liveState.imageRevisions[item.noteID] ?? 0) != capturedImageRevisions[item.noteID] {
                        continue
                    }
                    if !liveState.latestNoteIDs.contains(item.noteID) {
                        continue
                    }
                }
                if !liveSaved.contains(item.key) {
                    images[item.key] = item.data
                }
            }
            if !images.isEmpty {
                archive.saveImages(images, of: record.id, notes: nil)
                if let self, self.sessionRun == run {
                    self.savedImageNames.formUnion(images.keys)
                }
            }
        }
        pendingImageSaves[token] = task
    }

    /// Saves what is on screen at once, without images still being captured, such as when
    /// Tilde quits.
    func saveBeforeQuitting() {
        if let snapshot = snapshot() {
            archive.save(record(of: snapshot, state: .active, reportFolder: nil))
        }
        archive.flush()
    }

    private func record(of snapshot: Snapshot, state: SessionRecord.State, reportFolder: URL?) -> SessionRecord {
        let session = snapshot.session
        // An unfinished edit of an existing note (e.g. a restored wireframe being edited)
        // replaces that draft in place rather than writing a duplicate note ID.
        let unfinishedByID = Dictionary(snapshot.unfinished.map { ($0.note.id, $0.note) }, uniquingKeysWith: { _, latest in latest })
        var seen: Set<UUID> = []
        var notes: [SessionRecord.Note] = snapshot.drafts.map { draft in
            seen.insert(draft.id)
            if let replacement = unfinishedByID[draft.id] {
                return SessionRecord.Note(
                    id: replacement.id,
                    comment: replacement.comment.isEmpty ? draft.annotation.comment : replacement.comment,
                    target: replacement.target,
                    frame: replacement.frame,
                    marker: replacement.marker,
                    chip: replacement.chip,
                    anchor: replacement.anchor ?? draft.anchor,
                    isUnfinished: replacement.isUnfinished
                )
            }
            return SessionRecord.Note(
                id: draft.id, comment: draft.annotation.comment, target: draft.annotation.target, frame: draft.annotation.frame,
                marker: draft.marker, chip: draft.chip, anchor: draft.anchor, isUnfinished: draft.isUnfinished ? true : nil
            )
        }
        for item in snapshot.unfinished where seen.insert(item.note.id).inserted {
            notes.append(item.note)
        }
        return SessionRecord(
            id: session.id, created: created, updated: Date(), client: session.client, node: session.node, isLocal: session.isLocal, state: state,
            pageURL: snapshot.pageURL, scopeApp: snapshot.scopeApp, notes: notes, reportFolder: reportFolder?.path
        )
    }

    // MARK: - Saved sessions

    /// Notes of a saved session as drafts, with their saved images.
    /// A recording comes too while its file is there; into another session, the file is
    /// linked into that session's folder, so that each session owns its recordings.
    static func drafts(from record: SessionRecord, archive: SessionArchive, into id: String) -> [Draft] {
        // Deduplicate by note ID (keeping the latest entry) so an older archive with duplicate
        // IDs can never crash unique-keyed note maps on restore.
        var latestIndex: [UUID: Int] = [:]
        for (index, note) in record.notes.enumerated() {
            latestIndex[note.id] = index
        }
        return record.notes.enumerated().compactMap { index, note in
            guard latestIndex[note.id] == index else {
                return nil
            }
            var target = note.target
            if case .recording(let video, let seconds, let source) = note.target {
                guard FileManager.default.fileExists(atPath: video.path) else {
                    return nil
                }
                if record.id != id {
                    target = .recording(video: archive.adopt(video, into: id), seconds: seconds, source: source)
                }
            }
            let images = archive.images(of: note, in: record.id)
            let captures = Captures(image: images.image, contextImage: images.contextImage)
            // The preview and the list show the annotation's own images.
            let annotation = Annotation(
                id: note.id, comment: note.comment, target: target, frame: note.frame, image: images.image, contextImage: images.contextImage
            )
            var draft = Draft(annotation: annotation, marker: note.marker, chip: note.chip, capture: Task { captures }, anchor: note.anchor)
            draft.isRestored = true
            // A comment written before a crash finishes its note, as in the preview; a
            // wireframe only Done finishes.
            let hasComment = !note.comment.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            draft.isUnfinished = note.isUnfinished == true && (draft.isWireframe || !hasComment)
            return draft
        }
    }

    /// Marks an unfinished or cancelled session as restored, so it is not offered again; a
    /// sent one stays sent.
    func markRestored(_ record: SessionRecord) {
        guard record.state != .sent else {
            return
        }
        var old = record
        old.state = .restored
        old.updated = Date()
        archive.save(old)
    }

    /// Keeps an unfinished session in the history as cancelled.
    func discard(_ record: SessionRecord) {
        var old = record
        old.state = .cancelled
        old.updated = Date()
        archive.save(old)
    }
}
