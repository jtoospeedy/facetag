import CoreGraphics
import CoreVideo
import Foundation
import os

/// Shared delivery for every `FrameSource`: stamps each frame with its phone-arrival time
/// and a sequence number, enforces the frame-drop discipline, and measures what the source
/// actually delivers.
///
/// Each `frames()` subscriber gets an `AsyncStream` with `.bufferingNewest(1)`, so at
/// most one frame is ever pending per subscriber. A new frame replaces one nobody has taken
/// yet (newest wins), and the replaced frame is counted as dropped.
///
/// Used by `DATFrameSource` (glasses camera) and `PhoneCameraFrameSource` (iPhone camera).
public final class FrameDelivery: Sendable {
    /// What a source has delivered so far.
    public struct Stats: Sendable, Equatable {
        /// Frames enqueued for subscribers (counted once per subscriber).
        public var delivered: UInt64 = 0
        /// Enqueued frames that a newer frame replaced before the subscriber took them.
        public var dropped: UInt64 = 0
        /// Frames per second actually arriving (smoothed), or nil before the second frame.
        public var measuredFPS: Double?
        /// Size of the last frame (the SDK may downgrade resolution under low bandwidth).
        public var lastFrameSize: CGSize?

        public init() {}
    }

    /// Smoothing for the fps estimate (weight of the newest interval).
    public static let fpsSmoothing = 0.2

    private struct State {
        var continuations: [UUID: AsyncStream<CameraFrame>.Continuation] = [:]
        var sequence: UInt64 = 0
        var lastArrival: MonotonicTime?
        var stats = Stats()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    /// A new subscription. Ends when `finishAll()` is called or the consumer stops iterating.
    public func frames() -> AsyncStream<CameraFrame> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: CameraFrame.self,
            bufferingPolicy: .bufferingNewest(PerformanceTargets.maxPendingFrames)
        )
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.continuations.removeValue(forKey: id) }
        }
        state.withLock { $0.continuations[id] = continuation }
        return stream
    }

    /// Wraps `pixelBuffer` into the next `CameraFrame` and offers it to every subscriber.
    /// Returns the frame (useful for tests). Safe to call from any thread.
    @discardableResult
    public func deliver(_ pixelBuffer: CVPixelBuffer, arrivalTime: MonotonicTime = .now()) -> CameraFrame {
        let size = CGSize(width: CVPixelBufferGetWidth(pixelBuffer), height: CVPixelBufferGetHeight(pixelBuffer))
        let (sequence, continuations) = state.withLock { s -> (UInt64, [AsyncStream<CameraFrame>.Continuation]) in
            s.sequence += 1
            if let last = s.lastArrival {
                let interval = arrivalTime.seconds(since: last)
                if interval > 0 {
                    let instant = 1 / interval
                    s.stats.measuredFPS = s.stats.measuredFPS.map {
                        $0 + Self.fpsSmoothing * (instant - $0)
                    } ?? instant
                }
            }
            s.lastArrival = arrivalTime
            s.stats.lastFrameSize = size
            return (s.sequence, Array(s.continuations.values))
        }
        let frame = CameraFrame(pixelBuffer: pixelBuffer, arrivalTime: arrivalTime, sequence: sequence)
        var droppedCount: UInt64 = 0
        var deliveredCount: UInt64 = 0
        for continuation in continuations {
            switch continuation.yield(frame) {
            case .dropped: droppedCount += 1; deliveredCount += 1
            case .enqueued: deliveredCount += 1
            case .terminated: break
            @unknown default: break
            }
        }
        let dropped = droppedCount, delivered = deliveredCount
        if dropped > 0 || delivered > 0 {
            state.withLock {
                $0.stats.dropped += dropped
                $0.stats.delivered += delivered
            }
        }
        return frame
    }

    /// Ends every subscription (the source stopped).
    public func finishAll() {
        let continuations = state.withLock { s -> [AsyncStream<CameraFrame>.Continuation] in
            let all = Array(s.continuations.values)
            s.continuations.removeAll()
            return all
        }
        continuations.forEach { $0.finish() }
    }

    /// Resets counters and the sequence (a new capture run).
    public func reset() {
        state.withLock {
            $0.sequence = 0
            $0.lastArrival = nil
            $0.stats = Stats()
        }
    }

    public var stats: Stats { state.withLock { $0.stats } }
    public var subscriberCount: Int { state.withLock { $0.continuations.count } }
}
