import CoreGraphics
import CoreVideo
import FaceTagCore
import Foundation
import ImageIO

/// Real face photos for tests, kept outside git in `Tests/Fixtures/Private/<Person>/`.
///
/// Each photo is decoded in memory with its EXIF orientation applied, then aspect-filled
/// and centre-cropped to exactly the stream frame size (720×1280 portrait), so tests see
/// what the pipeline sees from the glasses. **Nothing is ever written to disk.**
///
/// The folder is looked up in this order:
/// 1. the environment variable `FACETAG_PRIVATE_FIXTURES` (for simulator runs, pass it to
///    xcodebuild as `TEST_RUNNER_FACETAG_PRIVATE_FIXTURES=/path`);
/// 2. a `Private` folder copied into this test bundle at build time (project.yml). This is
///    what works on "My Mac (Designed for iPad)", whose sandbox can't read ~/Desktop;
/// 3. `Tests/Fixtures/Private` next to the sources.
///
/// Tests that need it use
/// `.enabled(if: PrivateFixtures.available)`, so a fresh clone without the photos still
/// passes, with those tests reported as skipped.
enum PrivateFixtures {
    static let environmentKey = "FACETAG_PRIVATE_FIXTURES"
    /// Every fixture frame has this size: the configured glasses stream size.
    static let frameSize = CGSize(width: StreamConstants.width, height: StreamConstants.height)
    /// Decode no larger than this before the final resize (keeps 24 MP photos cheap).
    static let decodeMaxPixelSize = 1600
    static let imageExtensions: Set<String> = ["jpg", "jpeg", "heic", "png"]

    struct Photo: Sendable, CustomStringConvertible {
        let person: String
        let url: URL
        var fileName: String { url.lastPathComponent }
        var description: String { "\(person)/\(fileName)" }
    }

    enum LoadError: Error {
        case unreadable(URL)
        case bufferCreationFailed(CVReturn)
        case contextCreationFailed
    }

    /// This source file's path. Captured here, not as a default argument (which would
    /// be evaluated in the caller's file).
    private static let sourceFile: String = #filePath

    /// Any class in this test bundle, to find the bundle.
    private final class BundleToken {}

    static func directory() -> URL {
        if let override = ProcessInfo.processInfo.environment[environmentKey], !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true).resolvingSymlinksInPath()
        }
        if let bundled = Bundle(for: BundleToken.self).url(forResource: "Private", withExtension: nil),
           (try? bundled.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            return bundled
        }
        // …/Tests/FacePipelineKitTests/Support/PrivateFixtures.swift → …/Tests/Fixtures/Private
        return URL(fileURLWithPath: sourceFile)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Fixtures/Private", isDirectory: true)
            // In agent worktrees the folder is a symlink to the main checkout's copy;
            // the URL-based directory listing does not follow it.
            .resolvingSymlinksInPath()
    }

    /// Person folder names, sorted. Each name is that person's expected identity.
    static var people: [String] {
        let dir = directory()
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles])
        else { return [] }
        return entries
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            .map(\.lastPathComponent)
            .filter { !photos(of: $0).isEmpty }
            .sorted()
    }

    /// The photos of one person, sorted by file name (deterministic splits).
    static func photos(of person: String) -> [Photo] {
        let dir = directory().appendingPathComponent(person, isDirectory: true)
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles])
        else { return [] }
        return entries
            .filter { imageExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { Photo(person: person, url: $0) }
    }

    static var allPhotos: [Photo] { people.flatMap { photos(of: $0) } }

    /// True when at least two people with photos are present.
    static var available: Bool { people.count >= 2 }

    /// The photo as a 720×1280 BGRA stream frame.
    static func frame(for photo: Photo, sequence: UInt64 = 0) throws -> CameraFrame {
        try frame(from: loadImage(at: photo.url), sequence: sequence)
    }

    /// Decodes an image file with its EXIF orientation applied, no larger than
    /// `maxPixelSize` on its long side (nil = full resolution).
    static func loadImage(at url: URL, maxPixelSize: Int? = decodeMaxPixelSize) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { throw LoadError.unreadable(url) }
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
            throw LoadError.unreadable(url)
        }
        return image
    }

    /// A "standing closer" frame: the photo at full resolution, cropped to a 9:16 region
    /// centred on `box` so the face spans about `faceWidthFraction` of the frame width, then
    /// scaled to 720×1280. `box` is the face in `frame(for: photo)` (stream pixels).
    ///
    /// Use this for enrollment captures. The real enrollment flow has the friend about 1 m
    /// from the glasses, and some fixture photos were taken from much further away.
    static func closeUpFrame(for photo: Photo, around box: FaceBox,
                             faceWidthFraction: CGFloat = 0.35, sequence: UInt64 = 0) throws -> CameraFrame {
        let full = try loadImage(at: photo.url, maxPixelSize: nil)
        let imageSize = CGSize(width: full.width, height: full.height)
        // Undo the aspect-fill that `frame(for:)` applied: stream px → full-image px.
        let fill = max(frameSize.width / imageSize.width, frameSize.height / imageSize.height)
        let offsetX = (imageSize.width * fill - frameSize.width) / 2
        let offsetY = (imageSize.height * fill - frameSize.height) / 2
        let faceInImage = CGRect(x: (box.rect.minX + offsetX) / fill, y: (box.rect.minY + offsetY) / fill,
                                 width: box.rect.width / fill, height: box.rect.height / fill)
        // A 9:16 crop with the face at `faceWidthFraction` of its width, clamped to the image.
        var cropWidth = min(faceInImage.width / faceWidthFraction, imageSize.width)
        var cropHeight = cropWidth * frameSize.height / frameSize.width
        if cropHeight > imageSize.height {
            cropHeight = imageSize.height
            cropWidth = cropHeight * frameSize.width / frameSize.height
        }
        let originX = min(max(0, faceInImage.midX - cropWidth / 2), imageSize.width - cropWidth)
        let originY = min(max(0, faceInImage.midY - cropHeight / 2), imageSize.height - cropHeight)
        guard let cropped = full.cropping(to: CGRect(x: originX, y: originY, width: cropWidth, height: cropHeight).integral)
        else { throw LoadError.unreadable(photo.url) }
        return try frame(from: cropped, sequence: sequence)
    }

    /// Aspect-fills and centre-crops `image` into a new 720×1280 BGRA frame.
    static func frame(from image: CGImage, sequence: UInt64 = 0) throws -> CameraFrame {
        let width = Int(frameSize.width), height = Int(frameSize.height)
        let buffer = try SyntheticImages.makeBGRABuffer(width: width, height: height)
        try SyntheticImages.draw(into: buffer) { context in
            let scale = max(frameSize.width / CGFloat(image.width), frameSize.height / CGFloat(image.height))
            let drawWidth = CGFloat(image.width) * scale
            let drawHeight = CGFloat(image.height) * scale
            let rect = CGRect(x: (frameSize.width - drawWidth) / 2,
                              y: (frameSize.height - drawHeight) / 2,
                              width: drawWidth, height: drawHeight)
            context.interpolationQuality = .high
            context.draw(image, in: rect)
        }
        return CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: sequence)
    }
}

/// Where Vision-dependent tests are running, and whether its landmarks can be trusted.
enum VisionTestEnvironment {
    /// False on the iOS Simulator, whose CPU landmark detector returns wrong points that
    /// drift further with every call (seen on iOS 26.5; boxes are fine).
    static var landmarksAreReliable: Bool {
        #if targetEnvironment(simulator)
        false
        #else
        true
        #endif
    }

    static var name: String {
        #if targetEnvironment(simulator)
        "iOS Simulator"
        #else
        ProcessInfo.processInfo.isiOSAppOnMac ? "My Mac (Designed for iPad), not representative of iPhone" : "iOS device"
        #endif
    }
}
