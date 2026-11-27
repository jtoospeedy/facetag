import CoreGraphics
import FaceTagCore
import Foundation
import OverlayKit
import Testing

/// Discrete-event simulation of the renderer's send discipline, replaying the 482 display
/// send times recorded at the Gate 3 hardware session (`RecordedSendTimes`). It compares the
/// Gate 3 behaviour (`SendPacingPolicy.gate3`: resend on any 2 px change, no pacing) with
/// candidate policies, using the same `SendPacer` the renderer uses.
///
/// Numbers are "simulated with recorded send times". The replay draws send durations
/// independently of the send rate, so it cannot show the benefit pacing is meant to bring
/// on hardware (less contention with the Bluetooth Classic video on the same radio). It is
/// conservative about pacing.
struct PacingSimulation {
    struct Result: CustomStringConvertible {
        let policy: String
        let sendsPerSecond: Double
        let feltBoxP50: Double, feltBoxP95: Double
        let feltLabelP50: Double, feltLabelP95: Double
        let errorMean: Double, errorP95: Double

        var description: String {
            String(format: "%@|sends/s=%.1f|feltBox=%.0f/%.0fms|feltLabel=%.0f/%.0fms|displayError=%.1f/%.1fpx",
                   policy, sendsPerSecond, feltBoxP50, feltBoxP95, feltLabelP50, feltLabelP95, errorMean, errorP95)
        }
    }

    /// Deterministic SplitMix64.
    struct RNG {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
        mutating func uniform() -> Double { Double(next() >> 11) / Double(1 << 53) }
        mutating func gaussian() -> Double {
            let u1 = max(uniform(), 1e-12), u2 = uniform()
            return sqrt(-2 * log(u1)) * cos(2 * .pi * u2)
        }
    }

    /// The scene: one face whose true display position follows head motion, in segments
    /// like a wearer looking at someone (still, slow drift, quick glances), leaving the view
    /// once. Detection at 13 Hz (Gate 3: about 13 per second) with 2 px box jitter, 12 ms
    /// pipeline delay (Gate 3 detection p50), re-embedding every 500 ms whose label text
    /// ("Name 0.xx") changes half the time, and IMU re-renders at up to 30 Hz.
    static let duration: Double = 90
    static let detectionHz: Double = 13
    static let pipelineDelay: Double = 0.012
    static let jitterPx: Double = 2
    static let imuHz: Double = 30

    static func truePosition(at t: Double) -> CGPoint? {
        // Absent (face out of view) for 40–43 s.
        if t >= 40 && t < 43 { return nil }
        let phase = t.truncatingRemainder(dividingBy: 10)
        let base = 300.0
        let x: Double
        switch phase {
        case ..<4: x = base + 3 * sin(t * 2)                    // still (tiny sway)
        case ..<7: x = base + 40 * (phase - 4) / 3              // slow drift: 13 px/s
        case ..<7.5: x = base + 40 + 140 * (phase - 7) / 0.5     // quick glance: 280 px/s
        case ..<8: x = base + 180 - 140 * (phase - 7.5) / 0.5    // back
        default: x = base + 40 * (1 - (phase - 8) / 2)          // settle
        }
        return CGPoint(x: x, y: 250 + 5 * sin(t * 1.3))
    }

    struct Job {
        let position: CGPoint?
        let label: String?
        let boxFrameTime: Double
        let labelFrameTime: Double?
    }

    /// Raw samples from one run.
    struct Raw {
        var sends = 0
        var feltBox: [Double] = [], feltLabel: [Double] = [], errors: [Double] = []
    }

    /// One policy over `rotations` runs, each starting the recorded send sequence at a
    /// different point and with its own jitter seed, pooled. A single run's p95 depends on
    /// which few long sends happen to land where; pooling averages that out.
    static func run(policy: SendPacingPolicy, name: String, imuThreshold: CGFloat,
                    sendTimesMs: [Double] = RecordedSendTimes.part3DisplaySendMs, rotations: Int = 16) -> Result {
        var pooled = Raw()
        for r in 0..<rotations {
            let raw = runOnce(policy: policy, imuThreshold: imuThreshold, sendTimesMs: sendTimesMs,
                              startIndex: r * sendTimesMs.count / rotations, seed: 0xFACE_7A65 &+ UInt64(r))
            pooled.sends += raw.sends
            pooled.feltBox += raw.feltBox
            pooled.feltLabel += raw.feltLabel
            pooled.errors += raw.errors
        }
        return Result(policy: name, sendsPerSecond: Double(pooled.sends) / (duration * Double(rotations)),
                      feltBoxP50: pct(pooled.feltBox, 50), feltBoxP95: pct(pooled.feltBox, 95),
                      feltLabelP50: pct(pooled.feltLabel, 50), feltLabelP95: pct(pooled.feltLabel, 95),
                      errorMean: pooled.errors.reduce(0, +) / Double(max(1, pooled.errors.count)),
                      errorP95: pct(pooled.errors, 95))
    }

    static func runOnce(policy: SendPacingPolicy, imuThreshold: CGFloat, sendTimesMs: [Double],
                        startIndex: Int, seed: UInt64) -> Raw {
        var rng = RNG(state: seed)
        // Build the submitted states in time order.
        var events: [(time: Double, job: Job)] = []
        var lastDetection: (frame: Double, observed: CGPoint)?
        var label: String?
        var labelFrame: Double?
        var nextEmbed = 0.3
        var lastIMUShift = CGVector.zero
        let frameStep = 1 / detectionHz
        var frame = 0.0
        var imuTick = 0.0
        while frame < duration {
            // IMU ticks before this frame's detection result arrives.
            while imuTick < frame + pipelineDelay {
                if let det = lastDetection, let now = truePosition(at: imuTick), let then = truePosition(at: det.frame) {
                    let shift = CGVector(dx: now.x - then.x, dy: now.y - then.y)
                    if max(abs(shift.dx - lastIMUShift.dx), abs(shift.dy - lastIMUShift.dy)) >= imuThreshold {
                        lastIMUShift = shift
                        let p = CGPoint(x: det.observed.x + shift.dx, y: det.observed.y + shift.dy)
                        events.append((imuTick, Job(position: p, label: label, boxFrameTime: det.frame, labelFrameTime: labelFrame)))
                    }
                }
                imuTick += 1 / imuHz
            }
            if let p = truePosition(at: frame) {
                let observed = CGPoint(x: p.x + jitterPx * rng.gaussian(), y: p.y + jitterPx * rng.gaussian())
                if lastDetection == nil { label = nil; labelFrame = nil; nextEmbed = frame + 0.15 }
                lastDetection = (frame, observed)
                lastIMUShift = .zero
                events.append((frame + pipelineDelay, Job(position: observed, label: label, boxFrameTime: frame, labelFrameTime: labelFrame)))
                if frame >= nextEmbed {
                    // Tier 2, about 15 ms after tier 1 (alignment + embedding + match).
                    if label == nil || rng.uniform() < 0.5 {
                        label = String(format: "Ann 0.%02d", 60 + Int(rng.uniform() * 15))
                    }
                    labelFrame = frame
                    nextEmbed = frame + 0.5
                    events.append((frame + pipelineDelay + 0.015,
                                   Job(position: observed, label: label, boxFrameTime: frame, labelFrameTime: frame)))
                }
            } else if lastDetection != nil {
                lastDetection = nil
                events.append((frame + pipelineDelay, Job(position: nil, label: nil, boxFrameTime: frame, labelFrameTime: nil)))
            }
            frame += frameStep
        }
        events.sort { $0.time < $1.time }

        func model(_ job: Job) -> OverlayModel? {
            guard let p = job.position else { return nil }
            let rect = CGRect(x: p.x - 50, y: p.y - 50, width: 100, height: 100)
            return OverlayModel(displaySize: CGSize(width: 600, height: 600),
                                items: [OverlayItem(id: 1, placement: .onDisplay(rect), label: job.label,
                                                    labelFrameTime: job.labelFrameTime.map(Self.mono))],
                                boxFrameTime: mono(job.boxFrameTime))
        }

        // Pump: one send in flight, newest pending state wins, decisions by `SendPacer`.
        var pacer = SendPacer(policy: policy)
        var pending: Job?
        var lastSent: OverlayModel?
        var shown: (CGPoint?, Double) = (nil, 0)   // what the display shows, since when
        var shownHistory: [(time: Double, position: CGPoint?)] = [(0, nil)]
        var busyUntil = 0.0
        var waitUntil: Double?
        var sendIndex = startIndex, sends = 0
        var feltBox: [Double] = [], feltLabel: [Double] = []
        var feltBoxFrame = -1.0
        var feltLabelFrame = -1.0
        var feltLabelText: String?   // as the renderer: only a changed label text is new
        var i = 0
        var now = 0.0
        var steps = 0
        while i < events.count || pending != nil {
            steps += 1
            precondition(steps < 2_000_000, "pacing simulation stopped making progress")
            // Next moment something can happen: an arrival, the link freeing up, or a pacing wake.
            var candidates: [Double] = []
            if i < events.count { candidates.append(events[i].time) }
            if pending != nil {
                candidates.append(max(busyUntil, waitUntil ?? busyUntil))
            }
            guard let next = candidates.min() else { break }
            now = max(now, next)
            while i < events.count && events[i].time <= now {
                pending = events[i].job
                i += 1
            }
            guard now >= busyUntil, let job = pending else { continue }
            if let w = waitUntil, now < w, i < events.count, events[i].time < w {
                continue   // still waiting; the next arrival will re-evaluate
            }
            waitUntil = nil
            guard let m = model(job) else {
                // Clear: counts as a (cheap) send; nothing shown.
                pending = nil
                feltLabelText = nil   // the face left: its next label is new
                if lastSent != nil {
                    lastSent = nil
                    shown = (nil, now)
                    shownHistory.append((now, nil))
                }
                continue
            }
            switch pacer.decide(m, lastSent: lastSent, now: mono(now)) {
            case .skip:
                pending = nil
            case .wait(let until):
                // +1 µs: `mono` truncates to whole ns, so waking exactly at `until` could land 1 ns early.
                waitUntil = (Double(until.nanoseconds) - 1e9) / 1e9 + 1e-6
            case .send:
                pending = nil
                let d = sendTimesMs[sendIndex % sendTimesMs.count] / 1000
                sendIndex += 1
                sends += 1
                let done = now + d
                busyUntil = done
                pacer.recordSend(ms: d * 1000, completedAt: mono(done))
                lastSent = m
                shown = (job.position, done)
                shownHistory.append((done, job.position))
                if job.boxFrameTime > feltBoxFrame {
                    feltBoxFrame = job.boxFrameTime
                    feltBox.append((done - job.boxFrameTime) * 1000)
                }
                if let lf = job.labelFrameTime, let text = job.label, lf > feltLabelFrame, text != feltLabelText {
                    feltLabelFrame = lf
                    feltLabelText = text
                    feltLabel.append((done - lf) * 1000)
                }
            }
        }
        _ = shown

        // Display error: |shown − true| every 10 ms while a face is in view and shown.
        shownHistory.sort { $0.time < $1.time }
        var errors: [Double] = []
        var h = 0
        var t = 0.0
        while t < duration {
            while h + 1 < shownHistory.count && shownHistory[h + 1].time <= t { h += 1 }
            if let truth = truePosition(at: t), let shownPosition = shownHistory[h].position {
                errors.append(hypot(truth.x - shownPosition.x, truth.y - shownPosition.y))
            }
            t += 0.01
        }
        return Raw(sends: sends, feltBox: feltBox, feltLabel: feltLabel, errors: errors)
    }

    static func mono(_ seconds: Double) -> MonotonicTime {
        MonotonicTime(nanoseconds: UInt64(max(0, seconds) * 1e9) + 1_000_000_000)
    }

    static func pct(_ values: [Double], _ p: Double) -> Double {
        guard !values.isEmpty else { return .nan }
        let sorted = values.sorted()
        return sorted[max(0, Int((p / 100 * Double(sorted.count)).rounded(.up)) - 1)]
    }
}

@Suite("Pacing simulation (recorded Gate 3 send times)")
struct PacingSimulationTests {
    @Test func recordedSendTimesAreTheGate3Distribution() {
        let ms = RecordedSendTimes.part3DisplaySendMs
        #expect(ms.count == 482)
        #expect(abs(PacingSimulation.pct(ms, 50) - 66) < 3)
        #expect(abs(PacingSimulation.pct(ms, 95) - 239) < 3)
    }

    @Test func theStandardPolicyBeatsGate3OnSendsAndFeltLatency() {
        let before = PacingSimulation.run(policy: .gate3, name: "gate3", imuThreshold: 3)
        let after = PacingSimulation.run(policy: .standard, name: "standard",
                                         imuThreshold: OverlayConstants.imuRerenderThresholdPx)
        print("PACING-SIM|before|\(before)")
        print("PACING-SIM|after|\(after)")
        #expect(after.sendsPerSecond < before.sendsPerSecond * 0.6, "gating should cut sends by well over a third")
        #expect(after.feltBoxP95 < before.feltBoxP95)
        #expect(after.feltLabelP95 <= before.feltLabelP95 * 1.05, "labels are priority: no worse than noise")
        #expect(after.errorMean < 15, "gating must not let markers drift far from faces")
    }

    /// Sweep printed for DECISIONS.md: movement threshold × pacing factor.
    @Test func policySweep() {
        for minMove in [2.0, 4, 6, 8, 10, 12] as [CGFloat] {
            for factor in [0.0, 0.5, 1.0] {
                let policy = SendPacingPolicy(minMoveDisplayPx: minMove, pacingFactor: factor,
                                              maxPacingGap: OverlayConstants.maxPacingGap, window: OverlayConstants.pacingWindow)
                let r = PacingSimulation.run(policy: policy, name: String(format: "minMove=%.0f,factor=%.1f", minMove, factor),
                                             imuThreshold: max(3, minMove))
                print("PACING-SWEEP|\(r)")
            }
        }
    }
}
