import CoreGraphics
import FaceTagCore
import Foundation

/// How the renderer decides whether, and when, a new overlay state is worth a Bluetooth send.
///
/// Gate 3 hardware: a display send took 66 ms p50, 239 ms p95 (max 1.3 s) while the
/// glasses camera streamed over Bluetooth Classic. Felt latency (frame → send completed) was
/// about 150 ms p50 and 380 ms p95, and the renderer sent about 5 states per second, most of
/// them sub-10 px jitter. Two levers, both pure logic here so the renderer and the
/// simulation tests share them:
///
/// 1. **Change gating.** A state whose faces, labels and edge arrows are unchanged and whose
///    markers moved less than `minMoveDisplayPx` is not sent.
/// 2. **Pacing.** After a send completes, a move-only state waits until about the recent
///    send p50 (× `pacingFactor`, capped at `maxPacingGap`) has passed, giving the shared
///    radio idle time. *Structural* changes (a face appeared or left, a label changed, an
///    edge arrow appeared) are priority and go immediately.
public struct SendPacingPolicy: Sendable, Hashable {
    /// Markers moving less than this (display px) are not re-sent.
    public var minMoveDisplayPx: CGFloat
    /// Wait after a completed send = recent send p50 × this. 0 disables pacing.
    public var pacingFactor: Double
    /// Never wait longer than this after a completion (s).
    public var maxPacingGap: TimeInterval
    /// Completed sends the p50 is taken over.
    public var window: Int

    public init(minMoveDisplayPx: CGFloat, pacingFactor: Double, maxPacingGap: TimeInterval, window: Int) {
        self.minMoveDisplayPx = minMoveDisplayPx
        self.pacingFactor = pacingFactor
        self.maxPacingGap = maxPacingGap
        self.window = window
    }

    /// FaceTag's default (Gate 4). Chosen by the pacing simulation over the 482 recorded
    /// Gate 3 send times (see `PacingSimulationTests` and DECISIONS.md, 2026-11-25).
    public static let standard = SendPacingPolicy(
        minMoveDisplayPx: OverlayConstants.minMoveDisplayPx,
        pacingFactor: OverlayConstants.pacingFactor,
        maxPacingGap: OverlayConstants.maxPacingGap,
        window: OverlayConstants.pacingWindow)

    /// The Gate 3 behaviour: resend on any 2 px change, no pacing. Kept for A/B runs.
    public static let gate3 = SendPacingPolicy(minMoveDisplayPx: 2, pacingFactor: 0, maxPacingGap: 0, window: 1)
}

/// How a new display model differs from the last one sent.
public enum ModelChange: Sendable, Equatable {
    /// Nothing worth showing changed.
    case none
    /// Same faces, labels and placement kinds; the largest marker movement (display px).
    case moved(CGFloat)
    /// A face appeared or left, a label changed, a face crossed on/off the display, an
    /// edge changed, or there was nothing sent before. Always priority.
    case structural
}

extension OverlayModel {
    /// How `self` differs from `last` (nil: nothing sent yet, so structural).
    public func change(from last: OverlayModel?) -> ModelChange {
        guard let last, displaySize == last.displaySize, items.count == last.items.count else { return .structural }
        var largest: CGFloat = 0
        for (a, b) in zip(items, last.items) {
            guard a.id == b.id, a.label == b.label else { return .structural }
            switch (a.placement, b.placement) {
            case let (.onDisplay(r1), .onDisplay(r2)):
                largest = max(largest, abs(r1.minX - r2.minX), abs(r1.minY - r2.minY),
                              abs(r1.width - r2.width), abs(r1.height - r2.height))
            case let (.offDisplay(e1, p1), .offDisplay(e2, p2)):
                guard e1 == e2 else { return .structural }
                largest = max(largest, abs(p1.x - p2.x), abs(p1.y - p2.y))
            default:
                return .structural
            }
        }
        return largest == 0 ? .none : .moved(largest)
    }
}

/// What to do with the newest pending state.
public enum SendDecision: Sendable, Equatable {
    case send(priority: Bool)
    /// Below the movement threshold (or identical): don't send.
    case skip
    /// Move-only and too soon after the last completion: re-evaluate at `until`
    /// (or sooner, if a newer state arrives).
    case wait(until: MonotonicTime)
}

/// Pacing state: recent send durations and the last completion.
public struct SendPacer: Sendable {
    public var policy: SendPacingPolicy
    private var recentMs: [Double] = []
    private var next = 0
    public private(set) var lastCompletion: MonotonicTime?

    public init(policy: SendPacingPolicy) {
        self.policy = policy
    }

    /// Records a completed send (`ms` long, finishing at `completedAt`).
    public mutating func recordSend(ms: Double, completedAt: MonotonicTime) {
        let window = max(1, policy.window)
        if recentMs.count < window {
            recentMs.append(ms)
        } else {
            recentMs[next % window] = ms
        }
        next += 1
        lastCompletion = completedAt
    }

    /// Median of the recent completed sends, or nil before the first one.
    public var recentP50Ms: Double? {
        guard !recentMs.isEmpty else { return nil }
        let sorted = recentMs.sorted()
        return sorted[(sorted.count - 1) / 2]
    }

    /// Earliest time a move-only send may start, or nil if it may start at once.
    public var earliestMoveOnlySend: MonotonicTime? {
        guard policy.pacingFactor > 0, let last = lastCompletion, let p50 = recentP50Ms else { return nil }
        let gap = min(policy.maxPacingGap, p50 / 1000 * policy.pacingFactor)
        return gap > 0 ? last.adding(seconds: gap) : nil
    }

    public func decide(_ model: OverlayModel, lastSent: OverlayModel?, now: MonotonicTime) -> SendDecision {
        switch model.change(from: lastSent) {
        case .structural:
            return .send(priority: true)
        case .none:
            return .skip
        case .moved(let distance):
            if distance < policy.minMoveDisplayPx { return .skip }
            if let earliest = earliestMoveOnlySend, now < earliest { return .wait(until: earliest) }
            return .send(priority: false)
        }
    }
}
