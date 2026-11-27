import CoreGraphics
import FaceTagCore
import OverlayKit
import Testing

private func feed(_ positioner: OverlayPositioner, from startMs: Double, to endMs: Double, hz: Double = 60,
                  omega: SIMD3<Float>) {
    var t = startMs
    while t <= endMs + 1e-9 {
        positioner.ingest(GyroSample(arrivalTime: overlayT0.adding(seconds: t / 1000), deviceTimestampNs: 0,
                                     angularVelocity: omega))
        t += 1000 / hz
    }
}

private func ms(_ value: Double) -> MonotonicTime { overlayT0.adding(seconds: value / 1000) }

/// Sign convention under test: the positioner integrates rad/s into radians and hands them
/// to `DisplayCoordinateMapping.displayShift(forRotation:)`, which decides axis and sign.
/// `FakeMapping` maps +y rotation to +x display shift at 1000 px/rad.
@Suite("OverlayPositioner (IMU compensation)")
struct OverlayPositionerTests {
    @Test func aKnownRotationGivesTheExpectedShift() {
        let positioner = OverlayPositioner(mapping: FakeMapping())
        feed(positioner, from: 0, to: 500, omega: SIMD3(0, 0.5, 0))   // 0.5 rad/s about y
        // 100 ms at 0.5 rad/s = 0.05 rad → 50 px.
        let shift = positioner.shift(since: ms(100), now: ms(200))
        #expect(abs(shift.dx - 50) < 1, "dx = \(shift.dx)")
        #expect(abs(shift.dy) < 1e-6)
    }

    @Test func pitchMovesVertically() {
        let positioner = OverlayPositioner(mapping: FakeMapping())
        feed(positioner, from: 0, to: 300, omega: SIMD3(-0.2, 0, 0))
        let shift = positioner.shift(since: ms(50), now: ms(250))
        #expect(abs(shift.dy - -40) < 1, "dy = \(shift.dy)")
    }

    @Test func eachDetectionRestartsTheShiftFromZero() {
        let positioner = OverlayPositioner(mapping: FakeMapping())
        feed(positioner, from: 0, to: 400, omega: SIMD3(0, 1, 0))
        let sinceOld = positioner.shift(since: ms(0), now: ms(300))
        let sinceNew = positioner.shift(since: ms(300), now: ms(300))
        #expect(sinceOld.dx > 250)
        #expect(sinceNew == .zero)
    }

    @Test func noMotionMeansNoCompensation() {
        let positioner = OverlayPositioner(mapping: FakeMapping())
        #expect(positioner.shift(since: ms(0), now: ms(500)) == .zero)
        let rect = positioner.compensatedDisplayRect(for: FaceBox(x: 200, y: 300, width: 200, height: 200),
                                                     detectedAt: ms(0), now: ms(500))
        #expect(rect == CGRect(x: 100, y: 150, width: 100, height: 100))
    }

    @Test func samplesAfterNowAreIgnored() {
        let positioner = OverlayPositioner(mapping: FakeMapping())
        feed(positioner, from: 0, to: 1000, omega: SIMD3(0, 1, 0))
        let shift = positioner.shift(since: ms(100), now: ms(150))
        #expect(abs(shift.dx - 50) < 1)
    }

    @Test func gapsAreNotIntegratedAcross() {
        let positioner = OverlayPositioner(mapping: FakeMapping())
        feed(positioner, from: 0, to: 100, omega: SIMD3(0, 1, 0))
        feed(positioner, from: 400, to: 500, omega: SIMD3(0, 1, 0))   // 300 ms gap (> maxGyroGap)
        let shift = positioner.shift(since: ms(0), now: ms(500))
        // Only the two 100 ms runs count: the first sample after the gap is skipped, not stretched over it.
        #expect(shift.dx < 230, "dx = \(shift.dx)")
        #expect(shift.dx > 180, "dx = \(shift.dx)")
    }

    @Test func theShiftIsClamped() {
        let positioner = OverlayPositioner(mapping: FakeMapping(pixelsPerRadian: 100_000))
        feed(positioner, from: 0, to: 200, omega: SIMD3(0, 5, 0))
        let shift = positioner.shift(since: ms(0), now: ms(200))
        #expect(shift.dx == OverlayConstants.maxIMUShiftPx)
    }

    @Test func theMotionClockOffsetShiftsTheWindow() {
        // Motion arrives 100 ms late: offset −100 ms moves samples back onto the frame clock.
        let positioner = OverlayPositioner(mapping: FakeMapping(motionClockOffsetMs: -100))
        feed(positioner, from: 100, to: 300, omega: SIMD3(0, 1, 0))
        let shift = positioner.shift(since: ms(0), now: ms(100))
        #expect(abs(shift.dx - 100) < 17, "dx = \(shift.dx)")
    }

    @Test func outOfOrderSamplesAreDropped() {
        let positioner = OverlayPositioner(mapping: FakeMapping())
        positioner.ingest(GyroSample(arrivalTime: ms(100), deviceTimestampNs: 0, angularVelocity: SIMD3(0, 1, 0)))
        positioner.ingest(GyroSample(arrivalTime: ms(50), deviceTimestampNs: 0, angularVelocity: SIMD3(0, 100, 0)))
        #expect(positioner.latestSampleTime == ms(100))
    }
}
