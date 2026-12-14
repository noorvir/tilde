@testable import TildeUI
import TildeCore
import Foundation
import Testing

@MainActor
@Suite(.serialized)
struct SessionArchiveTests {
    @Test func aSavedSessionLoadsBackWithItsImages() throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record()
        let note = try #require(record.notes.first)

        archive.save(record)
        archive.saveImages([SessionArchive.imageName(note.id): Data([1, 2, 3])], of: record.id, notes: [note.id])
        archive.flush()

        #expect(archive.record(record.id) == record)
        #expect(archive.all() == [record])
        #expect(archive.images(of: note, in: record.id).image == Data([1, 2, 3]))
        #expect(archive.images(of: note, in: record.id).contextImage == nil)
    }

    /// The archive keeps the sessions it has read, and reads a session again when its file is
    /// another one: saved again, written by something else, or deleted.
    @Test func aSavedSessionIsReadAgainWhenItsFileChanges() throws {
        let archive = Fixtures.archive()
        var record = Fixtures.record(notes: 1)
        archive.save(record)
        #expect(archive.all() == [record])

        record.state = .sent
        archive.save(record)
        #expect(archive.all().map(\.state) == [.sent])

        let file = archive.folder(record.id).appendingPathComponent("session.json")
        let text = try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"sent\"", with: "\"cancelled\"")
        try text.write(to: file, atomically: true, encoding: .utf8)
        #expect(archive.all().map(\.state) == [.cancelled])
        #expect(archive.record(record.id)?.state == .cancelled)

        try FileManager.default.removeItem(at: archive.folder(record.id))
        #expect(archive.all().isEmpty)
        #expect(archive.record(record.id) == nil)
    }

    /// History reads the saved sessions away from the main thread, after a delete in progress.
    @Test func historyShowsTheSessionsThatAreLeft() async throws {
        let archive = Fixtures.archive()
        let kept = Fixtures.record(id: "a1b2c3d4", notes: 1)
        let deleted = Fixtures.record(id: "b1b2c3d4", notes: 1, updated: Date(timeIntervalSince1970: 1_792_000_000))
        archive.save(kept)
        archive.save(deleted)
        let history = HistoryModel(archive: archive)

        history.reload()
        #expect(!history.hasRead)
        try await until { history.records == [kept, deleted] }
        #expect(history.hasRead)

        history.delete(deleted)
        try await until { history.records == [kept] }
    }

    /// A note whose pictures were taken again, such as a wireframe drawn again, has the new
    /// ones: an image on disk is otherwise never written again.
    @Test func aNoteWhosePicturesWereTakenAgainHasTheNewOnes() throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(isLocal: true, notes: 1, pageURL: nil)
        let note = try #require(record.notes.first)
        archive.save(record)
        archive.saveImages([SessionArchive.imageName(note.id): Data([7])], of: record.id, notes: [note.id])
        archive.forgetImages(of: note.id, in: record.id)
        archive.saveImages([SessionArchive.imageName(note.id): Data([9])], of: record.id, notes: [note.id])
        archive.flush()

        #expect(archive.closeUp(of: note, in: record.id) == Data([9]))
    }

    /// The pictures of a comment box that closed, and of no note, go at the next save.
    @Test func picturesOfNoNoteGoAtTheNextSave() throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(isLocal: true, notes: 1, pageURL: nil)
        let note = try #require(record.notes.first)
        let closed = UUID()
        archive.save(record)
        archive.saveImages([SessionArchive.imageName(closed): Data([1]), SessionArchive.contextImageName(closed): Data([2])], of: record.id, notes: [note.id, closed])
        archive.saveImages([SessionArchive.imageName(note.id): Data([7])], of: record.id, notes: [note.id])
        archive.flush()

        #expect(archive.closeUp(of: note, in: record.id) == Data([7]))
        let gone = SessionRecord.Note(id: closed, comment: "", target: note.target, frame: note.frame, marker: note.marker, chip: note.chip, anchor: nil, isUnfinished: nil)
        #expect(archive.closeUp(of: gone, in: record.id) == nil)
    }

    /// Overlapping `SessionSaver.save()` calls serialize image writes so an older slow snapshot
    /// cannot prune a newer note's PNG, and `forgetImages` clears the in-memory saved cache.
    @Test func overlappingSavesPreserveNewerImagesAndForgetRewrites() async throws {
        let archive = Fixtures.archive()
        let saver = SessionSaver(archive: archive)
        let session = Fixtures.session()

        var releaseFirstCapture: CheckedContinuation<Captures, Never>?
        let firstDraft = Draft(
            annotation: Annotation(comment: "first", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task {
                await withCheckedContinuation { continuation in
                    releaseFirstCapture = continuation
                }
            }
        )
        let secondDraft = Draft(
            annotation: Annotation(comment: "second", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task { Captures(image: Data([2]), contextImage: Data([20])) }
        )

        var currentDrafts = [firstDraft]
        saver.snapshot = { SessionSaver.Snapshot(session: session, drafts: currentDrafts, pageURL: nil, scopeApp: nil) }
        saver.start(created: Date())
        saver.save()

        // Second note arrives while the first capture is still in flight.
        currentDrafts = [firstDraft, secondDraft]
        saver.save()

        while releaseFirstCapture == nil {
            await Task.yield()
        }
        releaseFirstCapture?.resume(returning: Captures(image: Data([1]), contextImage: Data([10])))

        await saver.flushPendingImageSaves(timeout: .seconds(2))
        archive.flush()

        let saved = try #require(archive.record(session.id))
        let note1 = try #require(saved.notes.first { $0.id == firstDraft.id })
        let note2 = try #require(saved.notes.first { $0.id == secondDraft.id })
        #expect(archive.closeUp(of: note1, in: session.id) == Data([1]))
        #expect(archive.closeUp(of: note2, in: session.id) == Data([2]))

        // Forgetting a redrawn note's images clears the cache so the replacement image is written.
        saver.forgetImages(of: secondDraft.id, in: session.id)
        let redrawnSecond = Draft(
            annotation: Annotation(id: secondDraft.id, comment: "second-v2", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task { Captures(image: Data([99]), contextImage: Data([99])) }
        )
        currentDrafts = [firstDraft, redrawnSecond]
        saver.save()
        await saver.flushPendingImageSaves(timeout: .seconds(2))
        archive.flush()

        #expect(archive.closeUp(of: note2, in: session.id) == Data([99]))
    }

    /// A slow capture that resolves after `forgetImages` must not write stale bytes or poison
    /// `savedImageNames`, so the replacement save writes the fresh PNG.
    @Test func concurrentForgetDiscardsStaleCaptureAndWritesReplacement() async throws {
        let archive = Fixtures.archive()
        let saver = SessionSaver(archive: archive)
        let session = Fixtures.session()
        let sharedID = UUID()

        var releaseOldCapture: CheckedContinuation<Captures, Never>?
        let oldDraft = Draft(
            annotation: Annotation(id: sharedID, comment: "v1", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task {
                await withCheckedContinuation { continuation in
                    releaseOldCapture = continuation
                }
            }
        )
        let newDraft = Draft(
            annotation: Annotation(id: sharedID, comment: "v2", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task { Captures(image: Data([2]), contextImage: Data([20])) }
        )

        var currentDrafts = [oldDraft]
        saver.snapshot = { SessionSaver.Snapshot(session: session, drafts: currentDrafts, pageURL: nil, scopeApp: nil) }
        saver.start(created: Date())
        saver.save()

        while releaseOldCapture == nil {
            await Task.yield()
        }

        // Redraw forgets images and queues v2 BEFORE v1 capture resolves.
        saver.forgetImages(of: sharedID, in: session.id)
        currentDrafts = [newDraft]
        saver.save()

        releaseOldCapture?.resume(returning: Captures(image: Data([1]), contextImage: Data([10])))

        await saver.flushPendingImageSaves(timeout: .seconds(2))
        archive.flush()

        let saved = try #require(archive.record(session.id))
        let note = try #require(saved.notes.first { $0.id == sharedID })
        #expect(archive.closeUp(of: note, in: session.id) == Data([2]))
    }

    /// Autosaving a live edit of an existing note replaces that note in place by ID, preserving
    /// its comment and never duplicating the ID on disk or during crash recovery.
    @Test func editingDraftDeduplicatesUnfinishedNoteByID() async throws {
        let archive = Fixtures.archive()
        let saver = SessionSaver(archive: archive)
        let session = Fixtures.session()
        let sharedID = UUID()
        let original = Draft(
            annotation: Annotation(
                id: sharedID, comment: "Keep this comment", target: .drawing(shapes: "{\"shapes\":[]}"),
                frame: CGRect(x: 0, y: 0, width: 100, height: 100), image: nil, contextImage: nil
            ),
            marker: .zero, chip: WireframeMode.chip,
            capture: Task { Captures(image: nil, contextImage: nil) }
        )
        let editedNote = SessionRecord.Note(
            id: sharedID, comment: "", target: .drawing(shapes: "{\"shapes\":[{\"type\":\"card\"}]}"),
            frame: CGRect(x: 10, y: 10, width: 120, height: 120), marker: .zero, chip: WireframeMode.chip, anchor: nil, isUnfinished: true
        )
        saver.snapshot = {
            SessionSaver.Snapshot(
                session: session, drafts: [original], pageURL: nil, scopeApp: nil,
                unfinished: [SessionSaver.Unfinished(note: editedNote, capture: nil)]
            )
        }
        saver.start(created: Date())
        saver.save()
        archive.flush()

        let saved = try #require(archive.record(session.id))
        #expect(saved.notes.count == 1)
        #expect(saved.notes.first?.id == sharedID)
        #expect(saved.notes.first?.comment == "Keep this comment")
        if case .drawing(let shapes) = saved.notes.first?.target {
            #expect(shapes == "{\"shapes\":[{\"type\":\"card\"}]}")
        } else {
            Issue.record("expected drawing target")
        }

        let restored = SessionSaver.drafts(from: saved, archive: archive, into: session.id)
        #expect(restored.count == 1)
        #expect(restored.first?.id == sharedID)
    }

    /// A duplicate save queued behind a deletion save still prunes removed notes' PNGs.
    @Test func duplicateSaveAfterDeletionStillPrunesDeletedPNG() async throws {
        let archive = Fixtures.archive()
        let saver = SessionSaver(archive: archive)
        let session = Fixtures.session()

        let kept = Draft(
            annotation: Annotation(comment: "kept", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task { Captures(image: Data([1]), contextImage: nil) }
        )
        let deleted = Draft(
            annotation: Annotation(comment: "deleted", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task { Captures(image: Data([2]), contextImage: nil) }
        )

        var currentDrafts = [kept, deleted]
        saver.snapshot = { SessionSaver.Snapshot(session: session, drafts: currentDrafts, pageURL: nil, scopeApp: nil) }
        saver.start(created: Date())
        saver.save()
        await saver.flushPendingImageSaves(timeout: .seconds(2))
        archive.flush()

        let deletedNote = SessionRecord.Note(id: deleted.id, comment: "deleted", target: .region, frame: .zero, marker: .zero, chip: "Region", anchor: nil, isUnfinished: nil)
        #expect(archive.closeUp(of: deletedNote, in: session.id) == Data([2]))

        // Deletion save immediately followed by an identical non-skipped save.
        currentDrafts = [kept]
        saver.save()
        saver.save()

        await saver.flushPendingImageSaves(timeout: .seconds(2))
        archive.flush()

        #expect(archive.closeUp(of: deletedNote, in: session.id) == nil)
    }

    /// `flushPendingImageSaves` must return at its timeout even if an in-flight capture stalls.
    @Test func flushPendingImageSavesReturnsAtTimeoutWhenCaptureStalls() async {
        let archive = Fixtures.archive()
        let saver = SessionSaver(archive: archive)
        let session = Fixtures.session()

        var releaseStalled: CheckedContinuation<Captures, Never>?
        let stalledDraft = Draft(
            annotation: Annotation(comment: "stalled", target: .region, frame: CGRect(x: 0, y: 0, width: 10, height: 10), image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task {
                await withCheckedContinuation { continuation in
                    releaseStalled = continuation
                }
            }
        )
        defer { releaseStalled?.resume(returning: Captures(image: nil, contextImage: nil)) }

        saver.snapshot = { SessionSaver.Snapshot(session: session, drafts: [stalledDraft], pageURL: nil, scopeApp: nil) }
        saver.start(created: Date())
        saver.save()

        let started = Date()
        await saver.flushPendingImageSaves(timeout: .milliseconds(80))
        let elapsed = Date().timeIntervalSince(started)
        // Return promptly on timeout rather than blocking forever; allow headroom for busy CI runners.
        #expect(elapsed < 5.0)
    }

    /// A redraw of note A while save 1 awaits note B's slow capture must not write stale v1,
    /// and a stalled deleted note must not block a newer save's images or pruning.
    @Test func redrawDuringLaterAwaitAndDeletedStalledNoteDoNotCorruptOrBlock() async throws {
        let archive = Fixtures.archive()
        let saver = SessionSaver(archive: archive)
        let session = Fixtures.session()
        let idA = UUID()

        var releaseSlowB: CheckedContinuation<Captures, Never>?
        let draftAv1 = Draft(
            annotation: Annotation(id: idA, comment: "A-v1", target: .region, frame: .zero, image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task { Captures(image: Data([1]), contextImage: nil) }
        )
        let draftSlowB = Draft(
            annotation: Annotation(comment: "B-slow", target: .region, frame: .zero, image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task {
                await withCheckedContinuation { continuation in
                    releaseSlowB = continuation
                }
            }
        )
        defer { releaseSlowB?.resume(returning: Captures(image: nil, contextImage: nil)) }

        var currentDrafts = [draftAv1, draftSlowB]
        saver.snapshot = { SessionSaver.Snapshot(session: session, drafts: currentDrafts, pageURL: nil, scopeApp: nil) }
        saver.start(created: Date())
        saver.save()

        while releaseSlowB == nil {
            await Task.yield()
        }

        // Redraw A (v2) and delete slow B while save 1 is suspended on B.
        saver.forgetImages(of: idA, in: session.id)
        let draftAv2 = Draft(
            annotation: Annotation(id: idA, comment: "A-v2", target: .region, frame: .zero, image: nil, contextImage: nil),
            marker: .zero, chip: "Region",
            capture: Task { Captures(image: Data([2]), contextImage: nil) }
        )
        currentDrafts = [draftAv2]
        saver.save()

        // Wait for save 2 to write A-v2 WHILE save 1 is still stalled on deleted B.
        let noteB = SessionRecord.Note(id: draftSlowB.id, comment: "B-slow", target: .region, frame: .zero, marker: .zero, chip: "Region", anchor: nil, isUnfinished: nil)
        let savedMid = try #require({ () -> SessionRecord? in archive.flush(); return archive.record(session.id) }())
        let noteA = try #require(savedMid.notes.first { $0.id == idA })
        for _ in 0..<50 {
            archive.flush()
            if archive.closeUp(of: noteA, in: session.id) == Data([2]) {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(archive.closeUp(of: noteA, in: session.id) == Data([2]))
        #expect(archive.closeUp(of: noteB, in: session.id) == nil)

        // Release save 1 AFTER v2 is already on disk; save 1 must drop both stale A-v1 and deleted B.
        releaseSlowB?.resume(returning: Captures(image: Data([9]), contextImage: nil))
        releaseSlowB = nil

        await saver.flushPendingImageSaves(timeout: .seconds(2))
        archive.flush()

        #expect(archive.closeUp(of: noteA, in: session.id) == Data([2]))
        #expect(archive.closeUp(of: noteB, in: session.id) == nil)
    }

    @Test func restoredNotesHaveTheirSavedImages() async throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(isLocal: true, notes: 1, pageURL: nil)
        let note = try #require(record.notes.first)
        archive.save(record)
        archive.saveImages([SessionArchive.imageName(note.id): Data([7]), SessionArchive.contextImageName(note.id): Data([8])], of: record.id, notes: [note.id])
        archive.flush()

        let drafts = SessionSaver.drafts(from: record, archive: archive, into: record.id)

        // The preview and the list read the annotation's images; the report reads the captures.
        #expect(drafts.first?.annotation.image == Data([7]))
        #expect(drafts.first?.annotation.contextImage == Data([8]))
        let captures = await drafts.first?.capture.value
        #expect(captures?.image == Data([7]))
    }

    @Test func savingReplacesTheFileWholeAndLeavesNoTemporaryFiles() throws {
        let archive = Fixtures.archive()
        var record = Fixtures.record()
        archive.save(record)
        record.notes[0].comment = "Changed"
        record.state = .sent
        archive.save(record)
        archive.flush()

        #expect(archive.record(record.id)?.notes[0].comment == "Changed")
        #expect(archive.record(record.id)?.state == .sent)
        let files = try FileManager.default.contentsOfDirectory(atPath: archive.folder(record.id).path)
        #expect(files == ["session.json"])
    }

    @Test func pruningKeepsThirtyDaysAndTheLastHundred() {
        let archive = Fixtures.archive()
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        // 105 old sessions and 2 recent ones.
        for index in 0..<105 {
            archive.save(Fixtures.record(id: "old\(index)", updated: now.addingTimeInterval(-40 * 86_400 - Double(index))))
        }
        archive.save(Fixtures.record(id: "new1", updated: now.addingTimeInterval(-60)))
        archive.save(Fixtures.record(id: "new2", updated: now.addingTimeInterval(-86_400)))
        archive.prune(now: now)
        archive.flush()

        let kept = archive.all()
        #expect(kept.count == SessionArchive.keptCount)
        #expect(kept.prefix(2).map(\.id) == ["new1", "new2"])
        #expect(kept.last?.id == "old97")
    }

    @Test func aSessionIsSavedSoonAfterAChange() async throws {
        let archive = Fixtures.archive()
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: archive, defaults: MemoryDefaults())
        await Fixtures.storeUpdated()
        let session = Fixtures.session()
        controller.setStateForTesting(session: session, drafts: Fixtures.drafts(2))

        // Debounced: not at once, but soon after.
        archive.flush()
        #expect(archive.record(session.id) == nil)
        try await until {
            archive.flush()
            return archive.record(session.id) != nil
        }

        let record = try #require(archive.record(session.id))
        #expect(record.state == .active)
        #expect(record.notes.map(\.comment) == Fixtures.drafts(2).map(\.annotation.comment))
    }

    @Test func anUnfinishedSessionCanBeRestoredAfterARestart() async throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(isLocal: true, notes: 3, pageURL: nil)
        archive.save(record)
        archive.flush()

        // Tilde starts again: the session is still marked active, so it is unfinished.
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: archive, defaults: MemoryDefaults())
        await Fixtures.storeUpdated()
        #expect(archive.all().filter { $0.state == .active }.map(\.id) == [record.id])

        controller.restore(record)
        try await until { controller.drafts.count == 3 }

        #expect(controller.drafts.map(\.annotation.comment) == record.notes.map(\.comment))
        #expect(controller.session?.isLocal == true)
        archive.flush()
        #expect(archive.record(record.id)?.state == .restored)
    }

    @Test func aSentSessionCanBeOpenedAgainAndStaysSent() async throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(state: .sent, notes: 2, pageURL: nil)
        archive.save(record)
        archive.flush()
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: archive, defaults: MemoryDefaults())
        await Fixtures.storeUpdated()
        #expect(HistoryModel(archive: archive).canRestore(record))

        controller.restore(record)
        try await until { controller.drafts.count == 2 }

        archive.flush()
        #expect(archive.record(record.id)?.state == .sent)
    }

    @Test func restoringOverNotesOnScreenAsksThenReplacesThem() async throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(state: .cancelled, notes: 3, pageURL: nil)
        archive.save(record)
        archive.flush()
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: archive, defaults: MemoryDefaults())
        await Fixtures.storeUpdated()
        controller.setStateForTesting(session: Fixtures.session(), drafts: Array(Fixtures.drafts(1)))

        controller.restore(record)
        #expect(controller.confirmation == .restore)
        #expect(controller.restoreRecord == record)
        #expect(controller.drafts.count == 1)

        controller.dispatch(.confirm)
        #expect(controller.drafts.map(\.annotation.comment) == record.notes.map(\.comment))
        archive.flush()
        #expect(archive.record(record.id)?.state == .restored)
    }

    @Test func anAgentWaitingForItsSessionGetsItBackWithItsNotes() async throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(client: "Codex", notes: 2, pageURL: nil)
        archive.save(record)
        archive.flush()

        let store = SessionStore()
        let controller = AnnotationController(store: store, browser: BrowserController(), archive: archive, defaults: MemoryDefaults())
        store.reattach = { id, node in controller.reattach(id, node: node) }
        await Fixtures.storeUpdated()

        // Not for an agent on another machine.
        #expect(await store.wait(for: record.id, node: "box", seconds: 0) == nil)

        let state = await store.wait(for: record.id, node: nil, seconds: 0)
        #expect(state != nil)
        #expect(store.session(record.id)?.client == "Codex")
        #expect(store.session(record.id)?.isLocal == false)
        try await until { controller.drafts.count == 2 }
        #expect(controller.session?.id == record.id)

        // Unknown ids, and ids that are not Tilde's, find nothing.
        #expect(await store.wait(for: "0badc0de", node: nil, seconds: 0) == nil)
        #expect(await store.wait(for: "../x", node: nil, seconds: 0) == nil)
    }

    /// A session owns its recordings: restored into another session, a clip is linked into
    /// that session's folder; one gone with its session is left out.
    @Test func aRestoredRecordingBelongsToTheNewSession() throws {
        let archive = Fixtures.archive()
        let clip = try Fixtures.clip(in: archive.newClip(in: "a1b2c3d4"))
        var record = Fixtures.record(notes: 0, pageURL: nil)
        record.notes = [SessionRecord.Note(
            id: clip.id, comment: "", target: clip.annotation.target, frame: clip.annotation.frame, marker: .zero, chip: clip.chip, anchor: nil
        )]

        let drafts = SessionSaver.drafts(from: record, archive: archive, into: "0e0e0e0e")
        let video = try #require(drafts.first.flatMap(Fixtures.video))
        #expect(video.deletingLastPathComponent() == archive.folder("0e0e0e0e"))
        #expect(FileManager.default.fileExists(atPath: video.path))

        try FileManager.default.removeItem(at: try #require(Fixtures.video(of: clip)))
        #expect(SessionSaver.drafts(from: record, archive: archive, into: record.id).isEmpty)
    }

    /// Recordings no note has, such as one in progress when Tilde quit, go at launch.
    @Test func pruningDeletesRecordingsNoNoteHas() throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(notes: 1, pageURL: nil)
        archive.save(record)
        archive.flush()
        let orphan = archive.newClip(in: record.id)
        try Data([1]).write(to: orphan)

        archive.prune()
        archive.flush()

        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(archive.record(record.id) != nil)
    }

    /// Recordings an older Tilde kept in ~/.tilde/recordings move into their sessions, and
    /// that folder goes.
    @Test func olderRecordingsMoveIntoTheirSessions() throws {
        let archive = Fixtures.archive()
        let older = FileManager.default.temporaryDirectory.appendingPathComponent("tilde-recordings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
        let clip = try Fixtures.clip(in: older.appendingPathComponent("old.mp4"))
        var record = Fixtures.record(notes: 0, pageURL: nil)
        record.notes = [SessionRecord.Note(id: clip.id, comment: "", target: clip.annotation.target, frame: .zero, marker: .zero, chip: clip.chip, anchor: nil)]
        archive.save(record)
        archive.flush()

        archive.prune(olderClips: older)
        archive.flush()

        let moved = try #require(archive.record(record.id)?.notes.first)
        guard case .recording(let video, _, _) = moved.target else {
            Issue.record("not a recording")
            return
        }
        #expect(video.deletingLastPathComponent() == archive.folder(record.id))
        #expect(FileManager.default.fileExists(atPath: video.path))
        #expect(!FileManager.default.fileExists(atPath: older.path))
    }

    /// Two sessions that share an older recording each get their own; the older folder goes
    /// only then.
    @Test func sessionsSharingAnOlderRecordingEachGetIt() throws {
        let archive = Fixtures.archive()
        let older = FileManager.default.temporaryDirectory.appendingPathComponent("tilde-recordings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
        let clip = try Fixtures.clip(in: older.appendingPathComponent("old.mp4"))
        let note = SessionRecord.Note(id: clip.id, comment: "", target: clip.annotation.target, frame: .zero, marker: .zero, chip: clip.chip, anchor: nil)
        let ids = ["a1b2c3d4", "b1b2c3d4"]
        for id in ids {
            var record = Fixtures.record(id: id, notes: 0, pageURL: nil)
            record.notes = [note]
            archive.save(record)
        }
        archive.flush()

        archive.prune(olderClips: older)
        archive.flush()

        for id in ids {
            let target = try #require(archive.record(id)?.notes.first?.target)
            guard case .recording(let video, _, _) = target else {
                Issue.record("not a recording")
                return
            }
            #expect(video.deletingLastPathComponent() == archive.folder(id))
            #expect(FileManager.default.fileExists(atPath: video.path))
        }
        #expect(!FileManager.default.fileExists(atPath: older.path))
    }

    /// When a session cannot get its own recording, the older one stays where it was, and so
    /// does the folder, for the next launch.
    @Test func anOlderRecordingThatCannotMoveStays() throws {
        let archive = Fixtures.archive()
        let older = FileManager.default.temporaryDirectory.appendingPathComponent("tilde-recordings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
        let clip = try Fixtures.clip(in: older.appendingPathComponent("old.mp4"))
        var record = Fixtures.record(notes: 0, pageURL: nil)
        record.notes = [SessionRecord.Note(id: clip.id, comment: "", target: clip.annotation.target, frame: .zero, marker: .zero, chip: clip.chip, anchor: nil)]
        archive.save(record)
        archive.flush()
        // A session folder that cannot take a file, as on a full disk.
        let folder = archive.folder(record.id)
        try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: folder.path) }

        archive.prune(olderClips: older)
        archive.flush()

        let target = try #require(archive.record(record.id)?.notes.first?.target)
        guard case .recording(let video, _, _) = target else {
            Issue.record("not a recording")
            return
        }
        #expect(video == older.appendingPathComponent("old.mp4"))
        #expect(FileManager.default.fileExists(atPath: video.path))
    }

    /// A session that cannot be read may have an older recording: the older folder stays.
    @Test func anUnreadableSessionKeepsTheOlderRecordings() throws {
        let archive = Fixtures.archive()
        let older = FileManager.default.temporaryDirectory.appendingPathComponent("tilde-recordings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: older, withIntermediateDirectories: true)
        _ = try Fixtures.clip(in: older.appendingPathComponent("old.mp4"))
        let record = Fixtures.record(notes: 0, pageURL: nil)
        archive.save(record)
        archive.flush()
        try Data("{".utf8).write(to: archive.folder(record.id).appendingPathComponent("session.json"))

        archive.prune(olderClips: older)
        archive.flush()

        #expect(FileManager.default.fileExists(atPath: older.appendingPathComponent("old.mp4").path))
    }

    /// History's Copy Report of a sent session is the report it was sent with, whose image
    /// numbers match its folder's files.
    @Test func copyReportReusesTheSentReport() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("tilde-report-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("# The sent report".utf8).write(to: folder.appendingPathComponent("feedback.md"))
        var record = Fixtures.record(notes: 2, pageURL: nil)
        record.reportFolder = folder.path

        #expect(HistoryModel.report(of: record, archive: Fixtures.archive()) == "# The sent report")
    }

    /// Only the owner can open a saved session.
    @Test func savedSessionsArePrivate() throws {
        let archive = Fixtures.archive()
        let record = Fixtures.record(notes: 1, pageURL: nil)
        archive.save(record)
        archive.flush()

        let folder = try FileManager.default.attributesOfItem(atPath: archive.folder(record.id).path)
        let file = try FileManager.default.attributesOfItem(atPath: archive.folder(record.id).appendingPathComponent("session.json").path)
        #expect(folder[.posixPermissions] as? Int == 0o700)
        #expect(file[.posixPermissions] as? Int == 0o600)
    }
}

@MainActor
struct CommentTypingTests {
    @Test func typingDoesNotRedrawTheHUDOrTheOverlay() {
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: Fixtures.archive(), defaults: MemoryDefaults())
        var changes = 0
        let subscription = controller.objectWillChange.sink { changes += 1 }
        controller.commentBox.text = "typed"
        #expect(changes == 0)
        #expect(controller.commentBox.text == "typed")
        subscription.cancel()
    }

    /// A view observes the controller for the flow, the session and the notes, and each part it
    /// shows: a change of a part redraws only the views that observe that part.
    @Test func aPartDoesNotRedrawTheViewsOfTheOtherParts() {
        let controller = AnnotationController(store: SessionStore(), browser: BrowserController(), archive: Fixtures.archive(), defaults: MemoryDefaults())
        var changes = 0
        let subscription = controller.objectWillChange.sink { changes += 1 }
        controller.previewCard.expandedImage = .context
        controller.hud.showsList = true
        controller.notices.show(.windowClosed)
        #expect(changes == 0)
        subscription.cancel()
    }
}
