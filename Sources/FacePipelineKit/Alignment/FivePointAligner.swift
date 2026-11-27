import CoreGraphics
import CoreImage
import CoreVideo
import FaceTagCore
import Foundation
import LatencyKit

/// Why a face could not be aligned.
public enum AlignmentError: Error, Equatable, Sendable {
    /// The detection has no five-point landmarks.
    case missingLandmarks
    /// The landmarks are degenerate (e.g. all on one spot), so no transform exists.
    case degenerateLandmarks
    /// The crop buffer pool could not hand out a buffer.
    case pixelBufferUnavailable(CVReturn)
}

/// Aligns a detected face to the 112×112 ArcFace template with a least-squares
/// similarity transform of its five points.
///
/// **Output contract (fixed with the Core ML embedder):** a 112×112
/// `kCVPixelFormatType_32BGRA`, IOSurface-backed `CVPixelBuffer` holding plain 0–255
/// colour values, opaque, with no normalization and no colour management. Pixels that
/// fall outside the source frame are black, as in InsightFace's `norm_crop`.
///
/// The returned `AlignedFace.detection` is the input detection with
/// `quality.sharpness` filled in: the Laplacian variance of this crop.
///
/// Thread-safe: the `CIContext` and the buffer pool are both safe to share.
public final class FivePointAligner: FaceAligning, @unchecked Sendable {
    // @unchecked: CIContext, CVPixelBufferPool and the attribute dictionary are
    // thread-safe CF/ObjC objects without Sendable annotations; nothing is mutated after init.

    /// Reference landmark positions for a 112×112 ArcFace crop (InsightFace template),
    /// in crop pixels with the origin at the top-left, in image order
    /// (left eye, right eye, nose tip, left mouth corner, right mouth corner).
    public static let arcFaceTemplate: [CGPoint] = [
        CGPoint(x: 38.2946, y: 51.6963),
        CGPoint(x: 73.5318, y: 51.5014),
        CGPoint(x: 56.0252, y: 71.7366),
        CGPoint(x: 41.5493, y: 92.3655),
        CGPoint(x: 70.7299, y: 92.2041),
    ]

    /// Crop side length in pixels.
    public static let cropSize = RecognitionConstants.alignedCropSize
    /// Crop pixel format (the embedder's input contract).
    public static let cropPixelFormat = kCVPixelFormatType_32BGRA
    /// Crop buffers kept ready in the pool.
    static let poolMinimumBufferCount = 6

    private let context: CIContext
    /// Nil only if pool creation failed; buffers are then created one by one.
    private let pool: CVPixelBufferPool?
    private let bufferAttributes: CFDictionary
    private let latency: LatencyTracker?
    private let background: CIImage

    /// - Parameter latency: when given, each `align` call is recorded as `PipelineStage.alignment`.
    public init(latency: LatencyTracker? = nil) {
        self.latency = latency
        // No colour management: the crop must carry the frame's raw 0–255 values.
        self.context = CIContext(options: [
            .workingColorSpace: NSNull(),
            .outputColorSpace: NSNull(),
            .cacheIntermediates: false,
        ])
        let side = Self.cropSize
        let bufferAttributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Self.cropPixelFormat,
            kCVPixelBufferWidthKey as String: side,
            kCVPixelBufferHeightKey as String: side,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
        ]
        let poolAttributes: [String: Any] = [
            kCVPixelBufferPoolMinimumBufferCountKey as String: Self.poolMinimumBufferCount,
        ]
        var created: CVPixelBufferPool?
        let status = CVPixelBufferPoolCreate(kCFAllocatorDefault,
                                             poolAttributes as CFDictionary,
                                             bufferAttributes as CFDictionary,
                                             &created)
        self.pool = status == kCVReturnSuccess ? created : nil
        self.bufferAttributes = bufferAttributes as CFDictionary
        self.background = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
    }

    /// The transform from stream pixels to crop pixels for these landmarks.
    public static func transform(for landmarks: FaceLandmarks5) -> SimilarityTransform? {
        SimilarityTransform.estimate(from: landmarks.points, to: arcFaceTemplate)
    }

    public func align(_ detection: FaceDetection, in frame: CameraFrame) throws -> AlignedFace {
        if let latency {
            return try latency.measure(.alignment) { try alignUnmeasured(detection, in: frame) }
        }
        return try alignUnmeasured(detection, in: frame)
    }

    private func alignUnmeasured(_ detection: FaceDetection, in frame: CameraFrame) throws -> AlignedFace {
        guard let landmarks = detection.landmarks else { throw AlignmentError.missingLandmarks }
        guard let toCrop = Self.transform(for: landmarks), toCrop.scale > 0 else {
            throw AlignmentError.degenerateLandmarks
        }

        let crop = try makeCropBuffer()
        let side = CGFloat(Self.cropSize)
        let source = CIImage(cvPixelBuffer: frame.pixelBuffer, options: [.colorSpace: NSNull()])
        let warped = source
            .transformed(by: Self.coreImageTransform(toCrop, frameHeight: CGFloat(frame.height), cropSize: side),
                         highQualityDownsample: true)
            .composited(over: background)
            .cropped(to: CGRect(x: 0, y: 0, width: side, height: side))
        context.render(warped, to: crop, bounds: CGRect(x: 0, y: 0, width: side, height: side), colorSpace: nil)

        var measured = detection
        measured.quality?.sharpness = LaplacianSharpness.variance(ofBGRA: crop)
        return AlignedFace(pixelBuffer: crop, detection: measured)
    }

    /// `toCrop` maps top-left-origin stream pixels to top-left-origin crop pixels. Core
    /// Image works bottom-left-origin, so flip into top-left space, apply, flip back.
    static func coreImageTransform(_ toCrop: SimilarityTransform, frameHeight: CGFloat, cropSize: CGFloat) -> CGAffineTransform {
        let flipFrame = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: frameHeight)
        let flipCrop = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: cropSize)
        return flipFrame.concatenating(toCrop.affine).concatenating(flipCrop)
    }

    private func makeCropBuffer() throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let status: CVReturn
        if let pool {
            status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        } else {
            let side = Self.cropSize
            status = CVPixelBufferCreate(kCFAllocatorDefault, side, side, Self.cropPixelFormat,
                                         bufferAttributes, &buffer)
        }
        guard status == kCVReturnSuccess, let buffer else {
            throw AlignmentError.pixelBufferUnavailable(status)
        }
        return buffer
    }
}
