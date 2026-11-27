import CoreGraphics
import DATIntegration
import FaceTagCore
import Foundation
import Testing

@Suite("5-point display mapping")
struct DisplayMappingSolverTests {
    /// A plausible true mapping: stream (720×1280) → display (600×600), scale 0.55, offsets.
    let truth = AffineMapping2D(scaleX: 0.55, scaleY: 0.55, offsetX: 102, offsetY: -52)
    let streamPoints = [CGPoint(x: 360, y: 640), CGPoint(x: 160, y: 240), CGPoint(x: 560, y: 240),
                        CGPoint(x: 160, y: 1040), CGPoint(x: 560, y: 1040)]

    func pairs(noise: Double = 0, mapping: AffineMapping2D? = nil) -> [DisplayCalibrationPair] {
        var generator = SeededGenerator(seed: 7)
        return streamPoints.map { p in
            let d = (mapping ?? truth).apply(p)
            let nx = noise == 0 ? 0 : Double.random(in: -noise...noise, using: &generator)
            let ny = noise == 0 ? 0 : Double.random(in: -noise...noise, using: &generator)
            return DisplayCalibrationPair(stream: p, display: CGPoint(x: d.x + nx, y: d.y + ny))
        }
    }

    @Test func recoversAnExactUniformMapping() throws {
        let fit = try DisplayMappingSolver.solve(pairs())
        #expect(abs(fit.mapping.scaleX - 0.55) < 1e-9)
        #expect(abs(fit.mapping.scaleY - 0.55) < 1e-9)
        #expect(abs(fit.mapping.offsetX - 102) < 1e-6)
        #expect(abs(fit.mapping.offsetY + 52) < 1e-6)
        #expect(fit.rmsErrorPx < 1e-6)
        #expect(fit.residualsPx.count == 5)
    }

    @Test func toleratesTapNoise() throws {
        let fit = try DisplayMappingSolver.solve(pairs(noise: 4))
        #expect(abs(fit.mapping.scaleX - 0.55) < 0.02)
        #expect(abs(fit.mapping.offsetX - 102) < 10)
        #expect(fit.rmsErrorPx < 5)
        #expect(fit.maxErrorPx >= fit.rmsErrorPx)
    }

    @Test func perAxisModelRecoversDifferentScales() throws {
        let anisotropic = AffineMapping2D(scaleX: 0.6, scaleY: 0.45, offsetX: 84, offsetY: 12)
        let fit = try DisplayMappingSolver.solve(pairs(mapping: anisotropic), model: .perAxisScale)
        #expect(abs(fit.mapping.scaleX - 0.6) < 1e-9)
        #expect(abs(fit.mapping.scaleY - 0.45) < 1e-9)
        #expect(abs(fit.mapping.offsetY - 12) < 1e-6)
    }

    @Test func rejectsTooFewPoints() {
        #expect(throws: CalibrationSolverError.notEnoughSamples(needed: 3, got: 2)) {
            try DisplayMappingSolver.solve(Array(pairs().prefix(2)))
        }
    }

    @Test func rejectsPointsThatDoNotSpread() {
        let clustered = (0..<5).map { i in
            DisplayCalibrationPair(stream: CGPoint(x: 360 + Double(i), y: 640), display: CGPoint(x: 300, y: 300))
        }
        #expect(throws: CalibrationSolverError.self) { try DisplayMappingSolver.solve(clustered) }
        // Spread on x only is fine for the uniform model but not for per-axis scales.
        let horizontal = [CGPoint(x: 100, y: 640), CGPoint(x: 360, y: 640), CGPoint(x: 620, y: 640)].map {
            DisplayCalibrationPair(stream: $0, display: truth.apply($0))
        }
        #expect(throws: CalibrationSolverError.self) { try DisplayMappingSolver.solve(horizontal, model: .perAxisScale) }
        #expect((try? DisplayMappingSolver.solve(horizontal)) != nil)
    }

    @Test func rejectsMirroredOrNonFiniteInput() {
        let mirrored = AffineMapping2D(scaleX: -0.55, scaleY: -0.55, offsetX: 600, offsetY: 600)
        #expect(throws: CalibrationSolverError.self) { try DisplayMappingSolver.solve(pairs(mapping: mirrored)) }
        var bad = pairs()
        bad[0].display.x = .nan
        #expect(throws: CalibrationSolverError.nonFinite) { try DisplayMappingSolver.solve(bad) }
    }
}

@Suite("Gyro axis solver")
struct GyroAxisSolverTests {
    /// Truth: yaw on gyro z (sign −1) moves content horizontally at 1700 px/rad; pitch on
    /// gyro x (sign +1) moves it vertically at 1650 px/rad.
    func samples(noisePx: Double = 0, count: Int = 12) -> [GyroCalibrationSample] {
        var generator = SeededGenerator(seed: 11)
        return (0..<count).map { i in
            let yaw = Float(sin(Double(i) * 0.9) * 0.15)
            let pitch = Float(cos(Double(i) * 1.3) * 0.1)
            let roll = Float(sin(Double(i) * 2.1) * 0.03)
            let rotation = SIMD3<Float>(pitch, roll, yaw)
            let noise = { noisePx == 0 ? 0 : Double.random(in: -noisePx...noisePx, using: &generator) }
            return GyroCalibrationSample(rotation: rotation,
                                         displayShift: CGVector(dx: -1700 * Double(yaw) + noise(),
                                                                dy: 1650 * Double(pitch) + noise()))
        }
    }

    @Test func recoversAxesSignsAndScale() throws {
        let fit = try GyroAxisSolver.solve(samples())
        #expect(fit.axes == GyroAxisMapping(horizontalAxis: 2, horizontalSign: -1, verticalAxis: 0, verticalSign: 1))
        #expect(abs(fit.displayPixelsPerRadian.dx - 1700) < 1e-3)
        #expect(abs(fit.displayPixelsPerRadian.dy - 1650) < 1e-3)
        #expect(fit.rSquaredHorizontal > 0.999)
    }

    @Test func toleratesNoise() throws {
        let fit = try GyroAxisSolver.solve(samples(noisePx: 8))
        #expect(fit.axes.horizontalAxis == 2)
        #expect(fit.axes.verticalAxis == 0)
        #expect(abs(fit.displayPixelsPerRadian.dx - 1700) < 60)
    }

    @Test func appliedFitDrivesDisplayShift() throws {
        let fit = try GyroAxisSolver.solve(samples())
        let calibration = FOVCalibration.uncalibrated.applying(fit)
        let shift = calibration.displayShift(forRotation: SIMD3(0.1, 0, 0.05))
        #expect(abs(shift.dx - (-1700 * 0.05)) < 0.01)
        #expect(abs(shift.dy - 1650 * 0.1) < 0.01)
    }

    @Test func rejectsTooLittleRotation() {
        let still = (0..<6).map { _ in GyroCalibrationSample(rotation: SIMD3(0.001, 0, 0.001), displayShift: CGVector(dx: 1, dy: 1)) }
        #expect(throws: CalibrationSolverError.self) { try GyroAxisSolver.solve(still) }
    }

    @Test func rejectsUnrelatedData() {
        var generator = SeededGenerator(seed: 3)
        let random = (0..<12).map { _ in
            GyroCalibrationSample(rotation: SIMD3(Float.random(in: -0.2...0.2, using: &generator),
                                                  Float.random(in: -0.2...0.2, using: &generator),
                                                  Float.random(in: -0.2...0.2, using: &generator)),
                                  displayShift: CGVector(dx: Double.random(in: -300...300, using: &generator),
                                                         dy: Double.random(in: -300...300, using: &generator)))
        }
        #expect(throws: CalibrationSolverError.self) { try GyroAxisSolver.solve(random) }
        #expect(throws: CalibrationSolverError.notEnoughSamples(needed: 4, got: 2)) {
            try GyroAxisSolver.solve(Array(samples().prefix(2)))
        }
    }
}

@Suite("Motion clock offset")
struct MotionClockOffsetSolverTests {
    @Test func findsTheLagOfAHeadShake() throws {
        let interval = 1000.0 / 60
        let gyro = (0..<180).map { sin(Double($0) * 0.25) }
        // Image velocity lags the gyro by 6 samples (100 ms) and has the opposite sign.
        let image = (0..<180).map { -0.8 * sin(Double($0 - 6) * 0.25) }
        let fit = try MotionClockOffsetSolver.solve(gyroRate: gyro, imageVelocity: image, sampleIntervalMs: interval)
        #expect(abs(fit.offsetMs - 100) < interval / 2)
        #expect(fit.correlation > 0.95)
    }

    @Test func rejectsMismatchedOrShortSeries() {
        #expect(throws: CalibrationSolverError.mismatchedCounts) {
            try MotionClockOffsetSolver.solve(gyroRate: [1, 2], imageVelocity: [1], sampleIntervalMs: 16)
        }
        #expect(throws: CalibrationSolverError.self) {
            try MotionClockOffsetSolver.solve(gyroRate: [1, 2, 3], imageVelocity: [1, 2, 3], sampleIntervalMs: 16)
        }
    }
}

@Suite("Calibration override store")
struct FOVCalibrationStoreTests {
    func makeStore() -> (FOVCalibrationStore, UserDefaults, String) {
        let suite = "facetag.tests.calibration.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        return (FOVCalibrationStore(defaults: defaults), defaults, suite)
    }

    @Test func missingOverrideMeansUncalibrated() {
        let (store, _, suite) = makeStore()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        #expect(!store.hasOverride)
        #expect(store.load() == .uncalibrated)
    }

    @Test func savesLoadsAndResets() throws {
        let (store, _, suite) = makeStore()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let fit = try DisplayMappingSolver.solve([
            DisplayCalibrationPair(stream: CGPoint(x: 100, y: 100), display: CGPoint(x: 150, y: 50)),
            DisplayCalibrationPair(stream: CGPoint(x: 600, y: 100), display: CGPoint(x: 425, y: 50)),
            DisplayCalibrationPair(stream: CGPoint(x: 350, y: 1100), display: CGPoint(x: 287.5, y: 600)),
        ])
        let calibration = FOVCalibration.uncalibrated.applying(fit).applying(motionClockOffsetMs: 35)
        #expect(calibration.isCalibrated)
        try store.save(calibration)
        #expect(store.hasOverride)
        #expect(store.load() == calibration)
        store.reset()
        #expect(store.load() == .uncalibrated)
    }

    @Test func unreadableDataFallsBackToConstants() {
        let (store, defaults, suite) = makeStore()
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        defaults.set(Data("not json".utf8), forKey: FOVCalibrationStore.defaultKey)
        #expect(store.load() == .uncalibrated)
    }
}

/// Deterministic random numbers for repeatable noise.
struct SeededGenerator: RandomNumberGenerator {
    private var state: UInt64
    init(seed: UInt64) { state = seed &+ 0x9E37_79B9_7F4A_7C15 }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}
