import FaceTagCore
import Foundation
import os

/// Live enrollment capture: takes frames from the running camera, runs each through
/// `FacePipeline.processFrame` with `gate` (default `.enrollment`), and keeps the largest
/// face's embedding when it passes. Accepted frames are at least `spacing` apart. It stops
/// at `target` accepted frames, after `timeout`, or when cancelled, and returns what it has.
///
/// Frames are only read, never stored; only embeddings leave this type.
public struct LiveEnrollmentCapture: Sendable {
    /// One accepted frame.
    public struct Capture: Sendable {
        public let embedding: FaceEmbedding
        public let quality: FaceQuality
        public let frameTime: MonotonicTime
        public let frameSequence: UInt64
    }

    /// Reported after every examined frame.
    public struct Progress: Sendable, Equatable {
        public var accepted: Int
        public var examined: Int
        /// Why the latest examined frame was not accepted, if it wasn't.
        public var lastRejection: String?

        public init(accepted: Int, examined: Int, lastRejection: String?) {
            self.accepted = accepted
            self.examined = examined
            self.lastRejection = lastRejection
        }
    }

    public enum Outcome: Sendable {
        /// `target` frames accepted.
        case completed([Capture])
        /// `timeout` passed first.
        case timedOut([Capture])
        /// The camera stopped delivering frames first.
        case sourceEnded([Capture])
        /// The calling task was cancelled.
        case cancelled([Capture])

        public var captures: [Capture] {
            switch self {
            case .completed(let c), .timedOut(let c), .sourceEnded(let c), .cancelled(let c): c
            }
        }
    }

    private enum Stop: Sendable {
        case target, timeout, sourceEnded, cancelled
    }

    public let pipeline: FacePipeline
    public let gate: QualityGate
    public let target: Int
    public let spacing: TimeInterval
    public let timeout: TimeInterval

    public init(pipeline: FacePipeline,
                gate: QualityGate = .enrollment,
                target: Int = EnrollmentConstants.framesToCapture,
                spacing: TimeInterval = EnrollmentConstants.liveCaptureSpacing,
                timeout: TimeInterval = EnrollmentConstants.liveCaptureTimeout) {
        self.pipeline = pipeline
        self.gate = gate
        self.target = target
        self.spacing = spacing
        self.timeout = timeout
    }

    /// Runs until `target` frames are accepted, `timeout` passes, the frames end, or the
    /// calling task is cancelled.
    public func run(frames: AsyncStream<CameraFrame>,
                    progress: @escaping @Sendable (Progress) -> Void = { _ in }) async -> Outcome {
        let box = OSAllocatedUnfairLock(initialState: [Capture]())
        let stop = await withTaskGroup(of: Stop.self) { group -> Stop in
            group.addTask {
                await collect(frames: frames, into: box, progress: progress)
            }
            group.addTask {
                do {
                    try await Task.sleep(for: .seconds(timeout))
                    return .timeout
                } catch {
                    return .cancelled
                }
            }
            let first = await group.next() ?? .cancelled
            group.cancelAll()
            return first
        }
        let captures = box.withLock { $0 }
        if Task.isCancelled { return .cancelled(captures) }
        switch stop {
        case .target: return .completed(captures)
        case .timeout: return .timedOut(captures)
        case .sourceEnded: return .sourceEnded(captures)
        case .cancelled: return .cancelled(captures)
        }
    }

    private func collect(frames: AsyncStream<CameraFrame>,
                         into box: OSAllocatedUnfairLock<[Capture]>,
                         progress: @Sendable (Progress) -> Void) async -> Stop {
        var state = Progress(accepted: 0, examined: 0, lastRejection: nil)
        var lastAccepted: MonotonicTime?
        for await frame in frames {
            if Task.isCancelled { return .cancelled }
            if let lastAccepted, frame.arrivalTime.seconds(since: lastAccepted) < spacing { continue }
            state.examined += 1
            do {
                let faces = try await pipeline.processFrame(frame, templates: [], gate: gate)
                if case .matched(let assessment, let embedding, _)? = faces.first?.outcome {
                    box.withLock {
                        $0.append(Capture(embedding: embedding, quality: assessment.quality,
                                          frameTime: frame.arrivalTime, frameSequence: frame.sequence))
                    }
                    lastAccepted = frame.arrivalTime
                    state.accepted += 1
                    state.lastRejection = nil
                } else if let assessment = faces.first?.assessment {
                    state.lastRejection = PhotoEnrollmentProcessor.describe(assessment)
                } else {
                    state.lastRejection = faces.isEmpty ? "No face in view." : "Face too small or unclear."
                }
            } catch {
                state.lastRejection = PhotoEnrollmentProcessor.describe(error)
            }
            progress(state)
            if state.accepted >= target { return .target }
        }
        return Task.isCancelled ? .cancelled : .sourceEnded
    }
}
