import CoreVideo
import FacePipelineKit
import FaceTagCore
import Foundation

/// Synthetic 112×112 BGRA buffers for the embedder tests. No real faces.
///
/// `pattern(_:)` must match `synthetic_pattern` in tools/model-conversion/convert.py
/// pixel for pixel: `EmbeddingReference` holds onnxruntime's embeddings of those images.
enum EmbedderTestBuffers {
    enum BufferError: Error { case create(CVReturn), noBaseAddress }

    static let side = CoreMLFaceEmbedder.inputSide

    /// A BGRA buffer whose pixel (x, y) has the RGB value `rgb(x, y)`.
    static func make(width: Int = side, height: Int = side,
                     format: OSType = kCVPixelFormatType_32BGRA,
                     _ rgb: (Int, Int) -> (UInt8, UInt8, UInt8)) throws -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as [CFString: Any]]
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, format,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw BufferError.create(status) }
        guard format == kCVPixelFormatType_32BGRA else { return buffer }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { throw BufferError.noBaseAddress }
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        for y in 0..<height {
            for x in 0..<width {
                let (r, g, b) = rgb(x, y)
                let p = pixels + y * rowBytes + x * 4
                p[0] = b; p[1] = g; p[2] = r; p[3] = 255
            }
        }
        return buffer
    }

    /// The reference patterns, same formulas as `synthetic_pattern` in convert.py.
    static func pattern(_ variant: Int) throws -> CVPixelBuffer {
        try make { x, y in
            switch variant {
            case 0:
                return (UInt8((x * 2) % 256), UInt8((y * 2) % 256), UInt8(((x + y) * 3) % 256))
            default:
                return (UInt8((255 - y * 2) % 256), UInt8(((x * y) / 7) % 256), UInt8(((x * 5) ^ (y * 3)) % 256))
            }
        }
    }

    /// `pattern(variant)` with red and blue swapped, to show the model is channel-sensitive.
    static func patternSwappedRB(_ variant: Int) throws -> CVPixelBuffer {
        let reference = try pattern(variant)
        CVPixelBufferLockBaseAddress(reference, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(reference, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(reference) else { throw BufferError.noBaseAddress }
        let rowBytes = CVPixelBufferGetBytesPerRow(reference)
        let src = base.assumingMemoryBound(to: UInt8.self)
        return try make { x, y in
            let p = src + y * rowBytes + x * 4
            return (p[0], p[1], p[2])  // r ← stored b, g, b ← stored r
        }
    }

    static func solid(_ value: UInt8) throws -> CVPixelBuffer {
        try make { _, _ in (value, value, value) }
    }

    /// Deterministic noise from a simple LCG.
    static func noise(seed: UInt64) throws -> CVPixelBuffer {
        var state = seed
        func next() -> UInt8 {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return UInt8(truncatingIfNeeded: state >> 56)
        }
        return try make { _, _ in (next(), next(), next()) }
    }

    static func aligned(_ buffer: CVPixelBuffer) -> AlignedFace {
        let detection = FaceDetection(
            box: FaceBox(x: 0, y: 0, width: CGFloat(side), height: CGFloat(side)),
            landmarks: nil, quality: nil, frameSequence: 0, frameTime: MonotonicTime.now())
        return AlignedFace(pixelBuffer: buffer, detection: detection)
    }
}
