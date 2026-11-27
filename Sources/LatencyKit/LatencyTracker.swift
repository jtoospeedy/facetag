import FaceTagCore
import Foundation
import os

/// Summary of one stage for the HUD and LATENCY.md.
public struct StageStats: Sendable, Equatable, Identifiable {
    public let stage: PipelineStage
    /// Samples in the rolling window.
    public let windowCount: Int
    /// Samples recorded since the last reset.
    public let totalCount: Int
    public let p50Ms: Double?
    public let p95Ms: Double?
    public let lastMs: Double?

    public var id: PipelineStage { stage }
}

/// Per-stage timing: OSSignposter intervals for Instruments plus rolling p50/p95 for
/// the on-screen HUD.
///
/// Thread-safe. Intervals can begin on one queue and end on another.
public final class LatencyTracker: Sendable {
    /// Subsystem shown in Instruments' os_signpost track.
    public static let signpostSubsystem = "com.jordanlee.facetag"
    public static let signpostCategory = "Pipeline"
    /// Samples kept per stage (about 20 s at 15 fps).
    public static let defaultWindowSize = 300

    /// An open measurement. Pass it back to `end(_:)`.
    public struct Interval: @unchecked Sendable {
        // OSSignpostIntervalState is a class without a Sendable annotation; it is only
        // handed back to the same signposter, which is thread-safe.
        fileprivate let state: OSSignpostIntervalState
        public let stage: PipelineStage
        public let start: MonotonicTime
    }

    private let signposter: OSSignposter
    private let windows: OSAllocatedUnfairLock<[PipelineStage: RollingPercentiles]>
    public let windowSize: Int

    public init(windowSize: Int = LatencyTracker.defaultWindowSize,
                subsystem: String = LatencyTracker.signpostSubsystem,
                category: String = LatencyTracker.signpostCategory) {
        self.windowSize = windowSize
        self.signposter = OSSignposter(subsystem: subsystem, category: category)
        var initial: [PipelineStage: RollingPercentiles] = [:]
        for stage in PipelineStage.allCases {
            initial[stage] = RollingPercentiles(capacity: windowSize)
        }
        self.windows = OSAllocatedUnfairLock(initialState: initial)
    }

    /// Starts an interval now.
    public func begin(_ stage: PipelineStage) -> Interval {
        begin(stage, at: .now())
    }

    /// Starts an interval that logically began at `start` (e.g. a frame's arrival time).
    /// The signpost itself begins now; the rolling statistic uses `start`.
    public func begin(_ stage: PipelineStage, at start: MonotonicTime) -> Interval {
        let id = signposter.makeSignpostID()
        let state = signposter.beginInterval(stage.signpostName, id: id)
        return Interval(state: state, stage: stage, start: start)
    }

    /// Ends an interval, records it, and returns its duration in milliseconds.
    @discardableResult
    public func end(_ interval: Interval) -> Double {
        let end = MonotonicTime.now()
        signposter.endInterval(interval.stage.signpostName, interval.state)
        let ms = end.milliseconds(since: interval.start)
        record(interval.stage, milliseconds: ms)
        return ms
    }

    /// Measures a synchronous block.
    public func measure<T>(_ stage: PipelineStage, _ body: () throws -> T) rethrows -> T {
        let interval = begin(stage)
        defer { end(interval) }
        return try body()
    }

    /// Measures an async block, staying on the caller's isolation.
    public func measure<T>(_ stage: PipelineStage,
                           isolation: isolated (any Actor)? = #isolation,
                           _ body: () async throws -> T) async rethrows -> T {
        let interval = begin(stage)
        defer { end(interval) }
        return try await body()
    }

    /// Records a duration measured elsewhere.
    public func record(_ stage: PipelineStage, milliseconds: Double) {
        windows.withLock { $0[stage]?.add(milliseconds) }
    }

    /// Emits a single signpost event (e.g. "frame dropped") for Instruments.
    public func event(_ name: StaticString) {
        signposter.emitEvent(name)
    }

    /// Current stats for every stage, in `PipelineStage.allCases` order.
    public func snapshot() -> [StageStats] {
        let current = windows.withLock { $0 }
        return PipelineStage.allCases.map { stage in
            let window = current[stage] ?? RollingPercentiles(capacity: windowSize)
            return StageStats(
                stage: stage,
                windowCount: window.count,
                totalCount: window.totalCount,
                p50Ms: window.p50,
                p95Ms: window.p95,
                lastMs: window.last
            )
        }
    }

    /// Stats for one stage.
    public func stats(for stage: PipelineStage) -> StageStats {
        snapshot().first { $0.stage == stage }!
    }

    /// Clears every window (e.g. between test runs).
    public func reset() {
        windows.withLock { windows in
            for stage in PipelineStage.allCases { windows[stage]?.removeAll() }
        }
    }
}
