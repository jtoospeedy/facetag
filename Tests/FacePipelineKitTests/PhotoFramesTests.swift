import CoreGraphics
import CoreVideo
import FacePipelineKit
import FaceTagCore
import Foundation
import ImageIO
import Testing
import UniformTypeIdentifiers

/// An RGBA image, black, with a red square at `red` (top-left-origin pixels).
private func makeImage(width: Int, height: Int, red: CGRect) throws -> CGImage {
    let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                         bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.setFillColor(CGColor(red: 0, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
    context.fill(CGRect(x: red.minX, y: CGFloat(height) - red.maxY, width: red.width, height: red.height))
    return try #require(context.makeImage())
}

/// JPEG bytes of `image` carrying EXIF `orientation`.
private func jpegData(_ image: CGImage, orientation: Int) throws -> Data {
    let data = NSMutableData()
    let destination = try #require(CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil))
    CGImageDestinationAddImage(destination, image, [kCGImagePropertyOrientation: orientation,
                                                    kCGImageDestinationLossyCompressionQuality: 1.0] as CFDictionary)
    #expect(CGImageDestinationFinalize(destination))
    return data as Data
}

/// Red level (0–255) of the pixel at (x, y), top-left origin, in a BGRA buffer.
private func red(at x: Int, _ y: Int, in buffer: CVPixelBuffer) -> UInt8 {
    CVPixelBufferLockBaseAddress(buffer, .readOnly)
    defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
    let base = CVPixelBufferGetBaseAddress(buffer)!.assumingMemoryBound(to: UInt8.self)
    return base[y * CVPixelBufferGetBytesPerRow(buffer) + x * 4 + 2]
}

/// Red level of a decoded image's pixel (top-left origin).
private func red(at x: Int, _ y: Int, in image: CGImage) throws -> UInt8 {
    let buffer = try #require(try? PhotoFrames.aspectFillFrame(
        from: image, size: CGSize(width: image.width, height: image.height)).0.pixelBuffer)
    return red(at: x, y, in: buffer)
}

@Suite("Photo frames (synthetic)")
struct PhotoFramesTests {
    @Test func exifOrientationIsApplied() throws {
        // 200×100 landscape, red square in the top-left corner, stored with orientation 6
        // ("rotate 90° clockwise to display").
        let image = try makeImage(width: 200, height: 100, red: CGRect(x: 0, y: 0, width: 30, height: 30))
        let decoded = try PhotoFrames.decode(jpegData(image, orientation: 6))
        #expect(decoded.width == 100)
        #expect(decoded.height == 200)
        // Rotating clockwise moves the top-left corner to the top-right.
        #expect(try red(at: 90, 10, in: decoded) > 200)
        #expect(try red(at: 10, 10, in: decoded) < 50)
    }

    @Test func decodeRespectsTheSizeLimit() throws {
        let image = try makeImage(width: 4000, height: 3000, red: .zero)
        let decoded = try PhotoFrames.decode(jpegData(image, orientation: 1), maxPixelSize: 1600)
        #expect(max(decoded.width, decoded.height) == 1600)
    }

    @Test func garbageIsUnreadable() {
        #expect(throws: PhotoFrames.Failure.unreadable) { try PhotoFrames.decode(Data("not an image".utf8)) }
    }

    @Test func aspectFitKeepsTheWholeLandscapePhoto() throws {
        let image = try makeImage(width: 4032, height: 3024, red: CGRect(x: 3600, y: 100, width: 300, height: 300))
        let (frame, placement) = try PhotoFrames.aspectFitFrame(from: image)
        #expect(frame.width == StreamConstants.width && frame.height == StreamConstants.height)
        #expect(abs(placement.scale - 720.0 / 4032.0) < 1e-6)
        #expect(abs(placement.offset.x) < 1e-6)
        #expect(abs(placement.offset.y - (1280 - 3024 * 720.0 / 4032.0) / 2) < 1e-6)
        // The square near the right edge survives (aspect-fill would crop it off).
        let inFrame = placement.frameRect(forImageRect: CGRect(x: 3600, y: 100, width: 300, height: 300))
        #expect(red(at: Int(inFrame.midX), Int(inFrame.midY), in: frame.pixelBuffer) > 200)
        let (_, fill) = try PhotoFrames.aspectFillFrame(from: image)
        #expect(fill.frameRect(forImageRect: CGRect(x: 3600, y: 100, width: 300, height: 300)).minX > 720)
    }

    @Test func placementRoundTrips() {
        let placement = PhotoFrames.Placement(scale: 0.25, offset: CGPoint(x: 10, y: -40))
        let rect = CGRect(x: 100, y: 200, width: 80, height: 60)
        let back = placement.imageRect(forFrameRect: placement.frameRect(forImageRect: rect))
        #expect(abs(back.minX - rect.minX) < 1e-9 && abs(back.minY - rect.minY) < 1e-9)
        #expect(abs(back.width - rect.width) < 1e-9 && abs(back.height - rect.height) < 1e-9)
    }

    @Test func closeUpCropMatchesTheFixtureGeometry() {
        let image = CGSize(width: 4032, height: 3024)
        let face = CGRect(x: 2800, y: 1000, width: 300, height: 300)
        let crop = PhotoFrames.closeUpCropRect(imageSize: image, faceInImage: face, faceWidthFraction: 0.35,
                                               frameAspect: 720.0 / 1280.0)
        // Face is 35% of the crop width, centred, with a 9:16 crop.
        #expect(abs(crop.width - 300 / 0.35) <= 1.5)
        #expect(abs(crop.height - crop.width * 16 / 9) <= 2)
        #expect(abs(crop.midX - face.midX) <= 1)
        #expect(abs(crop.midY - face.midY) <= 1)
    }

    @Test func closeUpCropIsClampedInsideTheImage() {
        let image = CGSize(width: 4032, height: 3024)
        let nearEdge = PhotoFrames.closeUpCropRect(imageSize: image, faceInImage: CGRect(x: 3900, y: 2900, width: 120, height: 120),
                                                   faceWidthFraction: 0.35, frameAspect: 720.0 / 1280.0)
        #expect(nearEdge.minX >= 0 && nearEdge.minY >= 0)
        #expect(nearEdge.maxX <= image.width && nearEdge.maxY <= image.height)
        // A face too big for a 35% crop: the crop is limited by the image height (9:16 inside 4:3).
        let huge = PhotoFrames.closeUpCropRect(imageSize: image, faceInImage: CGRect(x: 1000, y: 500, width: 2000, height: 2000),
                                               faceWidthFraction: 0.35, frameAspect: 720.0 / 1280.0)
        #expect(huge.height <= image.height + 1)
        #expect(abs(huge.width / huge.height - 720.0 / 1280.0) < 0.01)
    }

    @Test func closeUpPutsTheFaceInTheMiddleOfTheFrame() throws {
        let face = CGRect(x: 2800, y: 1000, width: 300, height: 300)
        let image = try makeImage(width: 4032, height: 3024, red: face)
        let frame = try PhotoFrames.closeUpFrame(from: image, faceInImage: face)
        #expect(frame.width == 720 && frame.height == 1280)
        #expect(red(at: 360, 640, in: frame.pixelBuffer) > 200)       // centre is the face
        #expect(red(at: 360 - 180, 640, in: frame.pixelBuffer) < 50)  // 35% wide → edges at ±126 px
        #expect(red(at: 360 + 180, 640, in: frame.pixelBuffer) < 50)
    }
}
