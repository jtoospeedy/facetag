import CoreGraphics
import FaceTagCore
import Foundation
import os

/// Moves overlay boxes between detections using integrated gyro rotation
/// (Phase 0 answer 14), and snaps back to the detected box on each detection cycle.
///
/// How it works: every gyro sample (rad/s, glasses axes) is kept for
/// `OverlayConstants.motionHistory`. For a box detected in the frame that arrived at
/// `detectedAt`, the rotation since then is the integral of angular velocity over
/// `(detectedAt, now]`. Each sample covers the interval since the previous sample
/// (`nominalGyroInterval` for the first; gaps longer than `maxGyroGap` are not
/// integrated across). Sample times are phone arrival times plus
/// `mapping.motionClockOffsetMs`.
///
/// The integrated rotation goes to `mapping.displayShift(forRotation:)`, which owns the
/// axis choice, sign and px/rad (`FOVCalibration`). Its contract is that the returned
/// vector is how far the *world* (and so the face) moved on the display. When the head
/// turns right the face should move left, so a correctly calibrated mapping returns a
/// negative dx for a rightward turn. This type only integrates and clamps.
///
/// "Snaps back on each detection" falls out of the window: a new detection has a new
/// `detectedAt`, so the shift restarts from zero against the freshly detected box.
/// With no samples in the window (no motion source, or motion stopped), the shift is zero.
public final class OverlayPositioner: Sendable {
    public let mapping: any DisplayCoordinateMapping

    private let samples = OSAllocatedUnfairLock<[GyroSample]>(initialState: [])

    public init(mapping: any DisplayCoordinateMapping) {
        self.mapping = mapping
    }

    /// Feeds one gyro sample. Samples must arrive in time order (out-of-order ones are dropped).
    public func ingest(_ sample: GyroSample) {
        samples.withLock { buffer in
            if let last = buffer.last, sample.arrivalTime < last.arrivalTime { return }
            buffer.append(sample)
            let cutoff = sample.arrivalTime.adding(seconds: -OverlayConstants.motionHistory)
            if let firstKept = buffer.firstIndex(where: { $0.arrivalTime >= cutoff }), firstKept > 0 {
                buffer.removeFirst(firstKept)
            }
        }
    }

    /// Integrated rotation (radians per axis, glasses axes) over `(start, end]`.
    public func rotation(from start: MonotonicTime, to end: MonotonicTime) -> SIMD3<Float> {
        guard end > start else { return .zero }
        let offset = mapping.motionClockOffsetMs / 1000
        let buffer = samples.withLock { $0 }
        var total = SIMD3<Float>.zero
        var previous: MonotonicTime?
        for sample in buffer {
            let t = sample.arrivalTime.adding(seconds: offset)
            defer { previous = t }
            let covered: TimeInterval
            if let previous {
                let gap = t.seconds(since: previous)
                if gap > OverlayConstants.maxGyroGap { continue }
                covered = gap
            } else {
                covered = OverlayConstants.nominalGyroInterval
            }
            // This sample stands for (t - covered, t]; integrate its overlap with (start, end].
            let lo = max(t.seconds(since: start) - covered, 0)
            let hi = min(t.seconds(since: start), end.seconds(since: start))
            if hi > lo { total += sample.angularVelocity * Float(hi - lo) }
        }
        return total
    }

    /// Display-pixel shift caused by head rotation since `detectedAt`, clamped per axis
    /// to `OverlayConstants.maxIMUShiftPx`.
    public func shift(since detectedAt: MonotonicTime, now: MonotonicTime) -> CGVector {
        let raw = mapping.displayShift(forRotation: rotation(from: detectedAt, to: now))
        let limit = OverlayConstants.maxIMUShiftPx
        func clamp(_ v: CGFloat) -> CGFloat { v.isFinite ? min(max(v, -limit), limit) : 0 }
        return CGVector(dx: clamp(raw.dx), dy: clamp(raw.dy))
    }

    /// `box` (detected in the frame that arrived at `detectedAt`) in display pixels,
    /// shifted by the head rotation since then.
    public func compensatedDisplayRect(for box: FaceBox, detectedAt: MonotonicTime, now: MonotonicTime) -> CGRect {
        let s = shift(since: detectedAt, now: now)
        return mapping.displayRect(forStreamRect: box.rect).offsetBy(dx: s.dx, dy: s.dy)
    }

    /// Arrival time of the newest sample, if any.
    public var latestSampleTime: MonotonicTime? { samples.withLock { $0.last?.arrivalTime } }

    /// Drops all motion history.
    public func reset() {
        samples.withLock { $0.removeAll() }
    }
}
