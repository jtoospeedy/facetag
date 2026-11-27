import CoreImage
import CoreMedia
import CoreVideo
import FaceTagCore
import Foundation
import MWDATCamera
import MWDATCore
import os

/// The glasses camera stream's lifecycle, as FaceTag reports it.
public enum GlassesCameraState: String, Sendable, Equatable {
    /// No camera capability attached (no session, Personal tier, or phone camera in use).
    case detached
    case stopped
    case waitingForDevice
    case starting
    case streaming
    /// Paused by the device (e.g. a touchpad tap). Frames stop; the last one stays valid.
    case paused
    case stopping

    init(_ state: StreamState) {
        switch state {
        case .stopped: self = .stopped
        case .waitingForDevice: self = .waitingForDevice
        case .starting: self = .starting
        case .streaming: self = .streaming
        case .paused: self = .paused
        case .stopping: self = .stopping
        @unknown default: self = .stopped
        }
    }
}

/// Events the glasses camera reports to `DATSessionManager`.
enum GlassesCameraEvent: Sendable {
    case state(GlassesCameraState)
    case error(StreamError)
}

/// Glasses camera frames as a `FrameSource` (Paid tier; the Personal tier uses the iPhone camera).
///
/// Wraps `Stream.videoFramePublisher`. Frames are decoded (`.raw` codec), converted to BGRA
/// at the same size if the SDK hands over another pixel format (frames keep the size the SDK
/// delivered: 720×1280 on Wi-Fi, 504×896 on Bluetooth Classic, smaller if the SDK downgrades),
/// stamped with phone-arrival time and an
/// increasing sequence number, and delivered with at most one pending frame per subscriber
/// (`FrameDelivery`). `stop()` ends every `frames()` stream.
///
/// `DATSessionManager` attaches the SDK stream once the session has a camera. `start()`
/// before that throws `DATIntegrationError.cameraNotAttached`.
public final class DATFrameSource: FrameSource {
    /// What the source is doing and what it has delivered.
    public struct Status: Sendable, Equatable {
        public var state: GlassesCameraState
        public var delivery: FrameDelivery.Stats
        /// The SDK's pixel format (FourCC), once the first frame arrived.
        public var sdkPixelFormat: String?
        /// The size the SDK is delivering (frames keep it); it drops when the SDK downgrades.
        public var sdkFrameSize: CGSize?
        /// Frames the SDK delivered without an image buffer (skipped).
        public var framesWithoutImage: UInt64
    }

    private struct State {
        var stream: MWDATCamera.Stream?
        var tokens: ListenerTokenBag?
        var cameraState: GlassesCameraState = .detached
        var sdkPixelFormat: OSType?
        var sdkFrameSize: CGSize?
        var framesWithoutImage: UInt64 = 0
    }

    private let delivery = FrameDelivery()
    private let converter = BGRAConverter()
    private let state = OSAllocatedUnfairLock(initialState: State())
    private let log = Logger(subsystem: LatencySubsystem.name, category: "GlassesCamera")

    public init() {}

    // MARK: FrameSource

    public func frames() -> AsyncStream<CameraFrame> {
        delivery.frames()
    }

    /// Starts the glasses camera stream (frames begin once the SDK reports `.streaming`).
    public func start() async throws {
        guard let stream = state.withLock({ $0.stream }) else { throw DATIntegrationError.cameraNotAttached }
        stream.start()
    }

    /// Stops the stream (the camera stays attached) and ends every `frames()` stream.
    public func stop() async {
        state.withLock { $0.stream }?.stop()
        delivery.finishAll()
    }

    // MARK: Status

    public var status: Status {
        let s = state.withLock { $0 }
        return Status(state: s.cameraState, delivery: delivery.stats,
                      sdkPixelFormat: s.sdkPixelFormat.map(FourCC.string), sdkFrameSize: s.sdkFrameSize,
                      framesWithoutImage: s.framesWithoutImage)
    }

    public var isAttached: Bool { state.withLock { $0.stream != nil } }

    // MARK: Session wiring (DATSessionManager)

    /// Subscribes to the SDK stream's frames, state and errors. Listeners are registered
    /// before anyone calls `start()`, so no transition is missed.
    func attach(_ stream: MWDATCamera.Stream, onEvent: @escaping @Sendable (GlassesCameraEvent) -> Void) {
        detach()
        let tokens = ListenerTokenBag()
        delivery.reset()
        state.withLock {
            $0.stream = stream
            $0.tokens = tokens
            $0.cameraState = .stopped
            $0.sdkPixelFormat = nil
            $0.sdkFrameSize = nil
            $0.framesWithoutImage = 0
        }
        stream.statePublisher.listen { [weak self] streamState in
            let mapped = GlassesCameraState(streamState)
            self?.state.withLock { $0.cameraState = mapped }
            onEvent(.state(mapped))
        }.store(in: tokens)
        stream.errorPublisher.listen { error in
            onEvent(.error(error))
        }.store(in: tokens)
        stream.videoFramePublisher.listen { [weak self] frame in
            self?.handle(frame)
        }.store(in: tokens)
    }

    /// Drops the SDK stream and its listeners, and ends every `frames()` stream.
    func detach() {
        let tokens = state.withLock { s -> ListenerTokenBag? in
            let tokens = s.tokens
            s.stream = nil
            s.tokens = nil
            s.cameraState = .detached
            return tokens
        }
        tokens?.clear()
        delivery.finishAll()
    }

    /// Takes an in-stream photo (`Stream.capturePhoto`) while video keeps running. Used by
    /// the stream ↔ photo FOV calibration.
    public func captureInStreamPhoto(timeout: Duration = DATTimeouts.photo) async throws -> Data {
        guard let stream = state.withLock({ $0.stream }) else { throw DATIntegrationError.cameraNotAttached }
        let (photos, continuation) = AsyncStream.makeStream(of: Data.self, bufferingPolicy: .bufferingNewest(1))
        let photoToken = stream.photoDataPublisher.listen { continuation.yield($0.data) }
        let (errors, errorContinuation) = AsyncStream.makeStream(of: StreamError.self, bufferingPolicy: .bufferingNewest(1))
        let errorToken = stream.errorPublisher.listen { error in
            if error == .photoCaptureFailed { errorContinuation.yield(error) }
        }
        defer {
            continuation.finish()
            errorContinuation.finish()
            Task {
                await photoToken.cancel()
                await errorToken.cancel()
            }
        }
        guard stream.capturePhoto(format: .jpeg) else {
            throw DATIntegrationError.photoCaptureFailed("the glasses refused (another capture may be in flight)")
        }
        return try await withTimeout(timeout, step: "waiting for the in-stream photo") {
            try await withThrowingTaskGroup(of: Data?.self) { group in
                group.addTask { for await data in photos { return data }; return nil }
                group.addTask {
                    for await _ in errors { throw DATIntegrationError.photoCaptureFailed("StreamError.photoCaptureFailed") }
                    return nil
                }
                defer { group.cancelAll() }
                while let result = try await group.next() {
                    if let data = result { return data }
                }
                throw DATIntegrationError.photoCaptureFailed("the stream ended")
            }
        }
    }

    // MARK: Frames

    private func handle(_ frame: VideoFrame) {
        let arrival = MonotonicTime.now()
        guard let imageBuffer = CMSampleBufferGetImageBuffer(frame.sampleBuffer) else {
            state.withLock { $0.framesWithoutImage += 1 }
            return
        }
        let format = CVPixelBufferGetPixelFormatType(imageBuffer)
        let size = CGSize(width: CVPixelBufferGetWidth(imageBuffer), height: CVPixelBufferGetHeight(imageBuffer))
        let changed = state.withLock { s -> Bool in
            defer { s.sdkPixelFormat = format; s.sdkFrameSize = size }
            return s.sdkPixelFormat != format || s.sdkFrameSize != size
        }
        if changed {
            log.info("Glasses stream \(FourCC.string(format), privacy: .public) \(Int(size.width))×\(Int(size.height))")
        }
        if format == kCVPixelFormatType_32BGRA {
            delivery.deliver(imageBuffer, arrivalTime: arrival)
        } else if let converted = converter.convert(imageBuffer) {
            delivery.deliver(converted, arrivalTime: arrival)
        }
    }
}

/// Converts any Core Image-readable pixel buffer (e.g. 4:2:0 YCbCr) to BGRA at the same size,
/// rendering into pooled buffers so steady-state conversion allocates nothing.
final class BGRAConverter: @unchecked Sendable {
    // Guarded by `lock`. CIContext rendering is thread-safe, the pool is not.
    private let lock = NSLock()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?
    private var poolSize: CGSize = .zero

    func convert(_ source: CVPixelBuffer) -> CVPixelBuffer? {
        let size = CGSize(width: CVPixelBufferGetWidth(source), height: CVPixelBufferGetHeight(source))
        lock.lock()
        defer { lock.unlock() }
        if pool == nil || poolSize != size {
            pool = Self.makePool(width: Int(size.width), height: Int(size.height))
            poolSize = size
        }
        guard let pool else { return nil }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else { return nil }
        context.render(CIImage(cvPixelBuffer: source), to: output)
        return output
    }

    private static func makePool(width: Int, height: Int) -> CVPixelBufferPool? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: width,
            kCVPixelBufferHeightKey: height,
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                                attributes as CFDictionary, &pool)
        return pool
    }
}

/// FourCC pixel-format codes as text, for logs and the debug HUD.
enum FourCC {
    static func string(_ code: OSType) -> String {
        let bytes = [UInt8((code >> 24) & 0xFF), UInt8((code >> 16) & 0xFF), UInt8((code >> 8) & 0xFF), UInt8(code & 0xFF)]
        if bytes.allSatisfy({ $0 >= 0x20 && $0 < 0x7F }), let text = String(bytes: bytes, encoding: .ascii) { return text }
        return String(code)
    }
}

/// The OSLog subsystem FaceTag logs under (same as the latency signposts).
enum LatencySubsystem {
    static let name = "com.jordanlee.facetag"
}
