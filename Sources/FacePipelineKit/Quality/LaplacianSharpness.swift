import CoreVideo

/// Blur measure: variance of the 4-neighbour Laplacian of a grayscale image.
///
/// Sharp images have strong second derivatives at edges, so their Laplacian varies a
/// lot; blur flattens it. FaceTag measures it on the 112×112 aligned crop, so the value
/// doesn't depend on how large the face was in the frame.
///
/// Gray is BT.601 luma (0.299 R + 0.587 G + 0.114 B) on the 0–255 scale, and the
/// kernel is [0 1 0; 1 −4 1; 0 1 0] over interior pixels: the same definition as
/// OpenCV's `cv2.Laplacian(gray, CV_64F).var()`.
public enum LaplacianSharpness {
    /// Variance of the Laplacian of a `kCVPixelFormatType_32BGRA` buffer, or 0 if the
    /// buffer has the wrong format or is smaller than 3×3.
    public static func variance(ofBGRA buffer: CVPixelBuffer) -> Double {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return 0 }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width >= 3, height >= 3 else { return 0 }

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let bytes = base.assumingMemoryBound(to: UInt8.self)

        var gray = [Double](repeating: 0, count: width * height)
        for y in 0..<height {
            let row = bytes + y * bytesPerRow
            for x in 0..<width {
                let b = Double(row[x * 4]), g = Double(row[x * 4 + 1]), r = Double(row[x * 4 + 2])
                gray[y * width + x] = 0.299 * r + 0.587 * g + 0.114 * b
            }
        }
        return variance(ofGray: gray, width: width, height: height)
    }

    /// Variance of the Laplacian over interior pixels of a row-major grayscale image.
    public static func variance(ofGray gray: [Double], width: Int, height: Int) -> Double {
        guard width >= 3, height >= 3, gray.count == width * height else { return 0 }
        var sum = 0.0, sumSquares = 0.0
        var count = 0.0
        for y in 1..<(height - 1) {
            for x in 1..<(width - 1) {
                let i = y * width + x
                let laplacian = gray[i - width] + gray[i + width] + gray[i - 1] + gray[i + 1] - 4 * gray[i]
                sum += laplacian
                sumSquares += laplacian * laplacian
                count += 1
            }
        }
        let mean = sum / count
        return max(0, sumSquares / count - mean * mean)
    }
}
