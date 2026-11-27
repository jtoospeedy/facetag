import FaceTagCore
import Foundation
import LatencyKit
import os

/// Tunables for `FacePipeline.run`.
public struct LivePipelineConfiguration: Sendable, Equatable {
    /// Shortest time between the starts of two detections. 1/15 s caps detection at the
    /// 10–15 fps target; frames arriving in between replace each other in the slot.
    public var minDetectionInterval: TimeInterval
    /// Gate a face must pass (after alignment) before it is embedded.
    public var qualityGate: QualityGate

    public init(minDetectionInterval: TimeInterval = 1.0 / StreamConstants.detectionTargetFPS.upperBound,
                qualityGate: QualityGate = .recognition) {
        self.minDetectionInterval = minDetectionInterval
        self.qualityGate = qualityGate
    }
}

/// What the live loop has done so far. Read with `FacePipeline.liveCounters()`.
public struct LiveCounters: Sendable, Equatable {
    /// Frames received from the source.
    public var framesIn = 0
    /// Frames replaced in the one-value slot before detection took them.
    public var framesDropped: UInt64 = 0
    /// Frames that went through detection.
    public var framesDetected = 0
    /// Faces found, summed over detected frames.
    public var facesDetected = 0
    /// Tracks the embedding cache skipped (no re-embedding needed).
    public var cacheHits = 0
    /// Faces without landmarks, or whose landmarks gave no valid alignment.
    public var notAlignable = 0
    /// Aligned faces that failed the quality gate (never embedded).
    public var qualityRejected = 0
    /// How often each gate rule failed (a face can fail several), for live tuning.
    public var rejectionsByRule: [QualityFailure: Int] = [:]
    /// The most recent quality-rejected face's measurements, for live tuning.
    public var lastRejectedQuality: FaceQuality?
    /// Embedding jobs handed to the embedding task.
    public var embedJobsQueued = 0
    /// Embedding jobs replaced by a newer one before the embedding task took them.
    public var embedJobsDropped: UInt64 = 0
    /// Faces embedded and matched.
    public var facesEmbedded = 0
    public var detectionErrors = 0
    public var embeddingErrors = 0

    public init() {}
}

/// One live run of `FacePipeline`. Internal; reached through `FacePipeline.run`.
final class LivePipelineRun: Sendable {
    private struct Crop: Sendable {
        let trackID: UInt64
        let aligned: AlignedFace
    }

    private struct EmbedJob: Sendable {
        let frameTime: MonotonicTime
        let crops: [Crop]
    }

    private let pipeline: FacePipeline
    private let templates: @Sendable () -> [IdentityTemplate]
    private let frameSlot = LatestValueSlot<CameraFrame>()
    private let embedSlot = LatestValueSlot<EmbedJob>()
    private let stats = OSAllocatedUnfairLock(initialState: LiveCounters())
    private let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

    init(pipeline: FacePipeline, templates: @escaping @Sendable () -> [IdentityTemplate]) {
        self.pipeline = pipeline
        self.templates = templates
    }

    func counters() -> LiveCounters {
        var c = stats.withLock { $0 }
        c.framesDropped = frameSlot.droppedCount
        c.embedJobsDropped = embedSlot.droppedCount
        return c
    }

    func start(frames: AsyncStream<CameraFrame>) -> AsyncStream<PipelineEvent> {
        let (events, continuation) = AsyncStream<PipelineEvent>.makeStream(bufferingPolicy: .unbounded)

        let intake = Task { [self] in
            for await frame in frames {
                if Task.isCancelled { break }
                stats.withLock { $0.framesIn += 1 }
                pipeline.latency.record(.frameIntake, milliseconds: MonotonicTime.now().milliseconds(since: frame.arrivalTime))
                frameSlot.put(frame)
            }
            frameSlot.finish()
        }
        let detection = Task { [self] in
            await detectionLoop(continuation)
            embedSlot.finish()
        }
        let embedding = Task { [self] in
            await embeddingLoop(continuation)
        }
        let supervisor = Task {
            await detection.value
            await embedding.value
            continuation.finish()
        }
        tasks.withLock { $0 = [intake, detection, embedding, supervisor] }

        continuation.onTermination = { [self] _ in
            stop()
        }
        return events
    }

    /// Cancels every task and releases anyone waiting on a slot.
    func stop() {
        let running = tasks.withLock { $0 }
        for task in running { task.cancel() }
        frameSlot.finish()
        embedSlot.finish()
    }

    // MARK: - Detection (tier 1)

    private func detectionLoop(_ continuation: AsyncStream<PipelineEvent>.Continuation) async {
        let config = pipeline.liveConfiguration
        var lastStart: MonotonicTime?
        while !Task.isCancelled {
            if let lastStart {
                let wait = config.minDetectionInterval - MonotonicTime.now().seconds(since: lastStart)
                if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
                if Task.isCancelled { break }
            }
            guard let frame = await frameSlot.next() else { break }
            lastStart = .now()
            let boxInterval = pipeline.latency.begin(.endToEndBox, at: frame.arrivalTime)

            let detections: [FaceDetection]
            do {
                detections = try await pipeline.detector.detect(in: frame)
            } catch {
                stats.withLock { $0.detectionErrors += 1 }
                continue
            }
            let update = pipeline.tracker.updateAssigning(detections, at: frame.arrivalTime)
            stats.withLock {
                $0.framesDetected += 1
                $0.facesDetected += detections.count
            }
            continuation.yield(.tracksUpdated(update.tracks, frameTime: frame.arrivalTime))
            pipeline.latency.end(boxInterval)

            // Only the tracks the cache says need it are aligned, gated and embedded.
            var crops: [Crop] = []
            for assignment in update.assignments {
                guard pipeline.tracker.needsEmbedding(trackID: assignment.trackID, at: frame.arrivalTime) else {
                    stats.withLock { $0.cacheHits += 1 }
                    continue
                }
                let detection = detections[assignment.detectionIndex]
                guard detection.landmarks != nil,
                      let aligned = try? pipeline.aligner.align(detection, in: frame) else {
                    stats.withLock { $0.notAlignable += 1 }
                    continue
                }
                let assessment = FaceQualityScorer.assess(aligned, against: config.qualityGate)
                guard assessment.passes else {
                    stats.withLock {
                        $0.qualityRejected += 1
                        for failure in assessment.failures { $0.rejectionsByRule[failure, default: 0] += 1 }
                        $0.lastRejectedQuality = assessment.quality
                    }
                    continue
                }
                crops.append(Crop(trackID: assignment.trackID, aligned: aligned))
            }
            if !crops.isEmpty {
                stats.withLock { $0.embedJobsQueued += 1 }
                embedSlot.put(EmbedJob(frameTime: frame.arrivalTime, crops: crops))
            }
        }
    }

    // MARK: - Embedding (tier 2)

    private func embeddingLoop(_ continuation: AsyncStream<PipelineEvent>.Continuation) async {
        while !Task.isCancelled, let job = await embedSlot.next() {
            for crop in job.crops {
                if Task.isCancelled { return }
                guard pipeline.tracker.contains(trackID: crop.trackID) else { continue }
                // Recorded when the work starts (not when it was queued), so a job that a
                // newer one replaced does not hold the track back for the cache interval.
                pipeline.tracker.recordEmbedding(trackID: crop.trackID, at: job.frameTime,
                                                 center: crop.aligned.detection.box.center,
                                                 quality: crop.aligned.detection.quality)
                let labelInterval = pipeline.latency.begin(.endToEndLabel, at: job.frameTime)
                do {
                    let embedding = try await pipeline.embedder.embed(crop.aligned)
                    let result = try pipeline.latency.measure(.matching) {
                        try pipeline.matcher.match(embedding, against: templates())
                    }
                    pipeline.tracker.recordMatch(trackID: crop.trackID, result: result)
                    stats.withLock { $0.facesEmbedded += 1 }
                    continuation.yield(.matched(trackID: crop.trackID, result: result, frameTime: job.frameTime))
                    pipeline.latency.end(labelInterval)
                } catch {
                    stats.withLock { $0.embeddingErrors += 1 }
                }
            }
        }
    }
}
