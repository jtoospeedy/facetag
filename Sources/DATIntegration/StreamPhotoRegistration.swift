import CoreGraphics
import CoreImage
import CoreML
import FaceTagCore
import Foundation
import ImageIO
import Vision

/// Measures how the glasses' video stream relates to a full photo taken at the same moment
/// (`Stream.capturePhoto` while streaming). The stream is a horizontally cropped, scaled
/// version of the photo FOV, so the relation is a per-axis scale plus offset.
///
/// Method: assume the stream shows the photo's full height (horizontal crop only), downscale
/// the photo to the stream's height, register the stream against it with Vision
/// (`VNHomographicImageRegistrationRequest`), and read the scale and translation off the
/// homography. Perspective and rotation terms are reported, not used: a real crop has none.
public enum StreamPhotoRegistration {
    public struct Estimate: Sendable, Equatable {
        /// Stream pixels → full-resolution photo pixels.
        public var streamToPhoto: AffineMapping2D
        /// Fraction of the photo's width the stream shows (1 = no horizontal crop).
        public var horizontalCoverage: Double
        /// Fraction of the photo's height the stream shows.
        public var verticalCoverage: Double
        /// Largest rotation/shear/perspective term in the homography (≈0 for a pure crop+scale).
        public var nonAffineResidual: Double

        public init(streamToPhoto: AffineMapping2D, horizontalCoverage: Double, verticalCoverage: Double,
                    nonAffineResidual: Double) {
            self.streamToPhoto = streamToPhoto
            self.horizontalCoverage = horizontalCoverage
            self.verticalCoverage = verticalCoverage
            self.nonAffineResidual = nonAffineResidual
        }
    }

    public enum RegistrationError: Error, Equatable, Sendable {
        case unreadableImage
        case visionFailed(String)
        case implausible(String)
    }

    /// Largest rotation/shear/perspective term accepted from Vision.
    public static let maximumNonAffineTerm = 0.05
    /// Working height for registration (stream px). Smaller is faster; detail stays sufficient.
    public static let workingHeight = 640

    /// Estimates stream px → photo px from one stream frame and one photo of the same scene.
    public static func estimate(streamImage: CGImage, photoImage: CGImage) throws -> Estimate {
        let streamW = Double(streamImage.width), streamH = Double(streamImage.height)
        let photoW = Double(photoImage.width), photoH = Double(photoImage.height)
        guard streamW > 0, streamH > 0, photoW > 0, photoH > 0 else { throw RegistrationError.unreadableImage }

        // Work at a common scale: stream → workingHeight, photo → same height (prior: same vertical FOV).
        let workScale = Double(workingHeight) / streamH
        let streamWork = try resized(streamImage, to: CGSize(width: (streamW * workScale).rounded(), height: Double(workingHeight)))
        let photoWorkScale = Double(workingHeight) / photoH
        let photoWork = try resized(photoImage, to: CGSize(width: (photoW * photoWorkScale).rounded(), height: Double(workingHeight)))

        // Start from the prior (stream = the photo's full height, centred), then refine: crop
        // the photo where the current estimate says the stream is, resize that crop to the
        // stream's size, and register the stream against it. Each pass only has to find a
        // small residual transform, and neither image has empty borders.
        var scaleX = 1.0, scaleY = 1.0
        var offsetX = (Double(photoWork.width) - Double(streamWork.width)) / 2
        var offsetY = 0.0
        var nonAffine = 0.0
        for _ in 0..<refinementPasses {
            let step = try refine(floating: streamWork, reference: photoWork,
                                  estimate: (scaleX, scaleY, offsetX, offsetY))
            (scaleX, scaleY, offsetX, offsetY, nonAffine) = step
        }
        guard nonAffine <= maximumNonAffineTerm else {
            throw RegistrationError.implausible(String(format: "homography has rotation/perspective %.3f", nonAffine))
        }
        guard scaleX > 0.5, scaleX < 2, scaleY > 0.5, scaleY < 2 else {
            throw RegistrationError.implausible(String(format: "scale %.3f × %.3f", scaleX, scaleY))
        }

        // Compose: stream px → work px (× workScale) → photoWork px (registration) → photo px (÷ photoWorkScale).
        let sx = workScale * scaleX / photoWorkScale
        let sy = workScale * scaleY / photoWorkScale
        let ox = offsetX / photoWorkScale
        let oy = offsetY / photoWorkScale
        let mapping = AffineMapping2D(scaleX: sx, scaleY: sy, offsetX: ox, offsetY: oy)
        return Estimate(streamToPhoto: mapping,
                        horizontalCoverage: streamW * sx / photoW,
                        verticalCoverage: streamH * sy / photoH,
                        nonAffineResidual: nonAffine)
    }

    /// Estimates from encoded photo bytes (what `captureInStreamPhoto()` returns) and a stream frame.
    public static func estimate(streamFrame: CVPixelBuffer, photoData: Data) throws -> Estimate {
        guard let source = CGImageSourceCreateWithData(photoData as CFData, nil),
              let photo = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { throw RegistrationError.unreadableImage }
        let ci = CIImage(cvPixelBuffer: streamFrame)
        guard let stream = CIContext(options: [.cacheIntermediates: false]).createCGImage(ci, from: ci.extent)
        else { throw RegistrationError.unreadableImage }
        return try estimate(streamImage: stream, photoImage: photo)
    }

    // MARK: Internals

    /// Registration passes (each re-crops the photo around the current estimate).
    public static let refinementPasses = 3

    /// One refinement pass. `estimate` maps floating px → reference px (top-left origin);
    /// returns the improved mapping and the largest non-affine homography term.
    static func refine(floating: CGImage, reference: CGImage,
                       estimate: (scaleX: Double, scaleY: Double, offsetX: Double, offsetY: Double)) throws
        -> (scaleX: Double, scaleY: Double, offsetX: Double, offsetY: Double, nonAffine: Double) {
        let w = Double(floating.width), h = Double(floating.height)
        // Where the estimate puts the floating image inside the reference, clamped to it.
        var crop = CGRect(x: estimate.offsetX, y: estimate.offsetY, width: w * estimate.scaleX, height: h * estimate.scaleY)
        crop = crop.intersection(CGRect(x: 0, y: 0, width: reference.width, height: reference.height)).integral
        guard crop.width > 16, crop.height > 16, let cropped = reference.cropping(to: crop) else {
            throw RegistrationError.implausible("the estimate left the photo")
        }
        let window = try resized(cropped, to: CGSize(width: w, height: h))
        let residual = try homography(floating: floating, onto: window)
        // floating → window (residual) → crop px (× crop/size) → reference px (+ crop origin).
        let kx = Double(crop.width) / w, ky = Double(crop.height) / h
        return (kx * residual.scaleX, ky * residual.scaleY,
                Double(crop.minX) + kx * residual.offsetX, Double(crop.minY) + ky * residual.offsetY,
                residual.nonAffine)
    }

    /// Vision homography between two same-size images, as scale/offset floating → reference
    /// (top-left origin) plus the largest non-affine term.
    static func homography(floating: CGImage, onto reference: CGImage) throws
        -> (scaleX: Double, scaleY: Double, offsetX: Double, offsetY: Double, nonAffine: Double) {
        let request = VNHomographicImageRegistrationRequest(targetedCGImage: floating, options: [:])
        #if targetEnvironment(simulator)
        // The Simulator's default Vision device fails to create an inference context; use the CPU.
        if let stages = try? request.supportedComputeStageDevices {
            for (stage, devices) in stages {
                if let cpu = devices.first(where: { if case .cpu = $0 { return true } else { return false } }) {
                    request.setComputeDevice(cpu, for: stage)
                }
            }
        }
        #endif
        let handler = VNImageRequestHandler(cgImage: reference, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw RegistrationError.visionFailed(error.localizedDescription)
        }
        guard let observation = request.results?.first else { throw RegistrationError.visionFailed("no result") }
        let m = observation.warpTransform  // column-major 3×3, targeted → reference, bottom-left origin
        let z = Double(m.columns.2.z)
        guard z != 0 else { throw RegistrationError.visionFailed("degenerate homography") }
        let a = Double(m.columns.0.x) / z, b = Double(m.columns.0.y) / z, c = Double(m.columns.0.z) / z
        let d = Double(m.columns.1.x) / z, e = Double(m.columns.1.y) / z, f = Double(m.columns.1.z) / z
        let tx = Double(m.columns.2.x) / z, ty = Double(m.columns.2.y) / z
        // x' = a·x + d·y + tx, y' = b·x + e·y + ty. b, d (rotation/shear) and c, f (perspective) ≈ 0 for a crop.
        let nonAffine = max(abs(b), abs(d), abs(c) * Double(reference.width), abs(f) * Double(reference.height))
        // Bottom-left → top-left (equal heights H): y_top' = e·y_top + (H − e·H − ty).
        let height = Double(reference.height)
        return (a, e, tx, height - e * height - ty, nonAffine)
    }

    static func resized(_ image: CGImage, to size: CGSize) throws -> CGImage {
        let width = Int(size.width), height = Int(size.height)
        guard width > 0, height > 0,
              let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw RegistrationError.unreadableImage }
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let output = context.makeImage() else { throw RegistrationError.unreadableImage }
        return output
    }
}
