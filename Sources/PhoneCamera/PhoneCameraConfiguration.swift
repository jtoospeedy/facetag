import CoreGraphics
import FaceTagCore

/// What `PhoneCameraFrameSource` asks the iPhone camera for (owner's option 2: the iPhone
/// camera stands in for the glasses camera on the Personal signing tier).
public struct PhoneCameraConfiguration: Sendable, Equatable {
    public enum Position: String, Sendable, Equatable, CaseIterable {
        case back
        case front
    }

    public var position: Position
    /// Portrait frame size the pipeline expects (the glasses stream size).
    public var targetPortraitSize: CGSize
    public var frameRate: Double

    public init(position: Position = .back,
                targetPortraitSize: CGSize = CGSize(width: StreamConstants.width, height: StreamConstants.height),
                frameRate: Double = Double(StreamConstants.frameRate)) {
        self.position = position
        self.targetPortraitSize = targetPortraitSize
        self.frameRate = frameRate
    }

    /// Back wide camera, 720×1280 portrait, 15 fps.
    public static let `default` = PhoneCameraConfiguration()

    /// The sensor-native (landscape) size that rotates to `targetPortraitSize`.
    public var targetLandscapeSize: CGSize {
        CGSize(width: max(targetPortraitSize.width, targetPortraitSize.height),
               height: min(targetPortraitSize.width, targetPortraitSize.height))
    }
}

/// A capture format, reduced to what format selection needs (tested without a camera).
public struct CaptureFormatCandidate: Sendable, Equatable {
    /// Index into the device's `formats`.
    public var index: Int
    /// Native (landscape) dimensions.
    public var width: Int
    public var height: Int
    public var minFrameRate: Double
    public var maxFrameRate: Double

    public init(index: Int, width: Int, height: Int, minFrameRate: Double, maxFrameRate: Double) {
        self.index = index
        self.width = width
        self.height = height
        self.minFrameRate = minFrameRate
        self.maxFrameRate = maxFrameRate
    }

    public func supports(frameRate: Double) -> Bool {
        minFrameRate <= frameRate && frameRate <= maxFrameRate
    }
}

/// Picks the capture format closest to the target.
public enum CaptureFormatSelector {
    /// Among formats that support the frame rate: an exact size match; else the smallest
    /// format at least as large as the target on both axes (it is downscaled, never
    /// upscaled); else the largest smaller one. Ties go to the lower device index (Apple
    /// lists the preferred variant first). Nil if no format supports the frame rate.
    public static func select(from candidates: [CaptureFormatCandidate],
                              for configuration: PhoneCameraConfiguration) -> CaptureFormatCandidate? {
        let target = configuration.targetLandscapeSize
        let tw = Int(target.width), th = Int(target.height)
        let usable = candidates.filter { $0.supports(frameRate: configuration.frameRate) }
        guard !usable.isEmpty else { return nil }
        if let exact = usable.filter({ $0.width == tw && $0.height == th }).min(by: { $0.index < $1.index }) {
            return exact
        }
        let larger = usable.filter { $0.width >= tw && $0.height >= th }
        if let smallestLarger = larger.min(by: { ($0.width * $0.height, $0.index) < ($1.width * $1.height, $1.index) }) {
            return smallestLarger
        }
        return usable.max(by: { ($0.width * $0.height, -$0.index) < ($1.width * $1.height, -$1.index) })
    }
}
