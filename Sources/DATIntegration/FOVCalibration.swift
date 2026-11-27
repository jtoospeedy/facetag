import CoreGraphics
import FaceTagCore
import Foundation

/// Scale + offset mapping between two 2-D pixel spaces: `p' = (p * scale) + offset`.
public struct AffineMapping2D: Codable, Sendable, Equatable {
    public var scaleX: Double
    public var scaleY: Double
    public var offsetX: Double
    public var offsetY: Double

    public init(scaleX: Double, scaleY: Double, offsetX: Double, offsetY: Double) {
        self.scaleX = scaleX
        self.scaleY = scaleY
        self.offsetX = offsetX
        self.offsetY = offsetY
    }

    public static let identity = AffineMapping2D(scaleX: 1, scaleY: 1, offsetX: 0, offsetY: 0)

    public func apply(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scaleX + offsetX, y: point.y * scaleY + offsetY)
    }

    public func apply(_ rect: CGRect) -> CGRect {
        let origin = apply(rect.origin)
        return CGRect(x: origin.x, y: origin.y, width: rect.width * scaleX, height: rect.height * scaleY).standardized
    }

    /// Maps `source` onto `destination`, preserving aspect ratio, centered (fit).
    public static func aspectFit(source: CGSize, destination: CGSize) -> AffineMapping2D {
        guard source.width > 0, source.height > 0 else { return .identity }
        let scale = min(destination.width / source.width, destination.height / source.height)
        let offsetX = (destination.width - source.width * scale) / 2
        let offsetY = (destination.height - source.height * scale) / 2
        return AffineMapping2D(scaleX: scale, scaleY: scale, offsetX: offsetX, offsetY: offsetY)
    }
}

/// The in-lens display, from Meta's published hardware specs. The SDK exposes no
/// display geometry, so these are UNVERIFIED until the Gate 3/4 calibration measures them.
public enum DisplayGeometry {
    public static let widthPx = 600.0
    public static let heightPx = 600.0
    public static let approximateFOVDegrees = 20.0
    public static var size: CGSize { CGSize(width: widthPx, height: heightPx) }
}

/// Which glasses gyro axis drives each display axis, and with what sign.
public struct GyroAxisMapping: Codable, Sendable, Equatable {
    /// Index into the gyro vector (0 = x, 1 = y, 2 = z) that moves content horizontally.
    public var horizontalAxis: Int
    public var horizontalSign: Double
    /// Index that moves content vertically.
    public var verticalAxis: Int
    public var verticalSign: Double

    public init(horizontalAxis: Int, horizontalSign: Double, verticalAxis: Int, verticalSign: Double) {
        self.horizontalAxis = horizontalAxis
        self.horizontalSign = horizontalSign
        self.verticalAxis = verticalAxis
        self.verticalSign = verticalSign
    }

    /// Starting guess: yaw on y moves content horizontally, pitch on x vertically.
    /// UNVERIFIED: the SDK does not document the glasses' axes. Calibration replaces this.
    public static let uncalibratedGuess = GyroAxisMapping(horizontalAxis: 1, horizontalSign: 1, verticalAxis: 0, verticalSign: 1)
}

/// Everything that maps glasses camera pixels onto the in-lens display.
///
/// Constants, not magic numbers: every field is measured by the calibration routine
/// (Phase 0 answer 16) and documented in README → FOV calibration.
public struct FOVCalibration: Codable, Sendable, Equatable {
    /// Stream pixels → photo pixels. The stream is horizontally cropped vs. the photo;
    /// measured automatically from an in-stream photo + Vision image registration.
    public var streamToPhoto: AffineMapping2D
    /// Stream pixels → display pixels. Measured with the 5-point crosshair routine.
    public var streamToDisplay: AffineMapping2D
    /// Display pixels of overlay shift per radian of head rotation (x, y).
    public var displayPixelsPerRadian: CGVector
    public var gyroAxes: GyroAxisMapping
    /// Added to gyro arrival times before aligning them with frames (ms).
    public var motionClockOffsetMs: Double
    /// False until the owner has run calibration on real glasses.
    public var isCalibrated: Bool
    /// The stream size (px) `streamToPhoto` and `streamToDisplay` are expressed in. Frames
    /// keep the size the SDK delivers (it differs by link and drops on downgrade), so
    /// consumers call `adapted(toStreamSize:)` with the delivered size.
    public var referenceStreamSize: CGSize
    /// When and how well each calibration step was measured, for the Calibrate tab.
    /// Optional, so calibrations saved before Gate 4 still decode.
    public var measurements: CalibrationMeasurements?

    public init(streamToPhoto: AffineMapping2D, streamToDisplay: AffineMapping2D, displayPixelsPerRadian: CGVector,
                gyroAxes: GyroAxisMapping, motionClockOffsetMs: Double, isCalibrated: Bool,
                referenceStreamSize: CGSize = CGSize(width: StreamConstants.width, height: StreamConstants.height)) {
        self.streamToPhoto = streamToPhoto
        self.streamToDisplay = streamToDisplay
        self.displayPixelsPerRadian = displayPixelsPerRadian
        self.gyroAxes = gyroAxes
        self.motionClockOffsetMs = motionClockOffsetMs
        self.isCalibrated = isCalibrated
        self.referenceStreamSize = referenceStreamSize
    }

    /// The same calibration for frames of `size` (same field of view, different resolution):
    /// both stream mappings are rescaled so a point at the same place in the picture maps to
    /// the same display and photo point. Returns `self` when the size already matches.
    public func adapted(toStreamSize size: CGSize) -> FOVCalibration {
        guard size.width > 0, size.height > 0, size != referenceStreamSize,
              referenceStreamSize.width > 0, referenceStreamSize.height > 0 else { return self }
        let kx = referenceStreamSize.width / size.width
        let ky = referenceStreamSize.height / size.height
        func rescale(_ m: AffineMapping2D) -> AffineMapping2D {
            AffineMapping2D(scaleX: m.scaleX * kx, scaleY: m.scaleY * ky, offsetX: m.offsetX, offsetY: m.offsetY)
        }
        var copy = self
        copy.streamToPhoto = rescale(streamToPhoto)
        copy.streamToDisplay = rescale(streamToDisplay)
        copy.referenceStreamSize = size
        return copy
    }

    /// Pre-calibration fallback. Squeezes the whole stream into the display (aspect fit)
    /// so boxes are visible, though not geometrically registered; uses the published
    /// ~20° display FOV for px/rad. The app shows "Uncalibrated" while this is active.
    public static let uncalibrated = FOVCalibration(
        streamToPhoto: .identity,
        streamToDisplay: .aspectFit(
            source: CGSize(width: StreamConstants.width, height: StreamConstants.height),
            destination: DisplayGeometry.size
        ),
        displayPixelsPerRadian: CGVector(
            dx: DisplayGeometry.widthPx / (DisplayGeometry.approximateFOVDegrees * .pi / 180),
            dy: DisplayGeometry.heightPx / (DisplayGeometry.approximateFOVDegrees * .pi / 180)
        ),
        gyroAxes: .uncalibratedGuess,
        motionClockOffsetMs: 0,
        isCalibrated: false,
        referenceStreamSize: CGSize(width: StreamConstants.width, height: StreamConstants.height)
    )
}

extension FOVCalibration: DisplayCoordinateMapping {
    public var displaySize: CGSize { DisplayGeometry.size }

    public func displayRect(forStreamRect rect: CGRect) -> CGRect {
        streamToDisplay.apply(rect)
    }

    public func displayShift(forRotation radians: SIMD3<Float>) -> CGVector {
        func component(_ index: Int) -> Double {
            guard (0..<3).contains(index) else { return 0 }
            return Double(radians[index])
        }
        return CGVector(
            dx: component(gyroAxes.horizontalAxis) * gyroAxes.horizontalSign * displayPixelsPerRadian.dx,
            dy: component(gyroAxes.verticalAxis) * gyroAxes.verticalSign * displayPixelsPerRadian.dy
        )
    }
}
