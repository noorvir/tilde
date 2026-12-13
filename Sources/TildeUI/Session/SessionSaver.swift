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
    /// Active session ID, used to prune completed session metadata once pending saves drain.
    private var activeSessionID: String?
    /// Per-session monotonic save revision; only the latest revision prunes removed PNGs.
    private var revisions: [String: Int] = [:]
    /// Latest saved note IDs per session so slow captures for deleted notes are discarded.
    private var latestNoteIDs: [String: Set<UUID>] = [:]
    /// Per-note monotonic forget revision (kept per session until its pending saves finish).
    private var imageRevisions: [String: [UUID: Int]] = [:]
    /// Sessions with record changes whose removed PNGs still need pruning by the latest save.
    private var needsPrune: Set<String> = []
    /// Number of in-flight image-save tasks per session, for pruning metadata on drain.
    private var pendingCounts: [String: Int] = [:]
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
        sessionRun += 1
        activeSessionID = nil
        lastSavedRecord = nil
        savedImageNames = []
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
        guard id != activeSessionID, (pendingCounts[id] ?? 0) == 0 else {
            return
        }
        revisions.removeValue(forKey: id)
        latestNoteIDs.removeValue(forKey: id)
        imageRevisions.removeValue(forKey: id)
        needsPrune.remove(id)
        pendingCounts.removeValue(forKey: id)
    }

    /// Removes a note's saved images from disk and from the in-memory cache so the next save
    /// writes the replacement pictures.
    func forgetImages(of note: UUID, in id: String) {
        imageRevisions[id, default: [:]][note, default: 0] += 1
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
        activeSessionID = record.id
        if !isSameAsLast {
            needsPrune.insert(record.id)
        }
        let archive = self.archive
        let run = sessionRun
        let revision = (revisions[record.id] ?? 0) + 1
        revisions[record.id] = revision
        let noteIDs = record.notes.map(\.id)
        latestNoteIDs[record.id] = Set(noteIDs)
        let sessionRevs = imageRevisions[record.id] ?? [:]
        let capturedImageRevisions = Dictionary(noteIDs.map { ($0, sessionRevs[$0] ?? 0) }, uniquingKeysWith: { first, _ in first })
        let token = UUID()
        pendingCounts[record.id, default: 0] += 1
        let task = Task { [weak self] in
            defer {
                if let self {
                    self.pendingImageSaves.removeValue(forKey: token)
                    self.pendingCounts[record.id, default: 1] -= 1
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
            let liveNotes = self?.latestNoteIDs[record.id]
            let liveRevs = self?.imageRevisions[record.id] ?? [:]
            var images: [String: Data] = [:]
            for item in staged {
                if let self, (liveRevs[item.noteID] ?? 0) != capturedImageRevisions[item.noteID] {
                    _ = self
                    continue
                }
                if let liveNotes, !liveNotes.contains(item.noteID) {
                    continue
                }
                if !liveSaved.contains(item.key) {
                    images[item.key] = item.data
                }
            }
            let isLatest = self?.revisions[record.id] == revision
            let shouldPrune = isLatest && (self?.needsPrune.contains(record.id) ?? !isSameAsLast)
            if !images.isEmpty || shouldPrune {
                archive.saveImages(images, of: record.id, notes: shouldPrune ? noteIDs : nil)
                if shouldPrune {
                    self?.needsPrune.remove(record.id)
                }
                if let self, self.sessionRun == run, !images.isEmpty {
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
        let notes = snapshot.drafts.map { draft in
            SessionRecord.Note(
                id: draft.id, comment: draft.annotation.comment, target: draft.annotation.target, frame: draft.annotation.frame,
                marker: draft.marker, chip: draft.chip, anchor: draft.anchor, isUnfinished: draft.isUnfinished ? true : nil
            )
        } + snapshot.unfinished.map(\.note)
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
        record.notes.compactMap { note in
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
