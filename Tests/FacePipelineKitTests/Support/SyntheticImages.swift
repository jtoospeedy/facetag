import CoreGraphics
import CoreImage
import CoreVideo
import FaceTagCore
import Foundation

/// In-memory BGRA images for tests: blank frames, markers, checkerboards, blur.
enum SyntheticImages {
    enum Failure: Error {
        case bufferCreationFailed(CVReturn)
        case contextCreationFailed
    }

    /// No colour management, so values pass through Core Image unchanged.
    static let ciContext = CIContext(options: [.workingColorSpace: NSNull(), .outputColorSpace: NSNull()])

    /// A new IOSurface-backed `kCVPixelFormatType_32BGRA` buffer, filled opaque black.
    static func makeBGRABuffer(width: Int, height: Int) throws -> CVPixelBuffer {
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw Failure.bufferCreationFailed(status) }
        try draw(into: buffer) { context in
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
        return buffer
    }

    /// Draws into a BGRA buffer with Core Graphics, in Core Graphics' own coordinates
    /// (origin bottom-left, y up). Memory row 0 is the top of the picture, so a `CGImage`
    /// drawn into the full rect lands upright in stream-pixel order. To place something at
    /// a stream pixel (top-left origin), use y = height − y_stream.
    static func draw(into buffer: CVPixelBuffer, _ body: (CGContext) throws -> Void) throws {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer),
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpace(name: CGColorSpace.sRGB)!,
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { throw Failure.contextCreationFailed }
        try body(context)
    }

    /// Fills discs of `radius` at `points` (top-left-origin pixels) with white.
    static func drawMarkers(at points: [CGPoint], radius: CGFloat, into buffer: CVPixelBuffer) throws {
        let height = CGFloat(CVPixelBufferGetHeight(buffer))
        try draw(into: buffer) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            for p in points {
                let flippedY = height - p.y
                context.fillEllipse(in: CGRect(x: p.x - radius, y: flippedY - radius,
                                               width: radius * 2, height: radius * 2))
            }
        }
    }

    /// A checkerboard of `cell`-pixel squares, black and white.
    static func checkerboard(width: Int, height: Int, cell: Int) throws -> CVPixelBuffer {
        let buffer = try makeBGRABuffer(width: width, height: height)
        try draw(into: buffer) { context in
            context.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
            for row in 0..<(height / cell + 1) {
                for column in 0..<(width / cell + 1) where (row + column).isMultiple(of: 2) {
                    context.fill(CGRect(x: column * cell, y: row * cell, width: cell, height: cell))
                }
            }
        }
        return buffer
    }

    /// A Gaussian-blurred copy of a BGRA buffer, the same size.
    static func gaussianBlurred(_ buffer: CVPixelBuffer, sigma: Double) throws -> CVPixelBuffer {
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let extent = CGRect(x: 0, y: 0, width: width, height: height)
        let input = CIImage(cvPixelBuffer: buffer, options: [.colorSpace: NSNull()])
        let blurred = input.clampedToExtent()
            .applyingGaussianBlur(sigma: sigma)
            .cropped(to: extent)
        let output = try makeBGRABuffer(width: width, height: height)
        ciContext.render(blurred, to: output, bounds: extent, colorSpace: nil)
        return output
    }

    /// The BGRA values at a pixel (top-left origin).
    static func pixel(_ buffer: CVPixelBuffer, x: Int, y: Int) -> (b: UInt8, g: UInt8, r: UInt8, a: UInt8) {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let row = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
            + y * CVPixelBufferGetBytesPerRow(buffer)
        return (row[x * 4], row[x * 4 + 1], row[x * 4 + 2], row[x * 4 + 3])
    }

    /// Brightness-weighted centroid of pixels in a square window around `centre`, or nil
    /// if the window is dark.
    static func brightCentroid(in buffer: CVPixelBuffer, near centre: CGPoint, radius: Int) -> CGPoint? {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let width = CVPixelBufferGetWidth(buffer), height = CVPixelBufferGetHeight(buffer)
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
        var weight = 0.0, sumX = 0.0, sumY = 0.0
        let cx = Int(centre.x.rounded()), cy = Int(centre.y.rounded())
        for y in max(0, cy - radius)...min(height - 1, cy + radius) {
            for x in max(0, cx - radius)...min(width - 1, cx + radius) {
                let g = Double(base[y * bytesPerRow + x * 4 + 1])
                guard g > 40 else { continue }
                // Pixel centres are at +0.5.
                weight += g
                sumX += g * (Double(x) + 0.5)
                sumY += g * (Double(y) + 0.5)
            }
        }
        guard weight > 0 else { return nil }
        return CGPoint(x: sumX / weight, y: sumY / weight)
    }
}
