import AVFoundation
import CoreMediaIO
import VideoToolbox

/// An iPhone connected by cable, whose screen macOS offers as a capture device.
struct Phone: Equatable, Sendable {
    /// The capture device's unique ID.
    let id: String
    let name: String
}

/// Finds iPhones connected by cable, and captures their screens for the picker's pictures and
/// for recordings. The phone must be unlocked and trust this Mac; Tilde needs the camera
/// permission.
enum PhoneCapture {
    /// Lets macOS offer the screens of iPhones and iPads on a cable as capture devices. They
    /// appear a moment after the call. Call it once, at launch and off the main thread: it
    /// starts CoreMediaIO, which takes from 0.1 s to seconds.
    static func allowPhones() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain)
        )
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil, UInt32(MemoryLayout<UInt32>.size), &allow)
    }

    /// The phones on a cable now.
    static func phones() -> [Phone] {
        devices().map { Phone(id: $0.uniqueID, name: $0.localizedName) }
    }

    /// Whether Tilde may film phones already, without asking.
    static var hasCameraAccess: Bool {
        AVCaptureDevice.authorizationStatus(for: .video) == .authorized
    }

    /// Whether Tilde may record the phone, asking the user the first time.
    static func isAllowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        default:
            return false
        }
    }

    /// A capture session of the phone's screen as BGRA frames, not running yet, with its
    /// device and its output.
    static func session(for phone: Phone) async throws -> (session: AVCaptureSession, device: AVCaptureDevice, output: AVCaptureVideoDataOutput) {
        guard await isAllowed() else {
            throw ScreenRecorder.Failure.notAllowed
        }
        guard let device = devices().first(where: { $0.uniqueID == phone.id }) else {
            throw ScreenRecorder.Failure.noSource
        }
        let session = AVCaptureSession()
        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw ScreenRecorder.Failure.noSource
        }
        session.addInput(input)
        session.addOutput(output)
        return (session, device, output)
    }

    /// One frame of the phone's screen, or nil when it sends none within two seconds.
    static func snapshot(of phone: Phone) async -> CGImage? {
        guard let capture = try? await session(for: phone) else {
            return nil
        }
        let firstFrame = FirstFrame()
        capture.output.setSampleBufferDelegate(firstFrame, queue: firstFrame.queue)
        capture.session.startRunning()
        defer { capture.session.stopRunning() }
        return try? await firstFrame.image(timeout: 2)
    }

    private static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(deviceTypes: [.external], mediaType: .muxed, position: .unspecified).devices
    }
}

/// Waits for a capture session's first frame: a phone's format says 0 × 0 until it streams,
/// so the first frame gives its size, and its picture.
final class FirstFrame: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private enum State {
        case idle
        case buffered(CGImage)
        case waiting(CheckedContinuation<CGImage, Error>)
        case cancelled
        case finished
    }

    let queue = DispatchQueue(label: "dev.tilde.first-frame")
    // Read and written on `queue` only.
    private var state = State.idle

    /// The first frame; `Failure.noFrames` when none comes in time.
    func image(timeout seconds: TimeInterval) async throws -> CGImage {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async { [self] in
                    switch state {
                    case .idle:
                        state = .waiting(continuation)
                        queue.asyncAfter(deadline: .now() + seconds) { [self] in
                            finish(with: .failure(ScreenRecorder.Failure.noFrames))
                        }
                    case .buffered(let image):
                        state = .finished
                        continuation.resume(returning: image)
                    case .cancelled:
                        continuation.resume(throwing: CancellationError())
                    case .waiting, .finished:
                        continuation.resume(throwing: ScreenRecorder.Failure.noFrames)
                    }
                }
            }
        } onCancel: {
            queue.async { [self] in
                finish(with: .failure(CancellationError()))
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput buffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        var image: CGImage?
        if let frame = buffer.imageBuffer {
            VTCreateCGImageFromCVPixelBuffer(frame, options: nil, imageOut: &image)
        }
        if let image {
            finish(with: .success(image))
        }
    }

    /// Runs on `queue`; only the first result counts.
    private func finish(with result: Result<CGImage, Error>) {
        switch state {
        case .waiting(let continuation):
            state = .finished
            continuation.resume(with: result)
        case .idle:
            switch result {
            case .success(let image):
                state = .buffered(image)
            case .failure(is CancellationError):
                state = .cancelled
            case .failure:
                state = .finished
            }
        case .buffered, .cancelled, .finished:
            break
        }
    }
}
