import DATIntegration
import FaceTagCore
import Foundation
import Testing

/// Gate 3 hardware read `measuredHz` between 193 and 38,018 Hz: samples arrive in bursts,
/// and the rate was computed from arrival gaps. `MotionTiming` uses device timestamps.
@Suite("Motion timing (bursty delivery)")
struct MotionTimingTests {
    /// 60 Hz device samples delivered in bursts of `burst`, each burst arriving
    /// `transport` + up to `extraDelay` after its last sample was measured.
    private func burstyStream(seconds: Double, burst: Int, transportMs: Double = 20,
                              extraDelayMs: Double = 30) -> [(device: Int64, arrival: MonotonicTime)] {
        let phoneEpoch = MonotonicTime(nanoseconds: 900_000_000_000)
        let deviceEpoch: Int64 = 5_000_000_000
        let period = 1.0 / 60
        let count = Int(seconds * 60)
        var out: [(Int64, MonotonicTime)] = []
        var i = 0
        var burstIndex = 0
        while i < count {
            let last = min(count - 1, i + burst - 1)
            let jitter = Double((burstIndex * 7919) % 100) / 100 * extraDelayMs
            let deliverAt = Double(last) * period + (transportMs + jitter) / 1000
            for k in i...last {
                let device = deviceEpoch + Int64((Double(k) * period * 1e9).rounded())
                // Within a burst, samples reach the app 0.1 ms apart.
                out.append((device, phoneEpoch.adding(seconds: deliverAt + Double(k - i) * 0.0001)))
            }
            i = last + 1
            burstIndex += 1
        }
        return out
    }

    @Test func rateComesFromDeviceTimeNotArrivalBursts() {
        var timing = MotionTiming()
        for sample in burstyStream(seconds: 5, burst: 12) {
            _ = timing.observe(deviceTimestampNs: sample.device, arrival: sample.arrival)
        }
        let hz = timing.measuredHz ?? 0
        #expect(abs(hz - 60) < 0.5, "measured \(hz) Hz")
        // Delivery is bursty: about 12 samples (200 ms) between bursts, plus jitter.
        #expect((timing.maxArrivalGapMs ?? 0) > 150)
    }

    @Test func reconstructedTimesKeepTheDeviceSpacingAndNeverRunAhead() {
        var timing = MotionTiming()
        var mapped: [MonotonicTime] = []
        let stream = burstyStream(seconds: 4, burst: 10)
        for sample in stream {
            let t = timing.observe(deviceTimestampNs: sample.device, arrival: sample.arrival)
            #expect(t <= sample.arrival)
            mapped.append(t)
        }
        // After the first window, consecutive reconstructed times are 16.7 ms apart
        // (± the offset estimate settling), not 0.1 ms as the arrivals are within a burst.
        let settled = mapped.suffix(from: 130)
        let gaps = zip(settled.dropFirst(), settled).map { $0.milliseconds(since: $1) }
        #expect(gaps.allSatisfy { abs($0 - 1000.0 / 60) < 1 }, "gaps \(gaps.min() ?? -1)…\(gaps.max() ?? -1)")
        // The offset is the least-delayed sample's: reconstructed ≈ measurement + 20 ms transport.
        let last = stream.last!
        let lag = last.arrival.milliseconds(since: mapped.last!)
        #expect(lag >= 0 && lag < 60)
    }

    @Test func aDeviceClockResetStartsOver() {
        var timing = MotionTiming()
        let base = MonotonicTime(nanoseconds: 2_000_000_000_000)
        for k in 0..<120 {
            _ = timing.observe(deviceTimestampNs: 9_000_000_000 + Int64(k) * 16_666_667,
                               arrival: base.adding(seconds: Double(k) / 60 + 0.02))
        }
        // Glasses restarted: the device clock is back near zero.
        let after = base.adding(seconds: 2.5)
        let t = timing.observe(deviceTimestampNs: 1_000_000, arrival: after)
        #expect(t == after, "the first sample after a reset maps to its own arrival")
        #expect(timing.measuredHz == nil)
    }

    @Test func steadyDeliveryGivesSixtyHertz() {
        var timing = MotionTiming()
        let base = MonotonicTime(nanoseconds: 3_000_000_000_000)
        for k in 0..<180 {
            _ = timing.observe(deviceTimestampNs: Int64(k) * 16_666_667, arrival: base.adding(seconds: Double(k) / 60 + 0.015))
        }
        #expect(abs((timing.measuredHz ?? 0) - 60) < 0.1)
        #expect(abs((timing.maxArrivalGapMs ?? 0) - 16.7) < 0.5)
    }
}
