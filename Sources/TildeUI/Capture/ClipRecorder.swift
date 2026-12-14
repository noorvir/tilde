import AppKit
import os
import TildeCore

/// The clip of recording mode: starts the recorder, keeps the clip's clock and what it
/// records, and turns a stopped clip into a draft. The session's flow decides each step; a
/// result that arrives when the flow no longer waits for it is thrown away.
@MainActor
final class ClipRecorder {
    private struct ActiveClip {
        let recorder: ScreenRecorder
        var name: String
        var frame: CGRect
        let cameraFile: URL?
        var isPaused: Bool
    }

    private enum State {
        case idle
        case starting(op: Int, video: URL, cameraFile: URL?, endedEarly: Bool, pendingArea: (localRect: CGRect, frame: CGRect, name: String)?)
        case active(ActiveClip)
        case finishing(op: Int, cameraFile: URL?)
    }

    private static func areaName(displayID: CGDirectDisplayID, rect: CGRect) -> String {
        let display = SourcePickerModel.name(of: displayID)
        return "\(display) area (\(Int(rect.width.rounded())) × \(Int(rect.height.rounded())))"
    }

    /// How long the clip in progress has recorded: `before` seconds until `since`, and on
    /// since then while it records. It changes only with the flow's clip, which redraws the HUD.
    var clock = (since: Date(), before: TimeInterval(0))
    /// Hands a result to the session's flow, with what to do for each effect it may return.
    var dispatch: (SessionFlow.Event, [SessionFlow.Effect: () -> Void]) -> Void = { _, _ in }
    /// Puts a stopped clip in the list.
    var keep: (Draft) -> Void = { _ in }
    /// Records the camera beside a clip, while its bubble shows.
    weak var camera: CameraBubble?

    private var state = State.idle
    private let log = Logger(subsystem: "dev.tilde.app", category: "recording")

    /// Starts recording `source` into `video` for the flow's start `operation`. `windowName`:
    /// the name of a window's app as the HUD shows it. `browserWindow` and `microphone`: as
    /// `ScreenRecorder.start` takes them. `recordsCamera`: the camera goes into a file of its own
    /// beside the video.
    func start(
        _ source: RecordingSource, windowName: String?, into video: URL, browserWindow: Int?, microphone: String?, recordsCamera: Bool, operation: Int
    ) {
        // What the report says the clip shows.
        let name: String
        let frame: CGRect
        switch source {
        case .window(let window):
            name = "\(windowName ?? window.app) window"
            frame = window.frame
        case .screen(let display):
            name = SourcePickerModel.name(of: display)
            frame = NSScreen.screens.first { $0.displayID == display }?.frame.flipped ?? .zero
        case .area(let area):
            name = Self.areaName(displayID: area.displayID, rect: area.rect)
            frame = area.rect
        case .phone(let phone):
            name = phone.name
            frame = .zero
        }
        let sourceEnded: @Sendable () -> Void = { [weak self] in
            Task { @MainActor in
                self?.sourceEnded(video)
            }
        }
        // The camera file takes about a second to start: it starts before the screen does,
        // and Stop cuts off what came before the clip's first frame.
        var startedCamera: URL?
        if recordsCamera, let camera {
            let file = Self.cameraFile(of: video)
            startedCamera = file
            camera.startRecording(to: file)
        }
        let initialAreaLocalRect: CGRect?
        if case .area(let area) = source,
           let display = DisplayBounds.active.first(where: { $0.displayID == area.displayID }),
           let clamped = ScreenArea.clamped(area.rect, to: display.frame)
        {
            initialAreaLocalRect = clamped.offsetBy(dx: -display.frame.minX, dy: -display.frame.minY)
        } else {
            initialAreaLocalRect = nil
        }
        state = .starting(op: operation, video: video, cameraFile: startedCamera, endedEarly: false, pendingArea: nil)
        Task {
            do {
                let started = try await ScreenRecorder.start(
                    source, to: video, browserWindow: browserWindow, microphone: microphone,
                    areaLocalRect: initialAreaLocalRect, onSourceEnded: sourceEnded
                )
                dispatch(.clipStarted(operation), [
                    .adoptClip: { [self] in
                        guard case .starting(let op, let startingVideo, _, let endedEarly, let pendingArea) = state, op == operation, startingVideo == video else {
                            started.discard()
                            return
                        }
                        let activeFrame: CGRect
                        let activeName: String
                        if let pendingArea {
                            started.updateAreaSourceRect(pendingArea.localRect)
                            activeFrame = pendingArea.frame
                            activeName = pendingArea.name
                        } else {
                            activeFrame = frame
                            activeName = name
                        }
                        state = .active(ActiveClip(recorder: started, name: activeName, frame: activeFrame, cameraFile: startedCamera, isPaused: false))
                        clock = (Date(), 0)
                        log.notice("recording \(activeName, privacy: .public)")
                        if endedEarly {
                            dispatch(.captureStopped, [:])
                        }
                    },
                    .dropClip: { [self] in
                        started.discard()
                        dropCameraIfStarting(op: operation)
                    },
                ])
            } catch {
                log.error("could not start recording: \(String(describing: error), privacy: .public)")
                dropCameraIfStarting(op: operation)
                dispatch(.clipStartFailed(operation), [:])
            }
        }
    }

    /// The recorded window moved to `frame`, in Quartz coordinates.
    func follow(windowFrame frame: CGRect) {
        if case .active(let clip) = state {
            clip.recorder.follow(windowFrame: frame)
        }
    }

    /// Updates an active or starting screen-area clip's display-local `sourceRect` after display bounds change.
    func updateArea(_ area: ScreenArea, displayFrame: CGRect) {
        let local = area.rect.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY)
        let updatedName = Self.areaName(displayID: area.displayID, rect: area.rect)
        switch state {
        case .active(var clip):
            clip.frame = area.rect
            clip.name = updatedName
            state = .active(clip)
            clip.recorder.updateAreaSourceRect(local)
        case .starting(let op, let video, let cameraFile, let endedEarly, _):
            state = .starting(op: op, video: video, cameraFile: cameraFile, endedEarly: endedEarly, pendingArea: (local, area.rect, updatedName))
        case .idle, .finishing:
            break
        }
    }

    func pause() {
        guard case .active(var clip) = state, !clip.isPaused else {
            return
        }
        clip.isPaused = true
        state = .active(clip)
        clip.recorder.pause()
        if clip.cameraFile != nil {
            camera?.pauseRecording()
        }
        clock = (Date(), clock.before + Date().timeIntervalSince(clock.since))
    }

    func resume() {
        guard case .active(var clip) = state, clip.isPaused else {
            return
        }
        clip.isPaused = false
        state = .active(clip)
        clip.recorder.resume()
        if clip.cameraFile != nil {
            camera?.resumeRecording()
        }
        clock = (Date(), clock.before)
    }

    /// Saves the clip in progress for the flow's stop `operation`.
    func finish(operation: Int) {
        guard case .active(let clip) = state else {
            return
        }
        state = .finishing(op: operation, cameraFile: clip.cameraFile)
        Task {
            defer {
                if case .finishing(let op, _) = state, op == operation {
                    state = .idle
                }
            }
            do {
                let finished = try await clip.recorder.stop()
                guard case .finishing(let op, _) = state, op == operation else {
                    try? FileManager.default.removeItem(at: finished.video)
                    discardCamera(clip.cameraFile)
                    return
                }
                // The camera file is finished, also one cut short by the camera going off, and
                // put on the clip's time.
                if let cameraFile = clip.cameraFile, let recording = await camera?.stopRecording(file: cameraFile) {
                    guard case .finishing(let op, _) = state, op == operation else {
                        try? FileManager.default.removeItem(at: finished.video)
                        try? FileManager.default.removeItem(at: recording.file)
                        return
                    }
                    await CameraAlignment.align(recording, toClipStartingAt: finished.start)
                }
                guard case .finishing(let op, _) = state, op == operation else {
                    try? FileManager.default.removeItem(at: finished.video)
                    if let cameraFile = clip.cameraFile {
                        try? FileManager.default.removeItem(at: cameraFile)
                    }
                    return
                }
                let target = Target.recording(video: finished.video, seconds: finished.seconds, source: clip.name)
                let annotation = Annotation(comment: "", target: target, frame: clip.frame, image: finished.poster, contextImage: nil)
                let captures = Captures(image: finished.poster, contextImage: nil)
                let draft = Draft(annotation: annotation, marker: .zero, chip: "Recording \(clipLength(finished.seconds))", capture: Task { captures })
                dispatch(.clipFinished(operation), [
                    .keepClip: { [self] in keep(draft) },
                    .dropClip: { Self.deleteVideo(of: draft) },
                ])
                log.notice("recorded \(Int(finished.seconds), privacy: .public) s")
            } catch {
                log.error("could not finish recording: \(String(describing: error), privacy: .public)")
                discardCamera(clip.cameraFile)
                if case .finishing(let op, _) = state, op == operation {
                    dispatch(.clipFailed(operation), [:])
                }
            }
        }
    }

    /// Throws away the clip in progress.
    func discard() {
        switch state {
        case .idle:
            return
        case .finishing(_, let cameraFile):
            state = .idle
            discardCamera(cameraFile)
        case .starting(_, _, let cameraFile, _, _):
            state = .idle
            discardCamera(cameraFile)
        case .active(let clip):
            state = .idle
            clip.recorder.discard()
            discardCamera(clip.cameraFile)
        }
    }

    /// Stops and deletes the camera file only when `operation` still owns the starting state.
    private func dropCameraIfStarting(op operation: Int) {
        guard case .starting(let currentOp, _, let currentFile, _, _) = state, currentOp == operation else {
            return
        }
        state = .idle
        discardCamera(currentFile)
    }

    private func discardCamera(_ file: URL?) {
        guard let file else {
            return
        }
        if let camera {
            camera.discardRecording(file: file)
        } else {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// The recorded window, display or phone went away: the clip ends at its last frame. Before
    /// its start is taken, it ends right after.
    private func sourceEnded(_ video: URL) {
        switch state {
        case .starting(let op, let startingVideo, let cameraFile, _, let pendingArea) where startingVideo == video:
            state = .starting(op: op, video: startingVideo, cameraFile: cameraFile, endedEarly: true, pendingArea: pendingArea)
        case .active(let clip) where clip.recorder.video == video:
            dispatch(.captureStopped, [:])
        default:
            break
        }
    }

    /// Deletes the video of a recording's draft, and its camera file; other drafts have no file.
    nonisolated static func deleteVideo(of draft: Draft) {
        if case .recording(let video, _, _) = draft.annotation.target {
            try? FileManager.default.removeItem(at: video)
            try? FileManager.default.removeItem(at: cameraFile(of: video))
        }
    }

    /// Where a clip's camera is recorded, beside its video. It stays on disk with the clip, so a
    /// restored or carried clip has it too.
    nonisolated static func cameraFile(of video: URL) -> URL {
        video.deletingPathExtension().appendingPathExtension("camera.mov")
    }
}
