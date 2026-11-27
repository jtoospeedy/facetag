import CoreGraphics
import CoreVideo
import FaceTagCore
import Foundation
import ImageIO

/// Turns a still photo into stream-sized `CameraFrame`s for the pipeline, in memory only.
///
/// Photos are decoded with their EXIF orientation applied, so what Vision sees is upright.
/// Nothing here writes a pixel to disk.
public enum PhotoFrames {
    /// Why a photo could not become a frame.
    public enum Failure: Error, Equatable, CustomStringConvertible {
        case unreadable
        case bufferCreationFailed(CVReturn)
        case contextCreationFailed
        case emptyCrop

        public var description: String {
            switch self {
            case .unreadable: "The image could not be read."
            case .bufferCreationFailed(let status): "Could not create a frame buffer (\(status))."
            case .contextCreationFailed: "Could not create a drawing context."
            case .emptyCrop: "The face crop was empty."
            }
        }
    }

    /// Where an image was drawn inside a frame: frame px = image px × `scale` + `offset`.
    public struct Placement: Sendable, Equatable {
        public let scale: CGFloat
        public let offset: CGPoint

        public init(scale: CGFloat, offset: CGPoint) {
            self.scale = scale
            self.offset = offset
        }

        /// A rect in frame pixels (top-left origin) back in image pixels.
        public func imageRect(forFrameRect rect: CGRect) -> CGRect {
            CGRect(x: (rect.minX - offset.x) / scale, y: (rect.minY - offset.y) / scale,
                   width: rect.width / scale, height: rect.height / scale)
        }

        /// A rect in image pixels in frame pixels.
        public func frameRect(forImageRect rect: CGRect) -> CGRect {
            CGRect(x: rect.minX * scale + offset.x, y: rect.minY * scale + offset.y,
                   width: rect.width * scale, height: rect.height * scale)
        }
    }

    /// The default frame size: the configured stream size (portrait).
    public static let defaultFrameSize = CGSize(width: StreamConstants.width, height: StreamConstants.height)
    /// Long-side limit for the detection pass (keeps 24 MP photos cheap).
    public static let detectionDecodeMaxPixelSize = 1600

    // MARK: - Decoding

    /// Decodes image data with its EXIF orientation applied, no larger than `maxPixelSize`
    /// on its long side (nil = full resolution).
    public static func decode(_ data: Data, maxPixelSize: Int? = nil) throws(Failure) -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { throw .unreadable }
        return try decode(source, maxPixelSize: maxPixelSize)
    }

    /// Decodes an image file with its EXIF orientation applied (see `decode(_:maxPixelSize:)`).
    public static func decode(contentsOf url: URL, maxPixelSize: Int? = nil) throws(Failure) -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw .unreadable }
        return try decode(source, maxPixelSize: maxPixelSize)
    }

    private static func decode(_ source: CGImageSource, maxPixelSize: Int?) throws(Failure) -> CGImage {
        var options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
        ]
        if let maxPixelSize {
            options[kCGImageSourceThumbnailMaxPixelSize] = maxPixelSize
        } else if let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int {
            options[kCGImageSourceThumbnailMaxPixelSize] = max(width, height)
        }
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw .unreadable
        }
        return image
    }

    // MARK: - Frames

    /// The whole image scaled to fit inside `size`, centred on black. Nothing is cropped,
    /// so no face is lost (used for finding the face in landscape photos).
    public static func aspectFitFrame(from image: CGImage, size: CGSize = defaultFrameSize,
                                      sequence: UInt64 = 0) throws(Failure) -> (CameraFrame, Placement) {
        let scale = min(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        return try frame(from: image, size: size, scale: scale, sequence: sequence)
    }

    /// The image scaled to fill `size` and centre-cropped, like a stream frame of a scene
    /// (what the Gate 2 fixtures use).
    public static func aspectFillFrame(from image: CGImage, size: CGSize = defaultFrameSize,
                                       sequence: UInt64 = 0) throws(Failure) -> (CameraFrame, Placement) {
        let scale = max(size.width / CGFloat(image.width), size.height / CGFloat(image.height))
        return try frame(from: image, size: size, scale: scale, sequence: sequence)
    }

    /// A "standing closer" frame: a region of `image` centred on `faceInImage`, sized so the
    /// face spans about `faceWidthFraction` of the frame width, with the frame's aspect ratio,
    /// clamped to the image and scaled to `size`. `faceInImage` is in `image`'s pixels
    /// (top-left origin). Same geometry as the Gate 2 fixture close-ups.
    public static func closeUpFrame(from image: CGImage, faceInImage: CGRect,
                                    faceWidthFraction: CGFloat = EnrollmentConstants.closeUpFaceWidthFraction,
                                    size: CGSize = defaultFrameSize,
                                    sequence: UInt64 = 0) throws(Failure) -> CameraFrame {
        let crop = closeUpCropRect(imageSize: CGSize(width: image.width, height: image.height),
                                   faceInImage: faceInImage, faceWidthFraction: faceWidthFraction,
                                   frameAspect: size.width / size.height)
        guard crop.width >= 1, crop.height >= 1, let cropped = image.cropping(to: crop) else { throw .emptyCrop }
        return try aspectFillFrame(from: cropped, size: size, sequence: sequence).0
    }

    /// The crop rect `closeUpFrame` uses, in image pixels (integral).
    public static func closeUpCropRect(imageSize: CGSize, faceInImage: CGRect,
                                       faceWidthFraction: CGFloat, frameAspect: CGFloat) -> CGRect {
        var cropWidth = min(faceInImage.width / faceWidthFraction, imageSize.width)
        var cropHeight = cropWidth / frameAspect
        if cropHeight > imageSize.height {
            cropHeight = imageSize.height
            cropWidth = cropHeight * frameAspect
        }
        let originX = min(max(0, faceInImage.midX - cropWidth / 2), imageSize.width - cropWidth)
        let originY = min(max(0, faceInImage.midY - cropHeight / 2), imageSize.height - cropHeight)
        return CGRect(x: originX, y: originY, width: cropWidth, height: cropHeight).integral
    }

    private static func frame(from image: CGImage, size: CGSize, scale: CGFloat,
                              sequence: UInt64) throws(Failure) -> (CameraFrame, Placement) {
        let width = Int(size.width.rounded()), height = Int(size.height.rounded())
        let buffer = try makeBGRABuffer(width: width, height: height)
        let drawWidth = CGFloat(image.width) * scale
        let drawHeight = CGFloat(image.height) * scale
        let offset = CGPoint(x: (size.width - drawWidth) / 2, y: (size.height - drawHeight) / 2)
        try draw(into: buffer) { context in
            context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            context.interpolationQuality = .high
            // Core Graphics is bottom-left origin; a centred draw is symmetric, so the
            // top-left offset is the same number.
            context.draw(image, in: CGRect(x: offset.x, y: offset.y, width: drawWidth, height: drawHeight))
        }
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: sequence)
        return (frame, Placement(scale: scale, offset: offset))
    }

    // MARK: - Buffers

    /// An IOSurface-backed, black BGRA buffer.
    static func makeBGRABuffer(width: Int, height: Int) throws(Failure) -> CVPixelBuffer {
        let attributes: [String: Any] = [
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any](),
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
        ]
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
                                         attributes as CFDictionary, &buffer)
        guard status == kCVReturnSuccess, let buffer else { throw .bufferCreationFailed(status) }
        return buffer
    }

    private static func draw(into buffer: CVPixelBuffer, _ body: (CGContext) -> Void) throws(Failure) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(data: CVPixelBufferGetBaseAddress(buffer),
                                      width: CVPixelBufferGetWidth(buffer),
                                      height: CVPixelBufferGetHeight(buffer),
                                      bitsPerComponent: 8,
                                      bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
                                      space: space,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue
                                          | CGBitmapInfo.byteOrder32Little.rawValue)
        else { throw .contextCreationFailed }
        body(context)
    }
}
