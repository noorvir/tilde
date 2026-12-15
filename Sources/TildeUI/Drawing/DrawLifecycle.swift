import Foundation
import TildeCore

/// Explicit lifecycle state for asynchronous Draw and Wireframe saves, screen moves,
/// crash-recovery autosaves, and pending edit restores.
@MainActor
final class DrawLifecycle {
    struct InFlight {
        let id: UUID
        let task: Task<Void, Never>
        let hasShapes: Bool
        var backup: SessionRecord.Note?
    }

    enum PendingEdit {
        case none
        case waitingForKeep(Task<Void, Never>)
        case awaitingCanvas(Draft.ID)
    }

    /// Increments on Clear All and Restore so in-flight captures never append stale notes.
    private(set) var epoch = 0
    /// Unsaved shapes autosaved after edits pause, for crash recovery.
    private(set) var liveBackup: SessionRecord.Note?
    /// In-flight capture saving Draw/Wireframe shapes on exit or ↩.
    private(set) var keeping: InFlight? {
        didSet {
            if (keeping != nil) != (oldValue != nil) {
                onBusyChanged()
            }
        }
    }
    /// In-flight capture moving Draw's canvas to the pointer's screen.
    private(set) var moving: InFlight? {
        didSet {
            if (moving != nil) != (oldValue != nil) {
                onBusyChanged()
            }
        }
    }
    /// Pending "Edit Drawing" request waiting for a previous capture or clip finalization.
    private(set) var pendingEdit: PendingEdit = .none

    var onBusyChanged: () -> Void = {}

    private let autosaveTimer = Countdown()
    private var liveGeneration = 0

    var pendingNoteCount: Int {
        (keeping?.hasShapes == true ? 1 : 0) + (moving?.hasShapes == true ? 1 : 0)
    }

    var hasPendingWork: Bool {
        autosaveTimer.isPending || keeping != nil || moving != nil
    }

    var hasPendingAutosave: Bool {
        autosaveTimer.isPending
    }

    var hasQueuedEdit: Bool {
        if case .awaitingCanvas = pendingEdit {
            return true
        }
        return false
    }

    var activeTasks: [Task<Void, Never>] {
        [keeping?.task, moving?.task].compactMap { $0 }
    }

    var recoveryBackups: [SessionRecord.Note] {
        [keeping?.backup, moving?.backup, liveBackup].compactMap { $0 }
    }

    // MARK: - Live autosave

    func scheduleAutosave(
        after delay: TimeInterval = 0.5,
        read: @escaping @MainActor (@escaping @MainActor (SessionRecord.Note?) -> Void) -> Void
    ) {
        let generation = liveGeneration
        autosaveTimer.start(delay) { [weak self] in
            guard let self, self.liveGeneration == generation else {
                return
            }
            read { [weak self] backup in
                guard let self, self.liveGeneration == generation else {
                    return
                }
                self.liveBackup = backup
            }
        }
    }

    func flushAutosaveNow() {
        autosaveTimer.runNow()
    }

    @discardableResult
    func takeLiveBackup() -> SessionRecord.Note? {
        autosaveTimer.cancel()
        liveGeneration += 1
        let backup = liveBackup
        liveBackup = nil
        return backup
    }

    // MARK: - In-flight keeping and moving

    func startKeeping(
        hasShapes: Bool = true,
        initialBackup: SessionRecord.Note? = nil,
        onFinished: (@MainActor () -> Void)? = nil,
        operation: @escaping @MainActor (_ token: UUID, _ previous: Task<Void, Never>?) async -> Void
    ) {
        let token = UUID()
        let previous = keeping?.task
        let carriedBackup = initialBackup ?? keeping?.backup
        let carriedShapes = hasShapes || (keeping?.hasShapes == true)
        let task = Task { [weak self] in
            await operation(token, previous)
            guard let self, self.keeping?.id == token else {
                return
            }
            self.keeping = nil
            onFinished?()
        }
        keeping = InFlight(id: token, task: task, hasShapes: carriedShapes, backup: carriedBackup)
    }

    func setKeepingBackup(_ backup: SessionRecord.Note?, for token: UUID) {
        guard keeping?.id == token else {
            return
        }
        keeping?.backup = backup
    }

    func isKeeping(_ token: UUID) -> Bool {
        keeping?.id == token
    }

    func startMoving(
        hasShapes: Bool = true,
        initialBackup: SessionRecord.Note? = nil,
        operation: @escaping @MainActor (_ token: UUID) async -> Void
    ) {
        let token = UUID()
        let task = Task { [weak self] in
            await operation(token)
            guard let self, self.moving?.id == token else {
                return
            }
            self.moving = nil
        }
        moving = InFlight(id: token, task: task, hasShapes: hasShapes, backup: initialBackup)
    }

    func setMovingBackup(_ backup: SessionRecord.Note?, for token: UUID) {
        guard moving?.id == token else {
            return
        }
        moving?.backup = backup
    }

    // MARK: - Pending edit handoff

    func waitForKeepThenEdit(_ operation: @escaping @MainActor () async -> Void) {
        cancelPendingEdit()
        pendingEdit = .waitingForKeep(Task { await operation() })
    }

    func queueEditOnCanvasShow(_ draftID: Draft.ID) {
        cancelPendingEdit()
        pendingEdit = .awaitingCanvas(draftID)
    }

    func takeQueuedEdit() -> Draft.ID? {
        guard case .awaitingCanvas(let id) = pendingEdit else {
            return nil
        }
        pendingEdit = .none
        return id
    }

    func cancelPendingEdit() {
        if case .waitingForKeep(let task) = pendingEdit {
            task.cancel()
        }
        pendingEdit = .none
    }

    // MARK: - Reset

    /// Invalidates in-flight Draw captures, screen moves, edit handoffs, and optionally live autosave.
    func reset(incrementingEpoch: Bool, clearLiveBackup: Bool = true) {
        if incrementingEpoch {
            epoch += 1
        }
        if clearLiveBackup {
            _ = takeLiveBackup()
        }
        cancelPendingEdit()
        keeping?.task.cancel()
        keeping = nil
        moving?.task.cancel()
        moving = nil
    }

    #if DEBUG
    func setLiveBackupForTesting(_ backup: SessionRecord.Note?) {
        liveBackup = backup
    }

    func setKeepingForTesting(_ task: Task<Void, Never>?, hasShapes: Bool = true, backup: SessionRecord.Note? = nil) {
        keeping = task.map { InFlight(id: UUID(), task: $0, hasShapes: hasShapes, backup: backup) }
    }

    func setMovingForTesting(_ task: Task<Void, Never>?, hasShapes: Bool = true, backup: SessionRecord.Note? = nil) {
        moving = task.map { InFlight(id: UUID(), task: $0, hasShapes: hasShapes, backup: backup) }
    }
    #endif
}
