import CoreGraphics
import DATIntegration
import FaceTagCore
import Foundation
import Testing

/// Shared synthetic set-up: a known stream (504×896) → display (600×600) mapping.
private enum Truth {
    static let streamSize = CGSize(width: 504, height: 896)
    /// Display = stream × 1.6 + offset; the stream centre lands on the display centre.
    static let mapping = AffineMapping2D(scaleX: 1.6, scaleY: 1.6, offsetX: 300 - 1.6 * 252, offsetY: 300 - 1.6 * 448)

    static func stream(forDisplay d: CGPoint, size: CGSize = streamSize) -> CGPoint {
        let s = CGPoint(x: (d.x - mapping.offsetX) / mapping.scaleX, y: (d.y - mapping.offsetY) / mapping.scaleY)
        return CGPoint(x: s.x * size.width / streamSize.width, y: s.y * size.height / streamSize.height)
    }

    static let runningGlasses = CalibrationContext(frameSourceKind: .glassesCamera, liveRunning: true, displayReady: true,
                                                   motionRunning: true, streamSize: streamSize)

    /// Detection cycles at about 13 per second around `center`, with ±`jitter` px noise.
    static func samples(around center: CGPoint, count: Int = 7, jitter: Double = 1.5, size: CGSize = streamSize,
                        faces: Int = 1, seed: UInt64 = 1, start: UInt64 = 1_000_000_000) -> [CalibrationTrackSample] {
        var rng = SeededGenerator(seed: seed)
        return (0..<count).map { i in
            let p = CGPoint(x: center.x + Double.random(in: -jitter...jitter, using: &rng),
                            y: center.y + Double.random(in: -jitter...jitter, using: &rng))
            let centers = Array(repeating: p, count: faces)
            return CalibrationTrackSample(time: MonotonicTime(nanoseconds: start + UInt64(i) * 75_000_000),
                                          faceCenters: centers, streamSize: size)
        }
    }
}

@Suite("Calibration: step availability")
struct CalibrationAvailabilityTests {
    @Test func phoneCameraDisablesEveryStep() {
        let context = CalibrationContext(frameSourceKind: .phoneCamera, liveRunning: true, displayReady: true,
                                         motionRunning: false, streamSize: CGSize(width: 720, height: 1280))
        for step in CalibrationStep.allCases {
            #expect(CalibrationFlow.availability(of: step, in: context, calibration: .uncalibrated)
                    == .unavailable(CalibrationFlow.phoneCameraReason))
        }
    }

    @Test func nothingRunsWithoutALiveSession() {
        let context = CalibrationContext(frameSourceKind: nil, liveRunning: false, displayReady: false,
                                         motionRunning: false, streamSize: nil)
        for step in CalibrationStep.allCases {
            #expect(!CalibrationFlow.availability(of: step, in: context, calibration: .uncalibrated).isReady)
        }
    }

    @Test func glassesCameraEnablesAAndB_CNeedsBFirst() {
        let context = Truth.runningGlasses
        #expect(CalibrationFlow.availability(of: .cameraCrop, in: context, calibration: .uncalibrated) == .ready)
        #expect(CalibrationFlow.availability(of: .displayMapping, in: context, calibration: .uncalibrated) == .ready)
        #expect(!CalibrationFlow.availability(of: .headMotion, in: context, calibration: .uncalibrated).isReady)
        let afterB = FOVCalibration.uncalibrated.updatingMeasurements { $0.displayMappingMeasuredAt = Date() }
        #expect(CalibrationFlow.availability(of: .headMotion, in: context, calibration: afterB) == .ready)
    }

    @Test func missingPiecesAreExplained() {
        var context = Truth.runningGlasses
        context.streamSize = nil
        #expect(!CalibrationFlow.availability(of: .cameraCrop, in: context, calibration: .uncalibrated).isReady)
        context = Truth.runningGlasses
        context.displayReady = false
        #expect(!CalibrationFlow.availability(of: .displayMapping, in: context, calibration: .uncalibrated).isReady)
        let afterB = FOVCalibration.uncalibrated.updatingMeasurements { $0.displayMappingMeasuredAt = Date() }
        context = Truth.runningGlasses
        context.motionRunning = false
        #expect(!CalibrationFlow.availability(of: .headMotion, in: context, calibration: afterB).isReady)
        context = Truth.runningGlasses
        context.frameSourceKind = .mockGlasses
        #expect(CalibrationFlow.availability(of: .displayMapping, in: context, calibration: afterB) == .ready)
        #expect(!CalibrationFlow.availability(of: .headMotion, in: context, calibration: afterB).isReady)
    }

    @Test func beginningAnUnavailableStepThrowsItsReason() {
        var flow = CalibrationFlow(calibration: .uncalibrated)
        let phone = CalibrationContext(frameSourceKind: .phoneCamera, liveRunning: true, displayReady: true,
                                       motionRunning: false, streamSize: CGSize(width: 720, height: 1280))
        #expect(throws: CalibrationFlowError.unavailable(CalibrationFlow.phoneCameraReason)) {
            try flow.beginDisplayMapping(in: phone)
        }
        #expect(flow.phase == .idle)
    }
}

@Suite("Calibration: point capture")
struct PointCaptureTests {
    @Test func aStableSingleFaceGivesItsMeanCentre() throws {
        let capture = try PointCaptureEvaluator.evaluate(Truth.samples(around: CGPoint(x: 200, y: 400)))
        #expect(abs(capture.center.x - 200) < 2 && abs(capture.center.y - 400) < 2)
        #expect(capture.jitterPx < 3)
        #expect(capture.samples == 7)
        #expect(capture.streamSize == Truth.streamSize)
    }

    @Test func aMovingHeadIsRejected() {
        let error = #expect(throws: PointCaptureEvaluator.Failure.self) {
            try PointCaptureEvaluator.evaluate(Truth.samples(around: CGPoint(x: 200, y: 400), jitter: 40))
        }
        guard case .tooJittery(let px, let limit)? = error else {
            Issue.record("expected tooJittery, got \(String(describing: error))")
            return
        }
        #expect(px > limit)
        #expect(abs(limit - 0.025 * 504) < 1e-9)
    }

    @Test func twoFacesAreRejected() {
        #expect(throws: PointCaptureEvaluator.Failure.multipleFaces(2)) {
            try PointCaptureEvaluator.evaluate(Truth.samples(around: CGPoint(x: 200, y: 400), faces: 2))
        }
    }

    @Test func noFaceOrTooFewDetectionsAreRejected() {
        #expect(throws: PointCaptureEvaluator.Failure.noFace) {
            try PointCaptureEvaluator.evaluate(Truth.samples(around: .zero, faces: 0))
        }
        #expect(throws: PointCaptureEvaluator.Failure.tooFewSamples(got: 2, needed: PointCaptureEvaluator.minimumSamples)) {
            try PointCaptureEvaluator.evaluate(Truth.samples(around: CGPoint(x: 200, y: 400), count: 2))
        }
    }

    @Test func aResolutionChangeMidCaptureIsRejected() {
        var samples = Truth.samples(around: CGPoint(x: 200, y: 400), count: 4)
        samples += Truth.samples(around: CGPoint(x: 143, y: 286), count: 3, size: CGSize(width: 360, height: 640))
        #expect(throws: PointCaptureEvaluator.Failure.streamSizeChanged) {
            try PointCaptureEvaluator.evaluate(samples)
        }
    }
}

@Suite("Calibration: 5-point display mapping")
struct DisplayMappingFlowTests {
    /// Runs the whole routine, capturing every target at its true stream point.
    private func capturedFlow(noise: Double = 1.5, size: CGSize = Truth.streamSize,
                              perturb: (Int, CGPoint) -> CGPoint = { $1 }) throws -> CalibrationFlow {
        var flow = CalibrationFlow(calibration: .uncalibrated)
        var point = try flow.beginDisplayMapping(in: Truth.runningGlasses)
        for step in 0..<DisplayCalibrationTargets.points.count {
            #expect(point == DisplayCalibrationTargets.points[step])
            let index = try flow.beginCapture()
            #expect(index == step)
            let center = perturb(index, Truth.stream(forDisplay: point, size: size))
            switch flow.finishCapture(Truth.samples(around: center, jitter: noise, size: size, seed: UInt64(step + 1))) {
            case .next(let next, let nextPoint, _):
                #expect(next == step + 1)
                point = nextPoint
            case .complete:
                #expect(step == DisplayCalibrationTargets.points.count - 1)
            case .rejected(let failure):
                Issue.record("capture \(step) rejected: \(failure)")
            }
        }
        return flow
    }

    @Test func fiveCapturesRecoverTheTrueMappingAndSaveIt() throws {
        var flow = try capturedFlow()
        let fit = try #require(flow.displayFit)
        #expect(abs(fit.mapping.scaleX - 1.6) < 0.02)
        #expect(abs(fit.mapping.offsetX - Truth.mapping.offsetX) < 5)
        #expect(abs(fit.mapping.offsetY - Truth.mapping.offsetY) < 5)
        #expect(DisplayMappingAcceptance.isAcceptable(fit))

        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let calibration = try flow.acceptDisplayMapping(at: date)
        #expect(flow.phase == .idle)
        #expect(calibration.isCalibrated)
        #expect(calibration.referenceStreamSize == Truth.streamSize)
        #expect(abs(calibration.streamToDisplay.scaleX - 1.6) < 0.02)
        #expect(calibration.measurements?.displayMappingMeasuredAt == date)
        #expect(calibration.measurements?.displayResidualsPx?.count == 5)
        #expect(calibration.measurements?.displayModel == "uniform scale")

        // Saved and loaded through the store, it survives intact.
        let defaults = try #require(UserDefaults(suiteName: "CalibrationFlowTests.\(UUID().uuidString)"))
        let store = FOVCalibrationStore(defaults: defaults)
        try store.save(calibration)
        #expect(store.load() == calibration)
        flow.didSave(calibration)
        #expect(flow.calibration == calibration)

        // A face at the stream point for a target now maps onto that target.
        let mapped = store.load().displayRect(forStreamRect: CGRect(origin: Truth.stream(forDisplay: CGPoint(x: 520, y: 80)),
                                                                     size: .zero))
        #expect(abs(mapped.midX - 520) < 4 && abs(mapped.midY - 80) < 4)
    }

    @Test func aRejectedCaptureKeepsTheSameTarget() throws {
        var flow = CalibrationFlow(calibration: .uncalibrated)
        _ = try flow.beginDisplayMapping(in: Truth.runningGlasses)
        _ = try flow.beginCapture()
        let outcome = flow.finishCapture(Truth.samples(around: CGPoint(x: 252, y: 448), jitter: 60))
        guard case .rejected(.tooJittery) = outcome else {
            Issue.record("expected a jitter rejection, got \(outcome)")
            return
        }
        #expect(flow.phase == .displayMapping)
        #expect(flow.targetIndex == 0)
        #expect(flow.collection.capturedCount == 0)
    }

    @Test func aBadPointFailsAcceptanceAndRedoFixesIt() throws {
        // Point 3 (index 2) captured 120 stream px off: the wearer wasn't on the face.
        var flow = try capturedFlow(perturb: { index, p in index == 2 ? CGPoint(x: p.x + 120, y: p.y) : p })
        let loose = try #require(flow.displayFit)
        #expect(!DisplayMappingAcceptance.isAcceptable(loose))
        let rejection = #expect(throws: CalibrationFlowError.self) {
            try flow.acceptDisplayMapping(at: Date())
        }
        guard case .fitNotAcceptable? = rejection else {
            Issue.record("expected fitNotAcceptable, got \(String(describing: rejection))")
            return
        }

        let point = try flow.redoPoint(2)
        #expect(point == DisplayCalibrationTargets.points[2])
        #expect(flow.displayFit == nil)
        #expect(flow.collection.capturedCount == 4)
        _ = try flow.beginCapture()
        guard case .complete(_, .success(let fit)) = flow.finishCapture(Truth.samples(around: Truth.stream(forDisplay: point))) else {
            Issue.record("redo did not complete the routine")
            return
        }
        #expect(DisplayMappingAcceptance.isAcceptable(fit))
        _ = try flow.acceptDisplayMapping(at: Date())
    }

    @Test func aResolutionDropMidRoutineRescalesEarlierPoints() throws {
        let small = CGSize(width: 360, height: 640)
        // First two captures at 504×896, the rest after the SDK lowered the stream to 360×640.
        var flow = CalibrationFlow(calibration: .uncalibrated)
        var point = try flow.beginDisplayMapping(in: Truth.runningGlasses)
        for step in 0..<5 {
            let size = step < 2 ? Truth.streamSize : small
            _ = try flow.beginCapture()
            let outcome = flow.finishCapture(Truth.samples(around: Truth.stream(forDisplay: point, size: size),
                                                           size: size, seed: UInt64(step + 10)))
            if case .next(_, let next, _) = outcome { point = next }
        }
        let calibration = try flow.acceptDisplayMapping(at: Date())
        #expect(calibration.referenceStreamSize == small)
        let back = calibration.adapted(toStreamSize: Truth.streamSize)
        #expect(abs(back.streamToDisplay.scaleX - 1.6) < 0.03)
        #expect(abs(back.streamToDisplay.offsetX - Truth.mapping.offsetX) < 6)
    }

    @Test func cancelClearsEverything() throws {
        var flow = try capturedFlow()
        flow.cancelDisplayMapping()
        #expect(flow.phase == .idle)
        #expect(flow.displayFit == nil)
        #expect(flow.collection.capturedCount == 0)
        #expect(flow.calibration == .uncalibrated)
    }

    @Test func stepsDoNotOverlap() throws {
        var flow = CalibrationFlow(calibration: .uncalibrated)
        _ = try flow.beginDisplayMapping(in: Truth.runningGlasses)
        #expect(throws: CalibrationFlowError.wrongPhase) { try flow.beginCameraCrop(in: Truth.runningGlasses) }
        let afterB = FOVCalibration.uncalibrated.updatingMeasurements { $0.displayMappingMeasuredAt = Date() }
        var flowB = CalibrationFlow(calibration: afterB)
        try flowB.beginHeadMotion(in: Truth.runningGlasses)
        #expect(throws: CalibrationFlowError.wrongPhase) { try flowB.beginDisplayMapping(in: Truth.runningGlasses) }
    }
}

@Suite("Calibration: camera crop, reset, persistence")
struct CalibrationRecordTests {
    @Test func cameraCropIsRecorded() throws {
        var flow = CalibrationFlow(calibration: .uncalibrated)
        try flow.beginCameraCrop(in: Truth.runningGlasses)
        #expect(flow.phase == .measuringCrop)
        let estimate = StreamPhotoRegistration.Estimate(
            streamToPhoto: AffineMapping2D(scaleX: 1.6, scaleY: 1.6, offsetX: 230, offsetY: 0),
            horizontalCoverage: 0.75, verticalCoverage: 1.0, nonAffineResidual: 0.001)
        let date = Date(timeIntervalSince1970: 1_800_000_100)
        let calibration = flow.finishCameraCrop(estimate, streamSize: Truth.streamSize, at: date)
        #expect(flow.phase == .idle)
        #expect(calibration.streamToPhoto == estimate.streamToPhoto)
        #expect(calibration.referenceStreamSize == Truth.streamSize)
        #expect(calibration.measurements?.horizontalCoverage == 0.75)
        #expect(calibration.measurements?.cameraCropMeasuredAt == date)
        #expect(!calibration.isCalibrated, "the crop alone doesn't register the overlay")
    }

    @Test func resetGoesBackToTheConstants() throws {
        let defaults = try #require(UserDefaults(suiteName: "CalibrationFlowTests.reset.\(UUID().uuidString)"))
        let store = FOVCalibrationStore(defaults: defaults)
        let saved = FOVCalibration.uncalibrated.applying(
            DisplayMappingFit(mapping: Truth.mapping, residualsPx: [1], rmsErrorPx: 1, maxErrorPx: 1),
            measuredAt: Truth.streamSize)
        try store.save(saved)
        var flow = CalibrationFlow(calibration: store.load())
        #expect(flow.calibration.isCalibrated)
        store.reset()
        flow.reset()
        #expect(flow.calibration == .uncalibrated)
        #expect(store.load() == .uncalibrated)
        #expect(!store.hasOverride)
    }

    @Test func calibrationsSavedBeforeMeasurementsExistedStillDecode() throws {
        // A Gate 3 calibration: no `measurements` key.
        var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(FOVCalibration.uncalibrated))
                                as? [String: Any])
        json.removeValue(forKey: "measurements")
        let data = try JSONSerialization.data(withJSONObject: json)
        let decoded = try JSONDecoder().decode(FOVCalibration.self, from: data)
        #expect(decoded == .uncalibrated)
        #expect(decoded.measurements == nil)

        let measured = FOVCalibration.uncalibrated.updatingMeasurements { $0.displayRMSPx = 3.5 }
        #expect(try JSONDecoder().decode(FOVCalibration.self, from: JSONEncoder().encode(measured)) == measured)
    }
}

@Suite("Calibration: head motion")
struct HeadMotionCalibrationTests {
    /// Truth: yaw on gyro y moves the world left (sign −1) at 800 px/rad; pitch on gyro x
    /// moves it down (+1) at 650 px/rad. Gyro samples arrive 40 ms later than the frames
    /// showing the same moment, so the correct offset is −40 ms.
    static let horizontalPxPerRad = 800.0
    static let verticalPxPerRad = 650.0
    static let gyroLateMs = 40.0

    /// The display mapping in use when recording (a finished step B).
    static let calibration = FOVCalibration.uncalibrated
        .applying(DisplayMappingFit(mapping: Truth.mapping, residualsPx: [1], rmsErrorPx: 1, maxErrorPx: 1),
                  measuredAt: Truth.streamSize)
        .updatingMeasurements { $0.displayMappingMeasuredAt = Date() }

    static func yaw(_ t: Double) -> Double { t < 3 ? 0.15 * sin(2 * .pi * t / 1.5) : 0 }
    static func pitch(_ t: Double) -> Double { t >= 3 ? 0.12 * sin(2 * .pi * (t - 3) / 1.5) : 0 }

    static func recording(still: Bool = false, faces: Bool = true) -> ([GyroSample], [CalibrationTrackSample]) {
        let base: UInt64 = 5_000_000_000
        func time(_ t: Double) -> MonotonicTime { MonotonicTime(nanoseconds: base + UInt64((t * 1e9).rounded())) }
        let yawRate: (Double) -> Double = { t in still || t >= 3 ? 0 : 0.15 * (2 * .pi / 1.5) * cos(2 * .pi * t / 1.5) }
        let pitchRate: (Double) -> Double = { t in still || t < 3 ? 0 : 0.12 * (2 * .pi / 1.5) * cos(2 * .pi * (t - 3) / 1.5) }
        let gyro = stride(from: 0.0, through: 6.0, by: 1.0 / 60).map { t in
            GyroSample(arrivalTime: time(t + gyroLateMs / 1000), deviceTimestampNs: Int64(t * 1e9),
                       angularVelocity: SIMD3<Float>(Float(pitchRate(t)), Float(yawRate(t)), 0))
        }
        let tracks = stride(from: 0.0, through: 6.0, by: 0.075).map { t -> CalibrationTrackSample in
            let y = still ? 0 : yaw(t), p = still ? 0 : pitch(t)
            let display = CGPoint(x: 300 - horizontalPxPerRad * y, y: 300 + verticalPxPerRad * p)
            return CalibrationTrackSample(time: time(t), faceCenters: faces ? [Truth.stream(forDisplay: display)] : [],
                                          streamSize: Truth.streamSize)
        }
        return (gyro, tracks)
    }

    @Test func recoversAxesSignsPxPerRadAndClockOffset() throws {
        let (gyro, tracks) = Self.recording()
        let result = try HeadMotionCalibration.solve(gyro: gyro, tracks: tracks, calibration: Self.calibration)
        let fit = result.axisFit
        #expect(fit.axes.horizontalAxis == 1)
        #expect(fit.axes.horizontalSign == -1)
        #expect(fit.axes.verticalAxis == 0)
        #expect(fit.axes.verticalSign == 1)
        #expect(abs(fit.displayPixelsPerRadian.dx - Self.horizontalPxPerRad) / Self.horizontalPxPerRad < 0.05)
        #expect(abs(fit.displayPixelsPerRadian.dy - Self.verticalPxPerRad) / Self.verticalPxPerRad < 0.05)
        #expect(fit.rSquaredHorizontal > 0.95 && fit.rSquaredVertical > 0.95)
        let offset = try #require(result.clockOffset)
        #expect(abs(offset.offsetMs + Self.gyroLateMs) <= 20, "offset \(offset.offsetMs) ms")
        #expect(abs(result.motionClockOffsetMs - offset.offsetMs) < 1e-9)
    }

    @Test func theFlowSavesTheFit() throws {
        var flow = CalibrationFlow(calibration: Self.calibration)
        try flow.beginHeadMotion(in: Truth.runningGlasses)
        #expect(flow.phase == .headMotionRecording)
        let (gyro, tracks) = Self.recording()
        guard case .success = flow.finishHeadMotion(gyro: gyro, tracks: tracks) else {
            Issue.record("head motion failed: \(flow.lastMessage ?? "")")
            return
        }
        let saved = try flow.acceptHeadMotion(at: Date(timeIntervalSince1970: 1_800_000_200))
        #expect(saved.gyroAxes == GyroAxisMapping(horizontalAxis: 1, horizontalSign: -1, verticalAxis: 0, verticalSign: 1))
        #expect(abs(saved.motionClockOffsetMs + Self.gyroLateMs) <= 20)
        #expect(saved.measurements?.headMotionMeasuredAt == Date(timeIntervalSince1970: 1_800_000_200))
        #expect(saved.streamToDisplay == Self.calibration.streamToDisplay, "step C leaves the display mapping alone")

        // The saved calibration predicts the world's display shift for a head turn.
        let shift = saved.displayShift(forRotation: SIMD3<Float>(0, 0.1, 0))
        #expect(abs(shift.dx + 80) < 4)
    }

    @Test func noFaceInViewIsRejected() {
        let (gyro, tracks) = Self.recording(faces: false)
        #expect(throws: HeadMotionCalibration.Failure.noFace(got: 0, needed: HeadMotionCalibration.minimumFaceSamples)) {
            try HeadMotionCalibration.solve(gyro: gyro, tracks: tracks, calibration: Self.calibration)
        }
    }

    @Test func holdingStillIsRejected() {
        let (gyro, tracks) = Self.recording(still: true)
        let failure = #expect(throws: HeadMotionCalibration.Failure.self) {
            try HeadMotionCalibration.solve(gyro: gyro, tracks: tracks, calibration: Self.calibration)
        }
        switch failure {
        case .noMotion?, .poorFit?: break
        default: Issue.record("expected noMotion or poorFit, got \(String(describing: failure))")
        }
    }

    @Test func integrationMatchesTheKnownRotation() {
        let (gyro, _) = Self.recording()
        let start = MonotonicTime(nanoseconds: 5_000_000_000)
        // Over the first 0.375 s (a quarter period), yaw goes 0 → 0.15 rad.
        let rotation = HeadMotionCalibration.integrate(gyro, from: start, to: start.adding(seconds: 0.375),
                                                       offsetSeconds: -Self.gyroLateMs / 1000)
        #expect(abs(Double(rotation.y) - 0.15) < 0.01)
        #expect(abs(Double(rotation.x)) < 1e-6)
    }
}

@Suite("Display mapping: save anyway")
struct DisplayMappingForceSaveTests {
    @Test func limitsAreHumanScale() {
        #expect(DisplayMappingAcceptance.maxRMSPx == 30)
        #expect(DisplayMappingAcceptance.maxPointErrorPx == 60)
        #expect(DisplayMappingAcceptance.maxForcedRMSPx > DisplayMappingAcceptance.maxRMSPx)
        #expect(DisplayMappingSolver.minimumSpreadPx == 12)
    }
}
