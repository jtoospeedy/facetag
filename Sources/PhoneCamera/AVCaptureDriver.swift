@preconcurrency import AVFoundation
import CoreVideo
import Foundation
import os

/// The iPhone camera permission (AVFoundation), separate from the Meta AI glasses permission.
public enum PhoneCameraPermission: String, Sendable, Equatable {
    case notDetermined
    case authorized
    case denied
    case restricted

    public static var current: PhoneCameraPermission {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .notDetermined: .notDetermined
        case .authorized: .authorized
        case .denied: .denied
        case .restricted: .restricted
        @unknown default: .denied
        }
    }

    /// Asks once (shows the system prompt); returns whether access is granted.
    public static func request() async -> Bool {
        switch current {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: .video)
        case .denied, .restricted: return false
        }
    }
}

/// AVFoundation capture: wide-angle camera, BGRA, portrait (rotated in the connection), the
/// format closest to the target size, frame rate pinned, late frames discarded, delegate on
/// a dedicated serial queue. Every AVCaptureSession call runs on `sessionQueue`.
public final class AVCaptureDriver: CameraCaptureDriving, @unchecked Sendable {
    /// Portrait rotation for the video connection (iOS 17 `videoRotationAngle`).
    static let portraitRotationDegrees: CGFloat = 90

    private let sessionQueue = DispatchQueue(label: "com.jordanlee.facetag.phonecamera.session")
    private let outputQueue = DispatchQueue(label: "com.jordanlee.facetag.phonecamera.frames", qos: .userInitiated)
    private let log = Logger(subsystem: "com.jordanlee.facetag", category: "PhoneCamera")
    // Only touched on `sessionQueue`.
    private var session: AVCaptureSession?
    private var receiver: SampleBufferReceiver?

    public init() {}

    public func start(configuration: PhoneCameraConfiguration,
                      onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
                      onLateDrop: @escaping @Sendable () -> Void) async throws {
        guard await PhoneCameraPermission.request() else { throw PhoneCameraError.permissionDenied }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            sessionQueue.async {
                do {
                    try self.configureAndStart(configuration, onFrame: onFrame, onLateDrop: onLateDrop)
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func stop() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            sessionQueue.async {
                self.session?.stopRunning()
                self.session = nil
                self.receiver = nil
                continuation.resume()
            }
        }
    }

    private func configureAndStart(_ configuration: PhoneCameraConfiguration,
                                   onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
                                   onLateDrop: @escaping @Sendable () -> Void) throws {
        if session?.isRunning == true { return }
        let position: AVCaptureDevice.Position = configuration.position == .back ? .back : .front
        guard let device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position) else {
            throw PhoneCameraError.noCamera(configuration.position)
        }

        let session = AVCaptureSession()
        session.beginConfiguration()
        let receiver = SampleBufferReceiver(onFrame: onFrame, onLateDrop: onLateDrop)
        do {
            try build(session, device: device, receiver: receiver, configuration: configuration)
        } catch {
            session.commitConfiguration()
            throw error
        }
        session.commitConfiguration()
        self.session = session
        self.receiver = receiver
        session.startRunning()
        log.info("Phone camera started: \(configuration.position.rawValue, privacy: .public)")
    }

    private func build(_ session: AVCaptureSession, device: AVCaptureDevice, receiver: SampleBufferReceiver,
                       configuration: PhoneCameraConfiguration) throws {
        session.sessionPreset = .inputPriority
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw PhoneCameraError.configurationFailed(error.localizedDescription)
        }
        guard session.canAddInput(input) else { throw PhoneCameraError.configurationFailed("can't add the camera input") }
        session.addInput(input)

        try selectFormat(on: device, for: configuration)

        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(receiver, queue: outputQueue)
        guard session.canAddOutput(output) else { throw PhoneCameraError.configurationFailed("can't add the video output") }
        session.addOutput(output)

        if let connection = output.connection(with: .video) {
            if connection.isVideoRotationAngleSupported(Self.portraitRotationDegrees) {
                connection.videoRotationAngle = Self.portraitRotationDegrees
            }
            if connection.isVideoMirroringSupported {
                // Recognition sees the scene as it is; the front camera is not mirrored.
                connection.automaticallyAdjustsVideoMirroring = false
                connection.isVideoMirrored = false
            }
        }
    }

    private func selectFormat(on device: AVCaptureDevice, for configuration: PhoneCameraConfiguration) throws {
        let candidates = device.formats.enumerated().map { index, format -> CaptureFormatCandidate in
            let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
            let ranges = format.videoSupportedFrameRateRanges
            return CaptureFormatCandidate(index: index, width: Int(dims.width), height: Int(dims.height),
                                          minFrameRate: ranges.map(\.minFrameRate).min() ?? 0,
                                          maxFrameRate: ranges.map(\.maxFrameRate).max() ?? 0)
        }
        guard let chosen = CaptureFormatSelector.select(from: candidates, for: configuration) else {
            throw PhoneCameraError.noUsableFormat
        }
        do {
            try device.lockForConfiguration()
        } catch {
            throw PhoneCameraError.configurationFailed(error.localizedDescription)
        }
        defer { device.unlockForConfiguration() }
        device.activeFormat = device.formats[chosen.index]
        let duration = CMTime(value: 1, timescale: CMTimeScale(configuration.frameRate.rounded()))
        device.activeVideoMinFrameDuration = duration
        device.activeVideoMaxFrameDuration = duration
        log.info("Phone camera format \(chosen.width)×\(chosen.height) at \(configuration.frameRate) fps")
    }
}

/// AVFoundation's sample-buffer delegate; forwards each image buffer.
final class SampleBufferReceiver: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, Sendable {
    private let onFrame: @Sendable (CVPixelBuffer) -> Void
    private let onLateDrop: @Sendable () -> Void

    init(onFrame: @escaping @Sendable (CVPixelBuffer) -> Void, onLateDrop: @escaping @Sendable () -> Void) {
        self.onFrame = onFrame
        self.onLateDrop = onLateDrop
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let buffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        onFrame(buffer)
    }

    func captureOutput(_ output: AVCaptureOutput, didDrop sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        onLateDrop()
    }
}
