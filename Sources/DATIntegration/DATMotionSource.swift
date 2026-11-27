import FaceTagCore
import Foundation
import MWDATCore
import MWDATMotion
import os

/// Where a motion sample came from, mirroring `MWDATMotion.MotionSource` so FaceTag's mapping
/// can be tested without SDK types.
public enum MotionSampleOrigin: String, Sendable, Equatable {
    case glasses
    case neuralBand
    case unknown

    init(_ source: MWDATMotion.MotionSource) {
        switch source {
        case .glasses: self = .glasses
        case .neuralBand: self = .neuralBand
        case .unknown: self = .unknown
        @unknown default: self = .unknown
        }
    }
}

/// Motion capability lifecycle, as FaceTag reports it.
public enum GlassesMotionState: String, Sendable, Equatable {
    case detached
    case stopped
    case starting
    case started
    case stopping

    init(_ state: MotionState) {
        switch state {
        case .stopped: self = .stopped
        case .starting: self = .starting
        case .started: self = .started
        case .stopping: self = .stopping
        @unknown default: self = .stopped
        }
    }
}

enum GlassesMotionEvent: Sendable {
    case state(GlassesMotionState)
    case error(MotionError)
}

/// Glasses gyroscope samples as a `MotionSource` (MWDATMotion at 60 Hz).
///
/// Samples are mapped to `GyroSample` (rad/s in the glasses' own axes), keeping the device
/// timestamp. Their `arrivalTime` is the **measurement time on the phone's clock**,
/// reconstructed from the device timestamp by `MotionTiming`, not the moment the sample
/// reached the app: at Gate 3 samples arrived in bursts (the SDK buffers them), so arrival
/// times bunched together and integrating over them mis-timed head motion. Neural Band samples
/// are dropped (averaging a wrist with a head describes neither). `.unknown`-source samples
/// are kept, because the SDK does not promise to tag the glasses' own IMU (DECISIONS.md).
///
/// `DATSessionManager` attaches the capability; consumers call `start()` / `stop()`.
/// `stop()` keeps `gyroSamples()` streams open; `detach` (session end) finishes them.
public final class DATMotionSource: FaceTagCore.MotionSource {
    /// Per-subscriber buffer. Compensation integrates every sample, so this is a cap
    /// against unbounded growth, not a drop policy: about 4 s at 60 Hz.
    public static let subscriberBufferSize = 256

    public struct Status: Sendable, Equatable {
        public var state: GlassesMotionState = .detached
        /// Samples received from the SDK.
        public var received: UInt64 = 0
        /// Samples handed to subscribers as `GyroSample`s.
        public var used: UInt64 = 0
        public var droppedNeuralBand: UInt64 = 0
        public var droppedWithoutGyro: UInt64 = 0
        /// Samples tagged `.unknown` (kept).
        public var unknownSource: UInt64 = 0
        /// Achieved sample rate from device timestamps over the last
        /// `MotionTiming.window`, or nil before the second sample.
        public var measuredHz: Double?
        /// Largest gap between consecutive arrivals in the last window (ms): how bursty
        /// delivery is (about 17 ms when samples arrive one by one at 60 Hz).
        public var maxArrivalGapMs: Double?
    }

    private struct State: Sendable {
        var motion: Motion?
        var tokens: ListenerTokenBag?
        var sampleTask: Task<Void, Never>?
        var continuations: [UUID: AsyncStream<GyroSample>.Continuation] = [:]
        var timing = MotionTiming()
        var status = Status()
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let log = Logger(subsystem: LatencySubsystem.name, category: "GlassesMotion")

    public init() {}

    // MARK: Mapping (pure, tested)

    /// FaceTag's view of one SDK sample, or nil if it isn't usable for head-motion
    /// compensation (Neural Band, or no gyroscope reading).
    public static func gyroSample(timestampNs: Int64, gyroscope: SIMD3<Float>?, origin: MotionSampleOrigin,
                                  arrivalTime: MonotonicTime) -> GyroSample? {
        guard origin != .neuralBand, let gyroscope, gyroscope.x.isFinite, gyroscope.y.isFinite, gyroscope.z.isFinite
        else { return nil }
        return GyroSample(arrivalTime: arrivalTime, deviceTimestampNs: timestampNs, angularVelocity: gyroscope)
    }

    // MARK: MotionSource

    public func gyroSamples() -> AsyncStream<GyroSample> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(
            of: GyroSample.self, bufferingPolicy: .bufferingNewest(Self.subscriberBufferSize))
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.continuations.removeValue(forKey: id) }
        }
        state.withLock { $0.continuations[id] = continuation }
        return stream
    }

    public func start() async throws {
        guard let motion = state.withLock({ $0.motion }) else { throw DATIntegrationError.motionNotAttached }
        motion.start()
    }

    public func stop() async {
        state.withLock { $0.motion }?.stop()
    }

    public var status: Status { state.withLock { $0.status } }
    public var isAttached: Bool { state.withLock { $0.motion != nil } }

    // MARK: Session wiring (DATSessionManager)

    /// Registers state/error listeners and the sample consumer before anyone starts the
    /// capability (Motion is returned stopped).
    func attach(_ motion: Motion, onEvent: @escaping @Sendable (GlassesMotionEvent) -> Void) {
        detach(finishingSubscribers: false)
        let tokens = ListenerTokenBag()
        motion.statePublisher.listen { [weak self] motionState in
            let mapped = GlassesMotionState(motionState)
            self?.state.withLock { $0.status.state = mapped }
            onEvent(.state(mapped))
        }.store(in: tokens)
        motion.errorPublisher.listen { error in onEvent(.error(error)) }.store(in: tokens)
        let samples = motion.samples
        let task = Task.detached(priority: .userInitiated) { [weak self] in
            for await sample in samples {
                guard let self else { return }
                self.handle(sample)
            }
        }
        state.withLock {
            $0.motion = motion
            $0.tokens = tokens
            $0.sampleTask = task
            $0.timing = MotionTiming()
            $0.status = Status(state: .stopped)
        }
    }

    /// Cancels the sample consumer and listeners. Call before `session.removeMotion()`.
    func detach(finishingSubscribers: Bool = true) {
        let (tokens, task, continuations) = state.withLock { s -> (ListenerTokenBag?, Task<Void, Never>?, [AsyncStream<GyroSample>.Continuation]) in
            let result = (s.tokens, s.sampleTask, finishingSubscribers ? Array(s.continuations.values) : [])
            s.motion = nil
            s.tokens = nil
            s.sampleTask = nil
            s.status.state = .detached
            if finishingSubscribers { s.continuations.removeAll() }
            return result
        }
        task?.cancel()
        tokens?.clear()
        continuations.forEach { $0.finish() }
    }

    private func handle(_ sample: MotionSample) {
        let arrival = MonotonicTime.now()
        let origin = MotionSampleOrigin(sample.source)
        let continuations = state.withLock { s -> ([AsyncStream<GyroSample>.Continuation], GyroSample?) in
            s.status.received += 1
            if origin == .unknown { s.status.unknownSource += 1 }
            if origin == .neuralBand { s.status.droppedNeuralBand += 1; return ([], nil) }
            let measured = s.timing.observe(deviceTimestampNs: sample.timestampNs, arrival: arrival)
            s.status.measuredHz = s.timing.measuredHz
            s.status.maxArrivalGapMs = s.timing.maxArrivalGapMs
            guard let gyro = Self.gyroSample(timestampNs: sample.timestampNs, gyroscope: sample.gyroscope?.simd,
                                             origin: origin, arrivalTime: measured) else {
                s.status.droppedWithoutGyro += 1
                return ([], nil)
            }
            s.status.used += 1
            return (Array(s.continuations.values), gyro)
        }
        guard let gyro = continuations.1 else { return }
        continuations.0.forEach { $0.yield(gyro) }
    }
}

/// Timing for one motion stream: achieved rate from device timestamps, and the device
/// clock mapped onto the phone clock.
///
/// **Clock mapping.** Each sample's `arrival − device` is the clock offset plus that
/// sample's delivery delay, which is never negative. So the smallest value over a recent
/// window is the best offset estimate; bursts and late deliveries only add delay. The
/// reconstructed time is `device + offset`, never later than the arrival. If the device
/// clock goes backwards (glasses restart), everything resets.
public struct MotionTiming: Sendable {
    /// Window for the rate and burstiness (s).
    public static let window: TimeInterval = 2
    /// Window for the clock-offset minimum (s). Longer, so the offset doesn't step each time
    /// an old least-delayed sample expires; clock drift over 10 s is well under 1 ms.
    public static let offsetWindow: TimeInterval = 10

    private var deviceTimes: [Int64] = []        // last `window` of device timestamps
    private var arrivals: [MonotonicTime] = []    // matching arrival times
    /// Monotonic deque of (arrival, offset) with increasing offsets: front is the window minimum.
    private var offsets: [(arrival: MonotonicTime, offsetNs: Double)] = []
    private var lastDeviceNs: Int64?

    public init() {}

    /// Records one sample and returns its measurement time on the phone clock.
    public mutating func observe(deviceTimestampNs: Int64, arrival: MonotonicTime) -> MonotonicTime {
        if let last = lastDeviceNs, deviceTimestampNs < last { self = MotionTiming() }
        lastDeviceNs = deviceTimestampNs

        let windowNs = Int64(Self.window * 1e9)
        if deviceTimes.last != deviceTimestampNs {
            deviceTimes.append(deviceTimestampNs)
            arrivals.append(arrival)
        }
        while let first = deviceTimes.first, deviceTimestampNs - first > windowNs {
            deviceTimes.removeFirst()
            arrivals.removeFirst()
        }

        let offset = Double(arrival.nanoseconds) - Double(deviceTimestampNs)
        while let back = offsets.last, back.offsetNs >= offset { offsets.removeLast() }
        offsets.append((arrival, offset))
        while let front = offsets.first, arrival.seconds(since: front.arrival) > Self.offsetWindow { offsets.removeFirst() }

        let minOffset = offsets.first?.offsetNs ?? offset
        let mapped = Double(deviceTimestampNs) + minOffset
        return MonotonicTime(nanoseconds: UInt64(max(0, min(mapped, Double(arrival.nanoseconds)))))
    }

    /// Samples per second of device time over the window, or nil before two samples.
    public var measuredHz: Double? {
        guard deviceTimes.count >= 2, let first = deviceTimes.first, let last = deviceTimes.last, last > first else { return nil }
        return Double(deviceTimes.count - 1) / (Double(last - first) / 1e9)
    }

    /// Largest gap between consecutive arrivals in the window (ms).
    public var maxArrivalGapMs: Double? {
        guard arrivals.count >= 2 else { return nil }
        return zip(arrivals.dropFirst(), arrivals).map { $0.milliseconds(since: $1) }.max()
    }
}
