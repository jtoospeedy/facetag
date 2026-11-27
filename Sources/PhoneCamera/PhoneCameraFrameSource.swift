import CoreGraphics
import CoreImage
import CoreVideo
import FaceTagCore
import Foundation
import os

/// Why the iPhone camera couldn't start.
public enum PhoneCameraError: Error, Equatable, Sendable, CustomStringConvertible {
    case permissionDenied
    case noCamera(PhoneCameraConfiguration.Position)
    case noUsableFormat
    case configurationFailed(String)

    public var description: String {
        switch self {
        case .permissionDenied: "Camera access is off for FaceTag. Turn it on in Settings → FaceTag → Camera."
        case .noCamera(let position): "This device has no \(position.rawValue) camera."
        case .noUsableFormat: "The camera has no format that supports the requested frame rate."
        case .configurationFailed(let why): "The camera couldn't be configured: \(why)"
        }
    }
}

/// The seam between frame delivery and the hardware: AVFoundation on a device, a test
/// feeder in the Simulator (which has no camera).
public protocol CameraCaptureDriving: Sendable {
    /// Configures and starts capture. `onFrame` receives each BGRA portrait buffer on the
    /// driver's own queue; `onLateDrop` counts frames the capture system discarded.
    func start(configuration: PhoneCameraConfiguration,
               onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
               onLateDrop: @escaping @Sendable () -> Void) async throws
    func stop() async
}

/// The iPhone's own camera as a `FrameSource` (owner's option 2, the default on the
/// Personal signing tier).
///
/// Frames are BGRA, portrait, scaled to `configuration.targetPortraitSize` if the camera
/// delivers another size, stamped with phone-arrival time and a sequence number, and
/// delivered with at most one pending frame per subscriber (`FrameDelivery`). The capture
/// system also discards late frames itself (`alwaysDiscardsLateVideoFrames`).
/// `stop()` ends every `frames()` stream.
public final class PhoneCameraFrameSource: FrameSource {
    public struct Status: Sendable, Equatable {
        public var isRunning: Bool
        public var delivery: FrameDelivery.Stats
        /// Frames AVFoundation discarded because the delegate was still busy.
        public var lateDrops: UInt64
        /// Frames that needed scaling to the target size.
        public var scaledFrames: UInt64
    }

    public let configuration: PhoneCameraConfiguration

    private struct State: Sendable {
        var isRunning = false
        var lateDrops: UInt64 = 0
        var scaledFrames: UInt64 = 0
    }

    private let driver: any CameraCaptureDriving
    private let delivery = FrameDelivery()
    private let scaler: PortraitScaler
    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(configuration: PhoneCameraConfiguration = .default,
                driver: any CameraCaptureDriving = AVCaptureDriver()) {
        self.configuration = configuration
        self.driver = driver
        self.scaler = PortraitScaler(target: configuration.targetPortraitSize)
    }

    public func frames() -> AsyncStream<CameraFrame> {
        delivery.frames()
    }

    public func start() async throws {
        guard !state.withLock({ $0.isRunning }) else { return }
        delivery.reset()
        let delivery = self.delivery
        let scaler = self.scaler
        let state = self.state
        try await driver.start(
            configuration: configuration,
            onFrame: { buffer in
                let arrival = MonotonicTime.now()
                if scaler.matchesTarget(buffer) {
                    delivery.deliver(buffer, arrivalTime: arrival)
                } else if let scaled = scaler.scale(buffer) {
                    state.withLock { $0.scaledFrames += 1 }
                    delivery.deliver(scaled, arrivalTime: arrival)
                }
            },
            onLateDrop: { state.withLock { $0.lateDrops += 1 } }
        )
        state.withLock { $0.isRunning = true }
    }

    public func stop() async {
        await driver.stop()
        state.withLock { $0.isRunning = false }
        delivery.finishAll()
    }

    public var status: Status {
        let s = state.withLock { $0 }
        return Status(isRunning: s.isRunning, delivery: delivery.stats, lateDrops: s.lateDrops, scaledFrames: s.scaledFrames)
    }
}

/// Aspect-fills and centre-crops a buffer to the target portrait size, into pooled BGRA buffers.
final class PortraitScaler: @unchecked Sendable {
    // Guarded by `lock`; CIContext rendering itself is thread-safe.
    private let lock = NSLock()
    private let target: CGSize
    private let context = CIContext(options: [.cacheIntermediates: false])
    private var pool: CVPixelBufferPool?

    init(target: CGSize) {
        self.target = target
    }

    func matchesTarget(_ buffer: CVPixelBuffer) -> Bool {
        CVPixelBufferGetWidth(buffer) == Int(target.width)
            && CVPixelBufferGetHeight(buffer) == Int(target.height)
            && CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA
    }

    func scale(_ buffer: CVPixelBuffer) -> CVPixelBuffer? {
        lock.lock()
        defer { lock.unlock() }
        if pool == nil { pool = Self.makePool(size: target) }
        guard let pool else { return nil }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else { return nil }
        let image = CIImage(cvPixelBuffer: buffer)
        let extent = image.extent
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(target.width / extent.width, target.height / extent.height)
        let scaled = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let dx = (scaled.extent.width - target.width) / 2
        let dy = (scaled.extent.height - target.height) / 2
        let cropped = scaled
            .transformed(by: CGAffineTransform(translationX: -scaled.extent.minX - dx, y: -scaled.extent.minY - dy))
            .cropped(to: CGRect(origin: .zero, size: target))
        context.render(cropped, to: output)
        return output
    }

    static func makePool(size: CGSize) -> CVPixelBufferPool? {
        let attributes: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: Int(size.width),
            kCVPixelBufferHeightKey: Int(size.height),
            kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any](),
        ]
        var pool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(nil, [kCVPixelBufferPoolMinimumBufferCountKey: 3] as CFDictionary,
                                attributes as CFDictionary, &pool)
        return pool
    }
}
