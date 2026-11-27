import CoreGraphics
import FaceTagCore
import Foundation

// The Gate 4 calibration routine as pure logic: which steps can run, how a crosshair point
// is captured from tracked faces, how the 5 display points are collected and solved, and
// how a head-motion recording becomes gyro axes, px/rad and a clock offset. The app's
// `CalibrationSession` does the I/O (display sends, photo capture, sample collection) and
// feeds the results into `CalibrationFlow`. Everything here is unit-tested without UI.

// MARK: - Measurement record

/// When and how well each calibration step was measured. Stored in `FOVCalibration`.
public struct CalibrationMeasurements: Codable, Sendable, Equatable {
    // Step A: stream ↔ photo.
    public var cameraCropMeasuredAt: Date?
    /// Fraction of the photo's width the stream shows (1 = no horizontal crop).
    public var horizontalCoverage: Double?
    public var verticalCoverage: Double?
    // Step B: stream → display, 5 points.
    public var displayMappingMeasuredAt: Date?
    public var displayMappingStreamSize: CGSize?
    public var displayResidualsPx: [Double]?
    public var displayRMSPx: Double?
    public var displayMaxPx: Double?
    public var displayModel: String?
    // Step C: gyro axes, px/rad, clock offset.
    public var headMotionMeasuredAt: Date?
    public var gyroRSquaredHorizontal: Double?
    public var gyroRSquaredVertical: Double?
    /// Correlation of the clock-offset fit, or nil if the offset was not measurable and kept.
    public var clockOffsetCorrelation: Double?

    public init() {}
}

extension FOVCalibration {
    /// A copy with its measurement record updated.
    public func updatingMeasurements(_ update: (inout CalibrationMeasurements) -> Void) -> FOVCalibration {
        var copy = self
        var record = copy.measurements ?? CalibrationMeasurements()
        update(&record)
        copy.measurements = record
        return copy
    }
}

// MARK: - Step availability

public enum CalibrationStep: String, CaseIterable, Sendable {
    /// A: stream ↔ photo crop and scale (in-stream photo + Vision registration).
    case cameraCrop
    /// B: stream → display, 5-point crosshair routine.
    case displayMapping
    /// C: gyro axes, display px per radian, motion clock offset.
    case headMotion
}

/// What the live session is doing, as the calibration steps need to know it.
public struct CalibrationContext: Sendable, Equatable {
    public var frameSourceKind: FrameSourceKind?
    public var liveRunning: Bool
    public var displayReady: Bool
    public var motionRunning: Bool
    /// Size of the frames being delivered, once one has arrived.
    public var streamSize: CGSize?

    public init(frameSourceKind: FrameSourceKind?, liveRunning: Bool, displayReady: Bool,
                motionRunning: Bool, streamSize: CGSize?) {
        self.frameSourceKind = frameSourceKind
        self.liveRunning = liveRunning
        self.displayReady = displayReady
        self.motionRunning = motionRunning
        self.streamSize = streamSize
    }
}

public enum StepAvailability: Sendable, Equatable {
    case ready
    case unavailable(String)

    public var isReady: Bool { self == .ready }
}

// MARK: - Tracked-face samples

/// One detection cycle's faces, as calibration sees them.
public struct CalibrationTrackSample: Sendable, Equatable {
    /// Arrival time of the frame the faces were detected in.
    public var time: MonotonicTime
    /// Centre of each face detected in that frame (stream px).
    public var faceCenters: [CGPoint]
    /// Size of that frame.
    public var streamSize: CGSize

    public init(time: MonotonicTime, faceCenters: [CGPoint], streamSize: CGSize) {
        self.time = time
        self.faceCenters = faceCenters
        self.streamSize = streamSize
    }
}

// MARK: - Point capture (step B)

/// Turns about half a second of tracked faces into one stream point for a crosshair.
public enum PointCaptureEvaluator {
    /// How long a capture collects detections.
    public static let window: TimeInterval = 0.5
    /// Single-face detections needed in the window (detection runs at about 13 per second).
    public static let minimumSamples = 4
    /// Largest allowed distance of any sample from the mean, as a fraction of the stream width
    /// (about 13 px at 504 px wide). Beyond this the wearer wasn't holding still.
    public static let maxJitterFraction = 0.025

    public struct Capture: Sendable, Equatable {
        /// Mean face centre (stream px).
        public var center: CGPoint
        /// Largest distance of a sample from the mean (stream px).
        public var jitterPx: Double
        public var samples: Int
        public var streamSize: CGSize
    }

    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case noFace
        case multipleFaces(Int)
        case tooFewSamples(got: Int, needed: Int)
        case tooJittery(px: Double, limitPx: Double)
        case streamSizeChanged

        public var description: String {
            switch self {
            case .noFace: "No face was detected. Look at a face so the crosshair sits on its centre."
            case .multipleFaces(let n): "\(n) faces in view. Keep exactly one face in view."
            case .tooFewSamples(let got, let needed): "Only \(got) detections (need \(needed)). Hold still and try again."
            case .tooJittery(let px, let limit):
                String(format: "Head moved too much (%.0f px, limit %.0f px). Hold still and try again.", px, limit)
            case .streamSizeChanged: "The camera resolution changed during the capture. Try again."
            }
        }
    }

    public static func evaluate(_ samples: [CalibrationTrackSample]) throws(Failure) -> Capture {
        if let crowded = samples.map(\.faceCenters.count).max(), crowded > 1 { throw .multipleFaces(crowded) }
        let single = samples.filter { $0.faceCenters.count == 1 }
        guard let size = single.last?.streamSize else { throw .noFace }
        guard single.allSatisfy({ $0.streamSize == size }) else { throw .streamSizeChanged }
        guard single.count >= minimumSamples else { throw .tooFewSamples(got: single.count, needed: minimumSamples) }
        let centers = single.map { $0.faceCenters[0] }
        let n = CGFloat(centers.count)
        let mean = CGPoint(x: centers.map(\.x).reduce(0, +) / n, y: centers.map(\.y).reduce(0, +) / n)
        let jitter = centers.map { Double(hypot($0.x - mean.x, $0.y - mean.y)) }.max() ?? 0
        let limit = maxJitterFraction * Double(size.width)
        guard jitter <= limit else { throw .tooJittery(px: jitter, limitPx: limit) }
        return Capture(center: mean, jitterPx: jitter, samples: single.count, streamSize: size)
    }
}

// MARK: - Display mapping collection (step B)

/// The crosshair positions of the 5-point routine (display px, 600×600 panel): the centre
/// and four inset corners. Inset so the whole crosshair stays on the panel and the corners
/// spread the points for a well-conditioned fit.
public enum DisplayCalibrationTargets {
    /// Centre plus corners pushed out to 80 px from the edges (was 130). On the glasses the
    /// owner's head turns between targets were only about 2°, so the targets go as far
    /// apart as the panel allows.
    public static let points: [CGPoint] = [
        CGPoint(x: 300, y: 300),
        CGPoint(x: 80, y: 80),
        CGPoint(x: 520, y: 80),
        CGPoint(x: 80, y: 520),
        CGPoint(x: 520, y: 520),
    ]
}

/// Pass criteria for a 5-point fit (display px). The live marker is about 48 px, so an RMS
/// under a third of it keeps boxes visibly on faces.
public enum DisplayMappingAcceptance {
    /// About 1° RMS and 2° worst on the ~30 px/° panel. Lining a crosshair up by turning the
    /// head is no more precise than that, and a face box is 100+ px. (Gate 4 hardware: the
    /// earlier 15/30 px limits rejected every attempt.)
    public static let maxRMSPx = 30.0
    public static let maxPointErrorPx = 60.0
    /// "Save anyway" is offered up to this RMS, beyond which the fit is likely garbage
    /// (a capture on the wrong face, or the crosshair not where the wearer looked).
    public static let maxForcedRMSPx = 80.0
    /// Use independent x/y scales only when they cut the RMS error to below this fraction of
    /// the uniform-scale fit's (both pixel grids are square, so uniform is the default).
    public static let perAxisImprovementFactor = 0.7

    public static func isAcceptable(_ fit: DisplayMappingFit) -> Bool {
        fit.rmsErrorPx <= maxRMSPx && fit.maxErrorPx <= maxPointErrorPx
    }
}

/// The stream point captured for each crosshair target.
public struct DisplayMappingCollection: Sendable, Equatable {
    public let targets: [CGPoint]
    public private(set) var streamPoints: [CGPoint?]
    /// Frame size the stream points are expressed in.
    public private(set) var streamSize: CGSize?
    /// Which model the last `solve()` chose.
    public private(set) var lastModel: DisplayMappingSolver.Model?

    public init(targets: [CGPoint] = DisplayCalibrationTargets.points) {
        self.targets = targets
        self.streamPoints = Array(repeating: nil, count: targets.count)
    }

    public var capturedCount: Int { streamPoints.compactMap { $0 }.count }
    public var isComplete: Bool { capturedCount == targets.count }
    public var nextUncaptured: Int? { streamPoints.firstIndex { $0 == nil } }

    /// Stores a capture for target `index`. If the SDK changed the resolution since the
    /// earlier captures, those are rescaled to the new size (same field of view).
    public mutating func record(_ capture: PointCaptureEvaluator.Capture, at index: Int) {
        guard targets.indices.contains(index) else { return }
        if let old = streamSize, old != capture.streamSize, old.width > 0, old.height > 0 {
            let kx = capture.streamSize.width / old.width, ky = capture.streamSize.height / old.height
            streamPoints = streamPoints.map { $0.map { CGPoint(x: $0.x * kx, y: $0.y * ky) } }
        }
        streamSize = capture.streamSize
        streamPoints[index] = capture.center
    }

    public mutating func clear(_ index: Int) {
        guard streamPoints.indices.contains(index) else { return }
        streamPoints[index] = nil
    }

    public var pairs: [DisplayCalibrationPair] {
        zip(streamPoints, targets).compactMap { stream, display in
            stream.map { DisplayCalibrationPair(stream: $0, display: display) }
        }
    }

    /// Solves with a uniform scale, switching to per-axis scales only when that clearly fits
    /// better (`DisplayMappingAcceptance.perAxisImprovementFactor`).
    public mutating func solve() throws(CalibrationSolverError) -> DisplayMappingFit {
        let uniform = try DisplayMappingSolver.solve(pairs, model: .uniformScale)
        if let perAxis = try? DisplayMappingSolver.solve(pairs, model: .perAxisScale),
           perAxis.rmsErrorPx < uniform.rmsErrorPx * DisplayMappingAcceptance.perAxisImprovementFactor {
            lastModel = .perAxisScale
            return perAxis
        }
        lastModel = .uniformScale
        return uniform
    }
}

// MARK: - Head motion (step C)

/// Turns about 6 s of gyro samples plus tracked face positions into gyro axes, display px
/// per radian, and the motion clock offset.
///
/// A world-fixed face moves on the display when the head turns. For each window of about
/// 0.2 s, the gyro is integrated (the same way `OverlayPositioner` does) and paired with
/// how far the face moved on the display (stream centre → `streamToDisplay`). Those pairs go
/// to `GyroAxisSolver`. The clock offset comes from correlating the horizontal gyro rate
/// with the face's horizontal display velocity (`MotionClockOffsetSolver`). If an offset is
/// found, the axes are solved again with it applied.
public enum HeadMotionCalibration {
    /// How long the routine records.
    public static let duration: TimeInterval = 6
    /// Window over which rotation and face shift are compared.
    public static let windowSeconds = 0.2
    /// Windows longer than this span a gap (face lost) and are skipped.
    public static let maxWindowSeconds = 0.6
    public static let minimumFaceSamples = 10
    public static let minimumGyroSamples = 30
    /// Resampling grid for the clock-offset correlation (ms).
    public static let gridMs = 10.0
    public static let maxLagMs = 300.0
    /// Same integration rules as `OverlayPositioner` (values from OverlayKit's constants).
    public static let maxGyroGap: TimeInterval = 0.1
    public static var nominalGyroInterval: TimeInterval { 1.0 / Double(MotionConstants.gyroSamplingHz) }

    public struct Result: Sendable, Equatable {
        public var axisFit: GyroAxisFit
        /// The clock-offset fit, or nil if the correlation was too weak (offset kept).
        public var clockOffset: MotionClockOffsetSolver.Fit?
        /// The offset the final axis fit used (ms, added to gyro arrival times).
        public var motionClockOffsetMs: Double
        public var faceSamples: Int
        public var windows: Int
    }

    public enum Failure: Error, Sendable, Equatable, CustomStringConvertible {
        case noFace(got: Int, needed: Int)
        case noGyro(got: Int, needed: Int)
        case noMotion(String)
        case poorFit(String)

        public var description: String {
            switch self {
            case .noFace(let got, let needed): "Only \(got) single-face detections (need \(needed)). Keep one face in view."
            case .noGyro(let got, let needed): "Only \(got) gyro samples (need \(needed)). Is the glasses motion sensor running?"
            case .noMotion(let why): "Not enough head motion: \(why). Turn left↔right, then up↕down."
            case .poorFit(let why): "The motion didn't fit cleanly: \(why). Move slowly and keep the face in view."
            }
        }
    }

    public static func solve(gyro: [GyroSample], tracks: [CalibrationTrackSample],
                             calibration: FOVCalibration) throws(Failure) -> Result {
        let faces = tracks.filter { $0.faceCenters.count == 1 }.sorted { $0.time < $1.time }
        guard faces.count >= minimumFaceSamples else { throw .noFace(got: faces.count, needed: minimumFaceSamples) }
        let samples = gyro.sorted { $0.arrivalTime < $1.arrivalTime }
        guard samples.count >= minimumGyroSamples else { throw .noGyro(got: samples.count, needed: minimumGyroSamples) }

        // Face positions on the display, in each sample's own stream size.
        let positions: [(MonotonicTime, CGPoint)] = faces.map { face in
            let mapping = calibration.adapted(toStreamSize: face.streamSize).streamToDisplay
            return (face.time, mapping.apply(face.faceCenters[0]))
        }

        func windows(offsetMs: Double) -> [GyroCalibrationSample] {
            var result: [GyroCalibrationSample] = []
            var i = 0
            while i < positions.count {
                guard let j = positions.indices.first(where: { $0 > i && positions[$0].0.seconds(since: positions[i].0) >= windowSeconds })
                else { break }
                let span = positions[j].0.seconds(since: positions[i].0)
                if span <= maxWindowSeconds {
                    let rotation = integrate(samples, from: positions[i].0, to: positions[j].0, offsetSeconds: offsetMs / 1000)
                    let shift = CGVector(dx: positions[j].1.x - positions[i].1.x, dy: positions[j].1.y - positions[i].1.y)
                    result.append(GyroCalibrationSample(rotation: rotation, displayShift: shift))
                }
                i = j
            }
            return result
        }

        func axisFit(offsetMs: Double) throws(Failure) -> (GyroAxisFit, Int) {
            let w = windows(offsetMs: offsetMs)
            do {
                return (try GyroAxisSolver.solve(w), w.count)
            } catch {
                switch error {
                case .notEnoughSamples(_, let got): throw .noFace(got: got, needed: GyroAxisSolver.minimumSamples)
                case .degenerate(let why): throw .noMotion(why)
                default: throw .poorFit(error.description)
                }
            }
        }

        let (first, firstWindows) = try axisFit(offsetMs: calibration.motionClockOffsetMs)
        let offsetFit = clockOffset(samples: samples, positions: positions, axis: first.axes)
        guard let offsetFit else {
            return Result(axisFit: first, clockOffset: nil, motionClockOffsetMs: calibration.motionClockOffsetMs,
                          faceSamples: faces.count, windows: firstWindows)
        }
        let refined = try? axisFit(offsetMs: offsetFit.offsetMs)
        return Result(axisFit: refined?.0 ?? first, clockOffset: offsetFit, motionClockOffsetMs: offsetFit.offsetMs,
                      faceSamples: faces.count, windows: refined?.1 ?? firstWindows)
    }

    /// Integrated rotation over `(start, end]`, with sample times = arrival + offset. Each
    /// sample covers the interval since the previous one (`nominalGyroInterval` for the
    /// first); gaps longer than `maxGyroGap` are not integrated across. Same rules as
    /// `OverlayPositioner.rotation(from:to:)`.
    public static func integrate(_ samples: [GyroSample], from start: MonotonicTime, to end: MonotonicTime,
                                 offsetSeconds: Double) -> SIMD3<Float> {
        guard end > start else { return .zero }
        var total = SIMD3<Float>.zero
        var previous: MonotonicTime?
        let span = end.seconds(since: start)
        for sample in samples {
            let t = sample.arrivalTime.adding(seconds: offsetSeconds)
            defer { previous = t }
            let covered: TimeInterval
            if let previous {
                let gap = t.seconds(since: previous)
                if gap > maxGyroGap { continue }
                covered = gap
            } else {
                covered = nominalGyroInterval
            }
            let lo = max(t.seconds(since: start) - covered, 0)
            let hi = min(t.seconds(since: start), span)
            if hi > lo { total += sample.angularVelocity * Float(hi - lo) }
        }
        return total
    }

    /// Correlates the horizontal gyro rate (raw arrival times) with the face's horizontal
    /// display velocity on a uniform grid. Nil when the overlap is too short or the
    /// correlation too weak.
    static func clockOffset(samples: [GyroSample], positions: [(MonotonicTime, CGPoint)],
                            axis: GyroAxisMapping) -> MotionClockOffsetSolver.Fit? {
        guard let gyroFirst = samples.first?.arrivalTime, let gyroLast = samples.last?.arrivalTime,
              let faceFirst = positions.first?.0, let faceLast = positions.last?.0 else { return nil }
        let start = max(gyroFirst, faceFirst), end = min(gyroLast, faceLast)
        let grid = gridMs / 1000
        let count = Int(end.seconds(since: start) / grid)
        guard count >= MotionClockOffsetSolver.minimumSamples else { return nil }

        var gyroRate: [Double] = []
        var velocity: [Double] = []
        var g = 0
        for k in 0..<count {
            let t = start.adding(seconds: Double(k) * grid)
            while g + 1 < samples.count, samples[g + 1].arrivalTime <= t { g += 1 }
            let w = samples[g].angularVelocity
            let component = (0..<3).contains(axis.horizontalAxis) ? Double(w[axis.horizontalAxis]) : 0
            gyroRate.append(component * axis.horizontalSign)
            let before = displayX(at: t.adding(seconds: -grid / 2), positions)
            let after = displayX(at: t.adding(seconds: grid / 2), positions)
            velocity.append((after - before) / grid)
        }
        return try? MotionClockOffsetSolver.solve(gyroRate: gyroRate, imageVelocity: velocity,
                                                  sampleIntervalMs: gridMs, maxLagMs: maxLagMs)
    }

    /// Display x of the face at `t`, linearly interpolated between detections (clamped at the ends).
    static func displayX(at t: MonotonicTime, _ positions: [(MonotonicTime, CGPoint)]) -> Double {
        guard let first = positions.first, let last = positions.last else { return 0 }
        if t <= first.0 { return Double(first.1.x) }
        if t >= last.0 { return Double(last.1.x) }
        guard let upper = positions.firstIndex(where: { $0.0 >= t }), upper > 0 else { return Double(first.1.x) }
        let a = positions[upper - 1], b = positions[upper]
        let span = b.0.seconds(since: a.0)
        guard span > 0 else { return Double(b.1.x) }
        let f = t.seconds(since: a.0) / span
        return Double(a.1.x) + (Double(b.1.x) - Double(a.1.x)) * f
    }
}

// MARK: - The routine

public enum CalibrationFlowError: Error, Sendable, Equatable, CustomStringConvertible {
    case unavailable(String)
    case wrongPhase
    case noResult
    case fitNotAcceptable(rmsPx: Double, maxPx: Double)

    public var description: String {
        switch self {
        case .unavailable(let why): why
        case .wrongPhase: "Another calibration step is in progress."
        case .noResult: "Nothing to save yet."
        case .fitNotAcceptable(let rms, let max):
            String(format: "Fit too loose (RMS %.0f px, worst %.0f px; need ≤ %.0f / %.0f). Redo the worst points.",
                   rms, max, DisplayMappingAcceptance.maxRMSPx, DisplayMappingAcceptance.maxPointErrorPx)
        }
    }
}

/// The Calibrate tab's state machine. Value type, no I/O: `CalibrationSession` performs each
/// step's side effects and reports the results here. Each `accept…`/`finishCameraCrop` call
/// returns the calibration to save; call `didSave` once it is stored.
public struct CalibrationFlow: Sendable {
    public enum Phase: Sendable, Equatable {
        case idle
        case measuringCrop
        /// Crosshair targets on the glasses, waiting for a capture.
        case displayMapping
        case capturingPoint(Int)
        case headMotionRecording
    }

    public enum CaptureOutcome: Sendable, Equatable {
        /// Captured; the next target to show.
        case next(index: Int, point: CGPoint, capture: PointCaptureEvaluator.Capture)
        /// All points captured; the solved fit (or why it failed).
        case complete(capture: PointCaptureEvaluator.Capture, fit: Result<DisplayMappingFit, CalibrationSolverError>)
        case rejected(PointCaptureEvaluator.Failure)
    }

    /// Text shown when the frame source is the iPhone camera.
    public static let phoneCameraReason = "The iPhone camera isn't head-mounted, so there is no fixed camera-to-display "
        + "geometry to calibrate. Calibration applies to the glasses camera: switch the Live tab to it."

    public private(set) var phase: Phase = .idle
    /// The saved calibration (what the live overlay uses).
    public private(set) var calibration: FOVCalibration
    public private(set) var cropEstimate: StreamPhotoRegistration.Estimate?
    public private(set) var collection = DisplayMappingCollection()
    /// Which crosshair target is on the glasses.
    public private(set) var targetIndex: Int?
    public private(set) var displayFit: DisplayMappingFit?
    public private(set) var displayFitError: CalibrationSolverError?
    public private(set) var headMotion: HeadMotionCalibration.Result?
    public private(set) var lastMessage: String?

    public init(calibration: FOVCalibration) {
        self.calibration = calibration
    }

    public static func availability(of step: CalibrationStep, in context: CalibrationContext,
                                    calibration: FOVCalibration) -> StepAvailability {
        guard context.liveRunning, let kind = context.frameSourceKind else {
            return .unavailable("Start the live session (Live tab) with the glasses camera first.")
        }
        if kind == .phoneCamera { return .unavailable(phoneCameraReason) }
        guard context.streamSize != nil else { return .unavailable("Waiting for the first glasses camera frame.") }
        switch step {
        case .cameraCrop:
            return .ready
        case .displayMapping:
            return context.displayReady ? .ready : .unavailable("The glasses display isn't running.")
        case .headMotion:
            guard kind == .glassesCamera else {
                return .unavailable("Head-motion calibration needs the real glasses IMU (not the mock glasses).")
            }
            guard context.motionRunning else { return .unavailable("The glasses motion sensor isn't running.") }
            guard calibration.measurements?.displayMappingMeasuredAt != nil else {
                return .unavailable("Do step B (display mapping) first: px/rad is measured in display pixels.")
            }
            return .ready
        }
    }

    public func availability(of step: CalibrationStep, in context: CalibrationContext) -> StepAvailability {
        Self.availability(of: step, in: context, calibration: calibration)
    }

    // MARK: Step A

    public mutating func beginCameraCrop(in context: CalibrationContext) throws(CalibrationFlowError) {
        guard phase == .idle else { throw .wrongPhase }
        if case .unavailable(let why) = availability(of: .cameraCrop, in: context) { throw .unavailable(why) }
        phase = .measuringCrop
        lastMessage = nil
    }

    /// The calibration to save after a successful registration.
    public mutating func finishCameraCrop(_ estimate: StreamPhotoRegistration.Estimate, streamSize: CGSize,
                                          at date: Date) -> FOVCalibration {
        phase = .idle
        cropEstimate = estimate
        lastMessage = String(format: "The stream shows %.0f%% of the photo's width and %.0f%% of its height.",
                             estimate.horizontalCoverage * 100, estimate.verticalCoverage * 100)
        return calibration
            .applying(streamToPhoto: estimate.streamToPhoto, measuredAt: streamSize)
            .updatingMeasurements {
                $0.cameraCropMeasuredAt = date
                $0.horizontalCoverage = estimate.horizontalCoverage
                $0.verticalCoverage = estimate.verticalCoverage
            }
    }

    public mutating func failCameraCrop(_ message: String) {
        phase = .idle
        lastMessage = message
    }

    // MARK: Step B

    /// Starts the 5-point routine; returns the first target to show.
    public mutating func beginDisplayMapping(in context: CalibrationContext) throws(CalibrationFlowError) -> CGPoint {
        guard phase == .idle else { throw .wrongPhase }
        if case .unavailable(let why) = availability(of: .displayMapping, in: context) { throw .unavailable(why) }
        collection = DisplayMappingCollection()
        displayFit = nil
        displayFitError = nil
        targetIndex = 0
        phase = .displayMapping
        lastMessage = nil
        return collection.targets[0]
    }

    /// Shows target `index` (to redo it, or to pick a different one).
    public mutating func showTarget(_ index: Int) throws(CalibrationFlowError) -> CGPoint {
        guard phase == .displayMapping else { throw .wrongPhase }
        guard collection.targets.indices.contains(index) else { throw .noResult }
        targetIndex = index
        return collection.targets[index]
    }

    /// Starts collecting detections for the current target; returns its index.
    public mutating func beginCapture() throws(CalibrationFlowError) -> Int {
        guard phase == .displayMapping, let index = targetIndex else { throw .wrongPhase }
        phase = .capturingPoint(index)
        return index
    }

    public mutating func finishCapture(_ samples: [CalibrationTrackSample]) -> CaptureOutcome {
        guard case .capturingPoint(let index) = phase else { return .rejected(.noFace) }
        phase = .displayMapping
        let capture: PointCaptureEvaluator.Capture
        do {
            capture = try PointCaptureEvaluator.evaluate(samples)
        } catch {
            lastMessage = error.description
            return .rejected(error)
        }
        collection.record(capture, at: index)
        if let next = collection.nextUncaptured {
            targetIndex = next
            lastMessage = "Point \(index + 1) captured."
            return .next(index: next, point: collection.targets[next], capture: capture)
        }
        targetIndex = nil
        do {
            let fit = try collection.solve()
            displayFit = fit
            displayFitError = nil
            lastMessage = String(format: "Fit RMS %.1f px, worst %.1f px.", fit.rmsErrorPx, fit.maxErrorPx)
            return .complete(capture: capture, fit: .success(fit))
        } catch {
            displayFit = nil
            displayFitError = error
            lastMessage = error.description
            return .complete(capture: capture, fit: .failure(error))
        }
    }

    /// Clears a captured point so it can be redone; shows its target.
    public mutating func redoPoint(_ index: Int) throws(CalibrationFlowError) -> CGPoint {
        guard phase == .displayMapping else { throw .wrongPhase }
        collection.clear(index)
        displayFit = nil
        displayFitError = nil
        return try showTarget(index)
    }

    /// The calibration to save once the fit passes `DisplayMappingAcceptance`.
    /// Saves the display fit. `force` accepts a fit that misses the acceptance limits (the
    /// owner chose "Save anyway"), as long as its RMS is within `maxForcedRMSPx`.
    public mutating func acceptDisplayMapping(at date: Date, force: Bool = false) throws(CalibrationFlowError) -> FOVCalibration {
        guard phase == .displayMapping else { throw .wrongPhase }
        guard let fit = displayFit, let size = collection.streamSize else { throw .noResult }
        let forcedOK = force && fit.rmsErrorPx <= DisplayMappingAcceptance.maxForcedRMSPx
        guard DisplayMappingAcceptance.isAcceptable(fit) || forcedOK else {
            throw .fitNotAcceptable(rmsPx: fit.rmsErrorPx, maxPx: fit.maxErrorPx)
        }
        phase = .idle
        targetIndex = nil
        let model = collection.lastModel == .perAxisScale ? "per-axis scale" : "uniform scale"
        return calibration.applying(fit, measuredAt: size).updatingMeasurements {
            $0.displayMappingMeasuredAt = date
            $0.displayMappingStreamSize = size
            $0.displayResidualsPx = fit.residualsPx
            $0.displayRMSPx = fit.rmsErrorPx
            $0.displayMaxPx = fit.maxErrorPx
            $0.displayModel = model
        }
    }

    public mutating func cancelDisplayMapping() {
        switch phase {
        case .displayMapping, .capturingPoint: break
        case .idle, .measuringCrop, .headMotionRecording: return
        }
        phase = .idle
        targetIndex = nil
        collection = DisplayMappingCollection()
        displayFit = nil
        displayFitError = nil
    }

    // MARK: Step C

    public mutating func beginHeadMotion(in context: CalibrationContext) throws(CalibrationFlowError) {
        guard phase == .idle else { throw .wrongPhase }
        if case .unavailable(let why) = availability(of: .headMotion, in: context) { throw .unavailable(why) }
        headMotion = nil
        phase = .headMotionRecording
        lastMessage = nil
    }

    @discardableResult
    public mutating func finishHeadMotion(gyro: [GyroSample], tracks: [CalibrationTrackSample])
        -> Result<HeadMotionCalibration.Result, HeadMotionCalibration.Failure> {
        phase = .idle
        do {
            let result = try HeadMotionCalibration.solve(gyro: gyro, tracks: tracks, calibration: calibration)
            headMotion = result
            lastMessage = String(format: "Axes fit R² %.2f / %.2f.", result.axisFit.rSquaredHorizontal,
                                 result.axisFit.rSquaredVertical)
            return .success(result)
        } catch {
            headMotion = nil
            lastMessage = error.description
            return .failure(error)
        }
    }

    public mutating func acceptHeadMotion(at date: Date) throws(CalibrationFlowError) -> FOVCalibration {
        guard phase == .idle else { throw .wrongPhase }
        guard let result = headMotion else { throw .noResult }
        headMotion = nil
        return calibration
            .applying(result.axisFit)
            .applying(motionClockOffsetMs: result.motionClockOffsetMs)
            .updatingMeasurements {
                $0.headMotionMeasuredAt = date
                $0.gyroRSquaredHorizontal = result.axisFit.rSquaredHorizontal
                $0.gyroRSquaredVertical = result.axisFit.rSquaredVertical
                $0.clockOffsetCorrelation = result.clockOffset?.correlation
            }
    }

    // MARK: Saving and reset

    /// Records that `saved` is now what the store holds (and the overlay uses).
    public mutating func didSave(_ saved: FOVCalibration) {
        calibration = saved
    }

    /// Back to the uncalibrated constants (the caller resets the store).
    public mutating func reset() {
        phase = .idle
        calibration = .uncalibrated
        cropEstimate = nil
        collection = DisplayMappingCollection()
        targetIndex = nil
        displayFit = nil
        displayFitError = nil
        headMotion = nil
        lastMessage = "Calibration reset to the uncalibrated constants."
    }

    /// Ends whatever step is running (e.g. the live session stopped).
    public mutating func abort(_ message: String) {
        phase = .idle
        targetIndex = nil
        lastMessage = message
    }
}
