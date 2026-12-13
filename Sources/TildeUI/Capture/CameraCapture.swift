import AVFoundation
import os

/// A camera file and when its first frame was captured on the host clock, if known.
struct CameraRecording: Sendable {
    let file: URL
    let start: CMTime?
}

/// Runs the capture session that the bubble shows and records, off the main thread. It
/// configures the session once per camera, reports when the first frame comes, and retries
/// once after a runtime error. The bubble draws the frames of its video data output: the
/// session has no preview connection to rebuild when the window moves or changes screen.
final class CameraCapture: NSObject, AVCaptureFileOutputRecordingDelegate, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    enum State: Equatable {
        case starting, running, failed
    }

    private enum SessionState {
        case stopped
        case starting(attempt: Int, retried: Bool)
        /// Timed out waiting for the first frame; a late frame from the same attempt can still recover.
        case timedOut(attempt: Int, retried: Bool)
        case running(retried: Bool)
        /// Terminal failure (no camera, input error, or runtime error after retry).
        case failed

        var isWanted: Bool {
            if case .stopped = self { return false }
            return true
        }
    }

    private struct ActiveRecording {
        let file: URL
        var start: CMTime?
        var isPaused = false
        var pauseAsked: CMTime?
    }

    private struct FinalizingRecording {
        var start: CMTime?
        var waiters: [CheckedContinuation<CameraRecording?, Never>]
        var discard: Bool
    }

    let session = AVCaptureSession()
    /// The bubble's picture.
    let display = CameraDisplay()
    /// Called on the main thread in FIFO order.
    var onState: @MainActor @Sendable (State) -> Void {
        get { stateCallback.withLock { $0 } }
        set { stateCallback.withLock { $0 = newValue } }
    }
    private let stateCallback = OSAllocatedUnfairLock<@MainActor @Sendable (State) -> Void>(initialState: { _ in })
    private let output = AVCaptureMovieFileOutput()
    /// The frames the bubble shows.
    private let frames = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "dev.tilde.camera")
    private let frameQueue = DispatchQueue(label: "dev.tilde.camera.frames")
    // On `frameQueue`.
    /// The attempt currently being watched for its first frame.
    private var frameAttempt = 0
    /// The time of the newest frame.
    private var lastFrame: Date?
    private var statsStart = Date()
    private var frameCount = 0
    private var longestGap: TimeInterval = 0
    // Read and written on `queue` only.
    private var sessionState = SessionState.stopped
    private var activeRecording: ActiveRecording?
    private var pendingStart: ActiveRecording?
    private var finalizing: [URL: FinalizingRecording] = [:]
    private var endedEarly: [URL: CameraRecording?] = [:]
    private var nextAttempt = 0
    private var cameraID: String?
    private var observers: [Any] = []

    /// The built-in camera, else an external one. A Continuity Camera only when chosen: it can
    /// take seconds to connect, or fail.
    static func defaultCamera() -> AVCaptureDevice? {
        let builtIn = AVCaptureDevice.DiscoverySession(deviceTypes: [.builtInWideAngleCamera], mediaType: .video, position: .unspecified).devices
        let external = AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .video, position: .unspecified).devices
        return builtIn.first ?? external.first
    }

    override init() {
        super.init()
        frames.alwaysDiscardsLateVideoFrames = true
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: nil) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                self?.queue.async { self?.runtimeError(error) }
            },
            center.addObserver(forName: AVCaptureSession.wasInterruptedNotification, object: session, queue: nil) { _ in
                CameraLog.note("session interrupted")
            },
            center.addObserver(forName: AVCaptureSession.interruptionEndedNotification, object: session, queue: nil) { _ in
                CameraLog.note("session interruption ended")
            },
            center.addObserver(forName: AVCaptureDevice.wasDisconnectedNotification, object: nil, queue: nil) { [weak self] note in
                let id = (note.object as? AVCaptureDevice)?.uniqueID
                self?.queue.async { self?.disconnected(id) }
            },
        ]
    }

    deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    /// Runs the session on `cameraID`, or the default camera; does nothing while it already
    /// runs on that camera.
    func start(cameraID: String?) {
        queue.async { [self] in
            self.cameraID = cameraID
            run(retried: false)
        }
    }

    /// Changes the camera; starts it only while the session is wanted.
    func use(cameraID: String?) {
        queue.async { [self] in
            self.cameraID = cameraID
            if sessionState.isWanted {
                run(retried: false)
            }
        }
    }

    /// Tries again after a failure.
    func retry() {
        queue.async { [self] in
            guard sessionState.isWanted else {
                return
            }
            restart(retried: false)
        }
    }

    func stop() {
        queue.async { [self] in
            sessionState = .stopped
            pendingStart = nil
            if session.isRunning {
                session.stopRunning()
            }
        }
    }

    // MARK: Starting, on `queue`

    private func run(retried: Bool) {
        let device = cameraID.flatMap(AVCaptureDevice.init(uniqueID:)) ?? Self.defaultCamera()
        guard let device else {
            fail("no camera")
            return
        }
        let current = session.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device.uniqueID }
        if current == [device.uniqueID], session.isRunning {
            switch sessionState {
            case .starting, .running: return
            case .stopped, .timedOut, .failed: break
            }
        }
        if current != [device.uniqueID] {
            let input: AVCaptureDeviceInput
            do {
                input = try AVCaptureDeviceInput(device: device)
            } catch {
                fail("input: \(error.localizedDescription)")
                return
            }
            session.beginConfiguration()
            session.inputs.forEach(session.removeInput)
            guard session.canAddInput(input) else {
                session.commitConfiguration()
                fail("cannot add input")
                return
            }
            session.addInput(input)
            if session.canAddOutput(output) {
                session.addOutput(output)
            }
            if session.canAddOutput(frames) {
                session.addOutput(frames)
            }
            session.commitConfiguration()
        }
        begin(retried: retried)
        startRunning()
    }

    /// Stops and starts the session on its camera again, with a fresh input.
    private func restart(retried: Bool) {
        if session.isRunning {
            session.stopRunning()
        }
        session.beginConfiguration()
        session.inputs.forEach(session.removeInput)
        session.commitConfiguration()
        run(retried: retried)
    }

    /// A new attempt: the bubble shows a spinner until the first frame or the time limit.
    private func begin(retried: Bool) {
        nextAttempt += 1
        let attempt = nextAttempt
        sessionState = .starting(attempt: attempt, retried: retried)
        frames.setSampleBufferDelegate(self, queue: frameQueue)
        frameQueue.async { [self] in
            frameAttempt = attempt
            lastFrame = nil
        }
        report(.starting)
        queue.asyncAfter(deadline: .now() + 10) { [self] in
            if case .starting(let current, let currentRetried) = sessionState, current == attempt {
                CameraLog.error("failed: no frame after 10 s")
                sessionState = .timedOut(attempt: attempt, retried: currentRetried)
                report(.failed)
            }
        }
    }

    private func startRunning() {
        if !session.isRunning {
            session.startRunning()
            if !session.isRunning {
                CameraLog.note("did not start running")
            }
        }
    }

    private func runtimeError(_ error: Error?) {
        CameraLog.error("runtime error: \(error.map { String(describing: $0) } ?? "unknown")")
        switch sessionState {
        case .stopped, .failed:
            return
        case .starting(_, let retried), .timedOut(_, let retried), .running(let retried):
            if retried {
                fail("runtime error after retry")
            } else {
                restart(retried: true)
            }
        }
    }

    private func disconnected(_ id: String?) {
        let current = session.inputs.compactMap { ($0 as? AVCaptureDeviceInput)?.device.uniqueID }
        guard let id, current.contains(id) else {
            return
        }
        CameraLog.note("camera disconnected")
        guard sessionState.isWanted else {
            return
        }
        // The chosen camera is gone: the default one takes its place.
        if cameraID == id {
            cameraID = nil
        }
        restart(retried: false)
    }

    private func fail(_ reason: String) {
        CameraLog.error("failed: \(reason)")
        if session.isRunning {
            session.stopRunning()
        }
        sessionState = .failed
        report(.failed)
    }

    private func report(_ state: State) {
        let callback = stateCallback.withLock { $0 }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                callback(state)
            }
        }
    }

    // MARK: Frames, on `frameQueue`

    /// Shows the frame, and reports the first one of an attempt.
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        display.show(sampleBuffer)
        let now = Date()
        let previous = lastFrame
        lastFrame = now
        if let previous {
            if CameraLog.isDebug {
                count(gap: now.timeIntervalSince(previous), at: now)
            }
            return
        }
        statsStart = now
        let attempt = frameAttempt
        queue.async { [self] in
            switch sessionState {
            case .starting(let current, let retried) where current == attempt:
                sessionState = .running(retried: retried)
                report(.running)
            case .timedOut(let current, let retried) where current == attempt:
                // Slow cameras (e.g. Continuity Camera) can deliver their first frame after 10 s.
                sessionState = .running(retried: retried)
                report(.running)
            default:
                break
            }
        }
    }

    /// Every two seconds: how many frames came and the longest wait between two, which a
    /// frozen picture would show. A wait of over a quarter second is logged at once. Only with
    /// `DebugCamera`.
    private func count(gap: TimeInterval, at now: Date) {
        frameCount += 1
        longestGap = max(longestGap, gap)
        if gap > 0.25 {
            CameraLog.note("frame gap of \(Int(gap * 1000)) ms")
        }
        let elapsed = now.timeIntervalSince(statsStart)
        guard elapsed >= 2 else {
            return
        }
        CameraLog.note("\(String(format: "%.1f", Double(frameCount) / elapsed)) frames a second, longest gap \(Int(longestGap * 1000)) ms")
        frameCount = 0
        longestGap = 0
        statsStart = now
    }

    // MARK: Recording

    private static func canonical(_ file: URL) -> URL {
        file.resolvingSymlinksInPath().standardizedFileURL
    }

    private func beginRecording(_ recording: ActiveRecording) {
        activeRecording = recording
        CameraLog.note("camera file starts")
        output.startRecording(to: recording.file, recordingDelegate: self)
    }

    func startRecording(to file: URL) {
        let key = Self.canonical(file)
        queue.async { [self] in
            endedEarly.removeValue(forKey: key)
            guard session.isRunning else {
                return
            }
            if activeRecording != nil || output.isRecording {
                // Defer only while AVFoundation is still actively recording the previous file.
                // Once `output.isRecording` clears, start immediately even while older files finalize.
                if activeRecording == nil {
                    pendingStart = ActiveRecording(file: key)
                }
                return
            }
            pendingStart = nil
            beginRecording(ActiveRecording(file: key))
        }
    }

    /// Synchronously enqueues stop and deletion of `expectedFile` on `queue`, ordered before any
    /// later `startRecording(to:)`.
    func discardRecording(file expectedFile: URL) {
        let expectedKey = Self.canonical(expectedFile)
        queue.async { [self] in
            if let active = activeRecording, active.file == expectedKey {
                activeRecording = nil
                var entry = finalizing[expectedKey] ?? FinalizingRecording(start: active.start, waiters: [], discard: true)
                entry.start = entry.start ?? active.start
                entry.discard = true
                finalizing[expectedKey] = entry
                output.stopRecording()
            } else if pendingStart?.file == expectedKey {
                pendingStart = nil
            } else if var entry = finalizing[expectedKey] {
                entry.discard = true
                finalizing[expectedKey] = entry
            } else if let ended = endedEarly.removeValue(forKey: expectedKey) {
                try? FileManager.default.removeItem(at: ended?.file ?? expectedKey)
            } else if output.isRecording, let current = output.outputFileURL, Self.canonical(current) == expectedKey {
                finalizing[expectedKey] = FinalizingRecording(start: nil, waiters: [], discard: true)
                output.stopRecording()
            } else {
                try? FileManager.default.removeItem(at: expectedKey)
            }
        }
    }

    func pauseRecording() {
        let asked = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async { [self] in
            if var active = activeRecording {
                active.isPaused = true
                active.pauseAsked = asked
                activeRecording = active
                if output.isRecording {
                    output.pauseRecording()
                }
            } else if var next = pendingStart {
                next.isPaused = true
                next.pauseAsked = asked
                pendingStart = next
            }
        }
    }

    func resumeRecording() {
        let asked = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async { [self] in
            if var active = activeRecording {
                active.isPaused = false
                active.pauseAsked = asked
                activeRecording = active
                if output.isRecordingPaused {
                    output.resumeRecording()
                }
            } else if var next = pendingStart {
                next.isPaused = false
                next.pauseAsked = asked
                pendingStart = next
            }
        }
    }

    /// The clip pauses and resumes when asked; the camera file does at its next frame. The
    /// two lags of a pause, less each other, are how far that pause moved the camera.
    func fileOutput(_ output: AVCaptureFileOutput, didPauseRecordingTo file: URL, from connections: [AVCaptureConnection]) {
        logLag("paused", file: file)
    }

    func fileOutput(_ output: AVCaptureFileOutput, didResumeRecordingTo file: URL, from connections: [AVCaptureConnection]) {
        logLag("resumed", file: file)
    }

    private func logLag(_ change: String, file: URL) {
        guard CameraLog.isDebug else {
            return
        }
        let now = CMClockGetTime(CMClockGetHostTimeClock())
        let key = Self.canonical(file)
        queue.async { [self] in
            guard let active = activeRecording, active.file == key, let pauseAsked = active.pauseAsked else {
                return
            }
            let lag = (now - pauseAsked).seconds * 1000
            CameraLog.note("camera file \(change) \(String(format: "%.1f", lag)) ms after the clip")
        }
    }

    func stopRecording(file expectedFile: URL) async -> CameraRecording? {
        let expectedKey = Self.canonical(expectedFile)
        return await withCheckedContinuation { continuation in
            queue.async { [self] in
                if let active = activeRecording, active.file == expectedKey {
                    activeRecording = nil
                    var entry = finalizing[expectedKey] ?? FinalizingRecording(start: active.start, waiters: [], discard: false)
                    entry.start = entry.start ?? active.start
                    entry.waiters.append(continuation)
                    finalizing[expectedKey] = entry
                    output.stopRecording()
                } else if pendingStart?.file == expectedKey {
                    pendingStart = nil
                    continuation.resume(returning: nil)
                } else if var entry = finalizing[expectedKey] {
                    entry.waiters.append(continuation)
                    finalizing[expectedKey] = entry
                } else if let ended = endedEarly.removeValue(forKey: expectedKey) {
                    continuation.resume(returning: ended)
                } else if output.isRecording, let current = output.outputFileURL, Self.canonical(current) == expectedKey {
                    finalizing[expectedKey] = FinalizingRecording(start: nil, waiters: [continuation], discard: false)
                    output.stopRecording()
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }

    /// The file's first frame, as the session's clock gives it (macOS 15 and later).
    @available(macOS 15.0, *)
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo file: URL, startPTS: CMTime, from connections: [AVCaptureConnection]) {
        let start = CMSyncConvertTime(startPTS, from: session.synchronizationClock ?? CMClockGetHostTimeClock(), to: CMClockGetHostTimeClock())
        queue.async { [self] in
            setRecordingStart(start, for: file, overwrite: true)
        }
    }

    /// Before macOS 15: the time recording began, a frame or so before its first frame.
    func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo file: URL, from connections: [AVCaptureConnection]) {
        let start = CMClockGetTime(CMClockGetHostTimeClock())
        queue.async { [self] in
            setRecordingStart(start, for: file, overwrite: false)
        }
    }

    private func setRecordingStart(_ start: CMTime, for file: URL, overwrite: Bool) {
        let key = Self.canonical(file)
        if var active = activeRecording, active.file == key {
            if overwrite || active.start == nil {
                active.start = start
                activeRecording = active
            }
            if active.isPaused, output.isRecording, !output.isRecordingPaused {
                output.pauseRecording()
            }
        } else if var entry = finalizing[key] {
            if overwrite || entry.start == nil {
                entry.start = start
                finalizing[key] = entry
            }
            // Stop again if stop/discard arrived before AVFoundation started writing this file,
            // without disturbing a newer active recording.
            if activeRecording == nil, output.outputFileURL.map(Self.canonical) == key {
                output.stopRecording()
            }
        }
    }

    func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo file: URL, from connections: [AVCaptureConnection], error: Error?) {
        let key = Self.canonical(file)
        let duration = output.recordedDuration.seconds
        let outputFile = output.outputFileURL.map(Self.canonical)
        let finishedCleanly = error == nil || ((error as NSError?)?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true)
        queue.async { [self] in
            // A file cut short by an error or by the camera going off can still play, and stays
            // beside its clip; one with no frames cannot.
            let hasFrames: Bool
            if outputFile == nil || outputFile == key {
                hasFrames = duration > 0
            } else {
                let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int64) ?? 0
                hasFrames = finishedCleanly && size > 0
            }
            CameraLog.note("camera file ended after \(String(format: "%.2f", duration)) s\(error.map { ", error \($0.localizedDescription)" } ?? "")")
            if let entry = finalizing.removeValue(forKey: key) {
                if entry.discard || !hasFrames {
                    try? FileManager.default.removeItem(at: file)
                    entry.waiters.forEach { $0.resume(returning: nil) }
                } else {
                    let recording = CameraRecording(file: file, start: entry.start)
                    entry.waiters.forEach { $0.resume(returning: recording) }
                }
            } else if let active = activeRecording, active.file == key {
                activeRecording = nil
                if !hasFrames {
                    try? FileManager.default.removeItem(at: file)
                }
                let recording = hasFrames ? CameraRecording(file: file, start: active.start) : nil
                endedEarly[key] = recording
            } else if !hasFrames {
                try? FileManager.default.removeItem(at: file)
            }
            if activeRecording == nil, let next = pendingStart {
                if session.isRunning, !output.isRecording {
                    pendingStart = nil
                    beginRecording(next)
                } else if !session.isRunning {
                    pendingStart = nil
                }
            }
        }
    }
}

/// Shows camera frames as they come, from any one queue at a time, mirrored. It needs no
/// main thread and no capture connection, so a window move or a busy main thread does not
/// stop it.
final class CameraDisplay: @unchecked Sendable {
    let layer = AVSampleBufferDisplayLayer()

    init() {
        layer.videoGravity = .resizeAspectFill
        layer.setAffineTransform(CGAffineTransform(scaleX: -1, y: 1))
    }

    func show(_ frame: CMSampleBuffer) {
        // A live frame shows now, not at its time stamp on a timebase the layer does not have.
        if !frame.sampleAttachments.isEmpty {
            frame.sampleAttachments[0][.displayImmediately] = true
        }
        let renderer = layer.sampleBufferRenderer
        if renderer.status == .failed || renderer.requiresFlushToResumeDecoding {
            CameraLog.error("display stopped (status \(renderer.status.rawValue), error \(String(describing: renderer.error))); flushing")
            renderer.flush()
        }
        renderer.enqueue(frame)
    }
}
