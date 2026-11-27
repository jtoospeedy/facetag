import CoreGraphics
import CoreVideo

/// One camera frame handed to the face pipeline.
///
/// Frames are held in memory only and never written anywhere (hard constraint: no
/// frame storage). The pixel buffer is treated as immutable once it has been wrapped,
/// which is why the type is `@unchecked Sendable`: `CVPixelBuffer` is a reference-counted
/// CF object with no Swift concurrency annotation.
public struct CameraFrame: @unchecked Sendable {
    /// Decoded frame. Portrait, in stream pixels (720×1280 at the configured resolution).
    public let pixelBuffer: CVPixelBuffer
    /// When the frame arrived on the phone.
    public let arrivalTime: MonotonicTime
    /// Increases by one per frame delivered by the source; gaps mean frames were dropped upstream.
    public let sequence: UInt64

    public init(pixelBuffer: CVPixelBuffer, arrivalTime: MonotonicTime, sequence: UInt64) {
        self.pixelBuffer = pixelBuffer
        self.arrivalTime = arrivalTime
        self.sequence = sequence
    }

    public var width: Int { CVPixelBufferGetWidth(pixelBuffer) }
    public var height: Int { CVPixelBufferGetHeight(pixelBuffer) }
    public var size: CGSize { CGSize(width: width, height: height) }
}
