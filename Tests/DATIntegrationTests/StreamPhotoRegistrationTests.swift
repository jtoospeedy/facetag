import CoreGraphics
import DATIntegration
import FaceTagCore
import Foundation
import Testing

/// Synthetic scenes: a textured "photo", and a "stream" that is a crop of it scaled to 720×1280.
enum SyntheticScene {
    /// A portrait 3:4 photo full of random rectangles and gradients (lots of registrable detail).
    static func photo(width: Int = 1200, height: Int = 1600, seed: UInt64 = 5) -> CGImage {
        var generator = SeededGenerator(seed: seed)
        let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.setFillColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        for _ in 0..<500 {
            context.setFillColor(red: .random(in: 0...1, using: &generator), green: .random(in: 0...1, using: &generator),
                                 blue: .random(in: 0...1, using: &generator), alpha: 1)
            let w = Double.random(in: 10...120, using: &generator), h = Double.random(in: 10...120, using: &generator)
            context.fill(CGRect(x: .random(in: 0...Double(width), using: &generator),
                                y: .random(in: 0...Double(height), using: &generator), width: w, height: h))
        }
        return context.makeImage()!
    }

    /// Crops `rect` (top-left origin, photo px) out of `photo` and scales it to `size`.
    static func stream(from photo: CGImage, crop rect: CGRect, size: CGSize = CGSize(width: 720, height: 1280)) -> CGImage {
        let cropped = photo.cropping(to: rect)!
        let context = CGContext(data: nil, width: Int(size.width), height: Int(size.height), bitsPerComponent: 8,
                                bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        context.interpolationQuality = .high
        context.draw(cropped, in: CGRect(origin: .zero, size: size))
        return context.makeImage()!
    }
}

@Suite("Stream ↔ photo registration")
struct StreamPhotoRegistrationTests {
    /// Stream = the photo's full height, horizontally cropped to 9:16 (900 of 1200 px), centred.
    @Test func recoversACentredHorizontalCrop() throws {
        let photo = SyntheticScene.photo()
        let crop = CGRect(x: 150, y: 0, width: 900, height: 1600)
        let stream = SyntheticScene.stream(from: photo, crop: crop)
        let estimate = try StreamPhotoRegistration.estimate(streamImage: stream, photoImage: photo)
        let m = estimate.streamToPhoto
        #expect(abs(m.scaleX - 1.25) < 0.02, "scaleX \(m.scaleX)")
        #expect(abs(m.scaleY - 1.25) < 0.02, "scaleY \(m.scaleY)")
        #expect(abs(m.offsetX - 150) < 6, "offsetX \(m.offsetX)")
        #expect(abs(m.offsetY) < 6, "offsetY \(m.offsetY)")
        #expect(abs(estimate.horizontalCoverage - 0.75) < 0.02)
        #expect(abs(estimate.verticalCoverage - 1) < 0.02)
        // A stream point maps onto the same scene point in the photo.
        let mapped = m.apply(CGPoint(x: 360, y: 640))
        #expect(abs(mapped.x - 600) < 6 && abs(mapped.y - 800) < 6)
    }

    /// Off-centre crop, slightly less than full height.
    @Test func recoversAnOffCentreCrop() throws {
        let photo = SyntheticScene.photo(seed: 9)
        let crop = CGRect(x: 90, y: 40, width: 855, height: 1520)  // 9:16
        let stream = SyntheticScene.stream(from: photo, crop: crop)
        let estimate = try StreamPhotoRegistration.estimate(streamImage: stream, photoImage: photo)
        let m = estimate.streamToPhoto
        let expectedScale = 855.0 / 720
        #expect(abs(m.scaleX - expectedScale) < 0.03, "scaleX \(m.scaleX)")
        #expect(abs(m.offsetX - 90) < 8, "offsetX \(m.offsetX)")
        #expect(abs(m.offsetY - 40) < 8, "offsetY \(m.offsetY)")
    }
}
