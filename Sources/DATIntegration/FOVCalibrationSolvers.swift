import CoreGraphics
import FaceTagCore
import Foundation

/// Why a calibration solve was rejected.
public enum CalibrationSolverError: Error, Equatable, Sendable, CustomStringConvertible {
    case notEnoughSamples(needed: Int, got: Int)
    case mismatchedCounts
    case nonFinite
    /// The points (or rotations) don't vary enough on an axis to measure it.
    case degenerate(String)
    /// The fitted scale is zero, negative or absurd (points entered in the wrong order?).
    case implausibleScale(Double)
    /// The best fit still explains too little of the data.
    case poorFit(axis: String, rSquared: Double)

    public var description: String {
        switch self {
        case .notEnoughSamples(let needed, let got): "Need at least \(needed) samples, got \(got)."
        case .mismatchedCounts: "Stream and display point lists differ in length."
        case .nonFinite: "A sample contains NaN or infinity."
        case .degenerate(let why): "Degenerate input: \(why)."
        case .implausibleScale(let scale): "Implausible scale \(scale)."
        case .poorFit(let axis, let r2): String(format: "Poor %@ fit (R² %.2f).", axis, r2)
        }
    }
}

// MARK: - 5-point display mapping

/// One point of the 5-point routine: where a target appears in the stream, and where on
/// the display the wearer saw the crosshair line up with it.
public struct DisplayCalibrationPair: Sendable, Equatable, Codable {
    public var stream: CGPoint
    public var display: CGPoint

    public init(stream: CGPoint, display: CGPoint) {
        self.stream = stream
        self.display = display
    }
}

/// A solved stream → display mapping with its residuals.
public struct DisplayMappingFit: Sendable, Equatable {
    public var mapping: AffineMapping2D
    /// Distance (display px) between each mapped stream point and its display point.
    public var residualsPx: [Double]
    public var rmsErrorPx: Double
    public var maxErrorPx: Double

    public init(mapping: AffineMapping2D, residualsPx: [Double], rmsErrorPx: Double, maxErrorPx: Double) {
        self.mapping = mapping
        self.residualsPx = residualsPx
        self.rmsErrorPx = rmsErrorPx
        self.maxErrorPx = maxErrorPx
    }
}

/// Least-squares fit of `display = stream * scale + offset` from the 5-point routine.
public enum DisplayMappingSolver {
    public enum Model: Sendable, Equatable {
        /// One scale for both axes (square display pixels; the default).
        case uniformScale
        /// Independent x and y scales.
        case perAxisScale
    }

    /// Fewest pairs accepted (the routine collects 5).
    public static let minimumPairs = 3
    /// Stream points must spread at least this far (standard deviation, stream px) on each
    /// axis the model measures separately, or the scale is unmeasurable.
    /// 12 px (was 20): on the glasses the camera's wide view put the 5 targets only about
    /// 10–40 stream px apart at 360×640. The fit's residual check still rejects garbage.
    public static let minimumSpreadPx = 12.0
    /// Accepted scale range (display px per stream px). The uncalibrated aspect fit is ~0.47.
    public static let plausibleScale: ClosedRange<Double> = 0.05...20

    public static func solve(_ pairs: [DisplayCalibrationPair],
                             model: Model = .uniformScale) throws(CalibrationSolverError) -> DisplayMappingFit {
        guard pairs.count >= minimumPairs else { throw .notEnoughSamples(needed: minimumPairs, got: pairs.count) }
        let values = pairs.flatMap { [$0.stream.x, $0.stream.y, $0.display.x, $0.display.y] }
        guard values.allSatisfy({ $0.isFinite }) else { throw .nonFinite }

        let n = Double(pairs.count)
        let meanSX = pairs.map { Double($0.stream.x) }.reduce(0, +) / n
        let meanSY = pairs.map { Double($0.stream.y) }.reduce(0, +) / n
        let meanDX = pairs.map { Double($0.display.x) }.reduce(0, +) / n
        let meanDY = pairs.map { Double($0.display.y) }.reduce(0, +) / n
        let sxx = pairs.map { pow(Double($0.stream.x) - meanSX, 2) }.reduce(0, +)
        let syy = pairs.map { pow(Double($0.stream.y) - meanSY, 2) }.reduce(0, +)
        let sxdx = pairs.map { (Double($0.stream.x) - meanSX) * (Double($0.display.x) - meanDX) }.reduce(0, +)
        let sydy = pairs.map { (Double($0.stream.y) - meanSY) * (Double($0.display.y) - meanDY) }.reduce(0, +)
        let spreadX = (sxx / n).squareRoot()
        let spreadY = (syy / n).squareRoot()

        let scaleX: Double
        let scaleY: Double
        switch model {
        case .uniformScale:
            guard max(spreadX, spreadY) >= minimumSpreadPx else {
                throw .degenerate("stream points are all within \(minimumSpreadPx) px of each other")
            }
            let scale = (sxdx + sydy) / (sxx + syy)
            scaleX = scale
            scaleY = scale
        case .perAxisScale:
            guard spreadX >= minimumSpreadPx else { throw .degenerate("stream points don't spread horizontally") }
            guard spreadY >= minimumSpreadPx else { throw .degenerate("stream points don't spread vertically") }
            scaleX = sxdx / sxx
            scaleY = sydy / syy
        }
        for scale in [scaleX, scaleY] where !plausibleScale.contains(scale) {
            throw .implausibleScale(scale)
        }
        let mapping = AffineMapping2D(scaleX: scaleX, scaleY: scaleY,
                                      offsetX: meanDX - scaleX * meanSX, offsetY: meanDY - scaleY * meanSY)
        let residuals = pairs.map { pair -> Double in
            let mapped = mapping.apply(pair.stream)
            return hypot(Double(mapped.x - pair.display.x), Double(mapped.y - pair.display.y))
        }
        let rms = (residuals.map { $0 * $0 }.reduce(0, +) / n).squareRoot()
        return DisplayMappingFit(mapping: mapping, residualsPx: residuals, rmsErrorPx: rms,
                                 maxErrorPx: residuals.max() ?? 0)
    }
}

// MARK: - Gyro axes and px/rad

/// One gyro calibration sample: the head rotation integrated from the gyro over an
/// interval (radians, glasses axes) and how far a world-fixed target moved on the display
/// over the same interval (display px).
public struct GyroCalibrationSample: Sendable, Equatable, Codable {
    public var rotation: SIMD3<Float>
    public var displayShift: CGVector

    public init(rotation: SIMD3<Float>, displayShift: CGVector) {
        self.rotation = rotation
        self.displayShift = displayShift
    }
}

public struct GyroAxisFit: Sendable, Equatable {
    public var axes: GyroAxisMapping
    public var displayPixelsPerRadian: CGVector
    /// Fraction of each display axis's shift the chosen gyro axis explains (uncentered R²).
    public var rSquaredHorizontal: Double
    public var rSquaredVertical: Double
}

/// Finds which gyro axis (and sign) moves overlay content horizontally and vertically, and
/// by how many display px per radian, by least squares through the origin
/// (`shift ≈ k · rotation[axis]`) over every axis pairing.
public enum GyroAxisSolver {
    public static let minimumSamples = 4
    /// Each chosen axis must have turned at least this much (RMS rad per 0.2 s window).
    /// 0.01 rad is about 3°/s RMS (was 0.02); at Gate 4 the owner's slow, as-instructed
    /// turns failed the old limit. R² still rejects noise.
    public static let minimumRotationRMS = 0.01
    /// Reject fits that explain less than this.
    public static let minimumRSquared = 0.8
    public static let plausiblePixelsPerRadian: ClosedRange<Double> = 10...100_000

    public static func solve(_ samples: [GyroCalibrationSample]) throws(CalibrationSolverError) -> GyroAxisFit {
        guard samples.count >= minimumSamples else {
            throw .notEnoughSamples(needed: minimumSamples, got: samples.count)
        }
        let finite = samples.allSatisfy {
            $0.rotation.x.isFinite && $0.rotation.y.isFinite && $0.rotation.z.isFinite
                && $0.displayShift.dx.isFinite && $0.displayShift.dy.isFinite
        }
        guard finite else { throw .nonFinite }

        struct AxisFit { var axis: Int; var slope: Double; var rSquared: Double; var rotationRMS: Double }
        func fit(axis: Int, shift: (GyroCalibrationSample) -> Double) -> AxisFit {
            let r = samples.map { Double($0.rotation[axis]) }
            let s = samples.map(shift)
            let rr = r.map { $0 * $0 }.reduce(0, +)
            let ss = s.map { $0 * $0 }.reduce(0, +)
            let rs = zip(r, s).map { $0 * $1 }.reduce(0, +)
            let rms = (rr / Double(samples.count)).squareRoot()
            guard rr > 0, ss > 0 else { return AxisFit(axis: axis, slope: 0, rSquared: 0, rotationRMS: rms) }
            let slope = rs / rr
            let sse = zip(r, s).map { pow($1 - slope * $0, 2) }.reduce(0, +)
            return AxisFit(axis: axis, slope: slope, rSquared: max(0, 1 - sse / ss), rotationRMS: rms)
        }
        let horizontal = (0..<3).map { fit(axis: $0) { Double($0.displayShift.dx) } }
        let vertical = (0..<3).map { fit(axis: $0) { Double($0.displayShift.dy) } }

        var best: (AxisFit, AxisFit)?
        for h in horizontal {
            for v in vertical where v.axis != h.axis {
                if best == nil || h.rSquared + v.rSquared > best!.0.rSquared + best!.1.rSquared { best = (h, v) }
            }
        }
        guard let (h, v) = best else { throw .degenerate("no axis pairing") }
        guard h.rotationRMS >= minimumRotationRMS else { throw .degenerate("too little rotation on the horizontal axis") }
        guard v.rotationRMS >= minimumRotationRMS else { throw .degenerate("too little rotation on the vertical axis") }
        guard h.rSquared >= minimumRSquared else { throw .poorFit(axis: "horizontal", rSquared: h.rSquared) }
        guard v.rSquared >= minimumRSquared else { throw .poorFit(axis: "vertical", rSquared: v.rSquared) }
        for slope in [abs(h.slope), abs(v.slope)] where !plausiblePixelsPerRadian.contains(slope) {
            throw .implausibleScale(slope)
        }
        return GyroAxisFit(
            axes: GyroAxisMapping(horizontalAxis: h.axis, horizontalSign: h.slope < 0 ? -1 : 1,
                                  verticalAxis: v.axis, verticalSign: v.slope < 0 ? -1 : 1),
            displayPixelsPerRadian: CGVector(dx: abs(h.slope), dy: abs(v.slope)),
            rSquaredHorizontal: h.rSquared, rSquaredVertical: v.rSquared)
    }
}

// MARK: - Motion clock offset

/// Estimates `FOVCalibration.motionClockOffsetMs` from a head shake: the lag that best lines
/// up the gyro rate on the horizontal axis with the face box's horizontal velocity in the stream.
public enum MotionClockOffsetSolver {
    public static let minimumSamples = 20
    public static let minimumCorrelation = 0.5

    public struct Fit: Sendable, Equatable {
        /// Add this to gyro arrival times to line them up with frame arrival times.
        public var offsetMs: Double
        /// Normalized correlation at that lag (sign-insensitive).
        public var correlation: Double
    }

    /// - Parameters:
    ///   - gyroRate: gyro angular velocity on the horizontal axis, uniformly resampled.
    ///   - imageVelocity: face-box horizontal velocity in the stream, on the same sample grid.
    ///   - sampleIntervalMs: grid spacing.
    ///   - maxLagMs: search range in each direction.
    public static func solve(gyroRate: [Double], imageVelocity: [Double], sampleIntervalMs: Double,
                             maxLagMs: Double = 300) throws(CalibrationSolverError) -> Fit {
        guard gyroRate.count == imageVelocity.count else { throw .mismatchedCounts }
        guard gyroRate.count >= minimumSamples else {
            throw .notEnoughSamples(needed: minimumSamples, got: gyroRate.count)
        }
        guard sampleIntervalMs > 0, (gyroRate + imageVelocity).allSatisfy({ $0.isFinite }) else { throw .nonFinite }
        let maxLag = min(Int(maxLagMs / sampleIntervalMs), gyroRate.count / 2)
        var bestLag = 0
        var bestCorrelation = 0.0
        for lag in -maxLag...maxLag {
            // Compare gyro[i] with image[i + lag]: a positive lag means the image lags the gyro.
            var a: [Double] = []
            var b: [Double] = []
            for i in gyroRate.indices where imageVelocity.indices.contains(i + lag) {
                a.append(gyroRate[i])
                b.append(imageVelocity[i + lag])
            }
            let c = abs(normalizedCorrelation(a, b))
            if c > bestCorrelation { bestCorrelation = c; bestLag = lag }
        }
        guard bestCorrelation >= minimumCorrelation else { throw .poorFit(axis: "clock offset", rSquared: bestCorrelation) }
        return Fit(offsetMs: Double(bestLag) * sampleIntervalMs, correlation: bestCorrelation)
    }

    static func normalizedCorrelation(_ a: [Double], _ b: [Double]) -> Double {
        guard a.count == b.count, a.count > 1 else { return 0 }
        let n = Double(a.count)
        let meanA = a.reduce(0, +) / n
        let meanB = b.reduce(0, +) / n
        var num = 0.0, da = 0.0, db = 0.0
        for (x, y) in zip(a, b) {
            num += (x - meanA) * (y - meanB)
            da += (x - meanA) * (x - meanA)
            db += (y - meanB) * (y - meanB)
        }
        guard da > 0, db > 0 else { return 0 }
        return num / (da * db).squareRoot()
    }
}

// MARK: - Runtime override

/// Persists the owner's calibration (a runtime override of the `FOVCalibration` constants)
/// in UserDefaults. Calibration is geometry, not biometric data.
public struct FOVCalibrationStore: @unchecked Sendable {
    // UserDefaults is thread-safe; it just isn't annotated Sendable.
    public static let defaultKey = "com.jordanlee.facetag.fovCalibration.v1"

    private let defaults: UserDefaults
    private let key: String

    public init(defaults: UserDefaults = .standard, key: String = FOVCalibrationStore.defaultKey) {
        self.defaults = defaults
        self.key = key
    }

    /// The saved calibration, or `.uncalibrated` if none (or if the saved data is unreadable).
    public func load() -> FOVCalibration {
        guard let data = defaults.data(forKey: key),
              let calibration = try? JSONDecoder().decode(FOVCalibration.self, from: data)
        else { return .uncalibrated }
        return calibration
    }

    public var hasOverride: Bool { defaults.data(forKey: key) != nil }

    public func save(_ calibration: FOVCalibration) throws {
        defaults.set(try JSONEncoder().encode(calibration), forKey: key)
    }

    /// Back to the constants (`.uncalibrated`).
    public func reset() {
        defaults.removeObject(forKey: key)
    }
}

extension FOVCalibration {
    /// This calibration with a new stream → display mapping from the 5-point routine, whose
    /// stream points were measured in frames of `streamSize` (default: this calibration's).
    public func applying(_ fit: DisplayMappingFit, measuredAt streamSize: CGSize? = nil) -> FOVCalibration {
        var copy = streamSize.map { adapted(toStreamSize: $0) } ?? self
        copy.streamToDisplay = fit.mapping
        copy.isCalibrated = true
        return copy
    }

    /// This calibration with measured gyro axes and px/rad.
    public func applying(_ fit: GyroAxisFit) -> FOVCalibration {
        var copy = self
        copy.gyroAxes = fit.axes
        copy.displayPixelsPerRadian = fit.displayPixelsPerRadian
        return copy
    }

    /// This calibration with a measured stream → photo mapping, measured in frames of
    /// `streamSize` (default: this calibration's).
    public func applying(streamToPhoto mapping: AffineMapping2D, measuredAt streamSize: CGSize? = nil) -> FOVCalibration {
        var copy = streamSize.map { adapted(toStreamSize: $0) } ?? self
        copy.streamToPhoto = mapping
        return copy
    }

    /// This calibration with a measured motion clock offset.
    public func applying(motionClockOffsetMs: Double) -> FOVCalibration {
        var copy = self
        copy.motionClockOffsetMs = motionClockOffsetMs
        return copy
    }
}
