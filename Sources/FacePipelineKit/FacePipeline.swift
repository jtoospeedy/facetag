import CoreVideo
import FaceTagCore
import LatencyKit
import os

/// Finds faces in one frame (Vision rectangles + landmarks + capture quality).
public protocol FaceDetecting: Sendable {
    func detect(in frame: CameraFrame) async throws -> [FaceDetection]
}

/// A 112×112 face crop aligned to the ArcFace five-point template.
public struct AlignedFace: @unchecked Sendable {
    // CVPixelBuffer has no Sendable annotation; the crop is never mutated after creation.
    public let pixelBuffer: CVPixelBuffer
    public let detection: FaceDetection

    public init(pixelBuffer: CVPixelBuffer, detection: FaceDetection) {
        self.pixelBuffer = pixelBuffer
        self.detection = detection
    }
}

/// Produces the aligned crop for one detection.
public protocol FaceAligning: Sendable {
    func align(_ detection: FaceDetection, in frame: CameraFrame) throws -> AlignedFace
}

/// Turns an aligned crop into an L2-normalized embedding.
public protocol FaceEmbedder: Sendable {
    func embed(_ face: AlignedFace) async throws -> FaceEmbedding
}

/// Compares an embedding against the enrolled templates.
public protocol IdentityMatching: Sendable {
    func match(_ embedding: FaceEmbedding, against templates: [IdentityTemplate]) throws -> MatchResult
}

/// What the pipeline reports, in the order the two overlay tiers need it.
public enum PipelineEvent: Sendable {
    /// Tier 1: boxes for this frame's tracks, emitted as soon as detection finishes.
    case tracksUpdated([TrackedFace], frameTime: MonotonicTime)
    /// Tier 2: a track's identity, emitted when its embedding and match finish.
    case matched(trackID: UInt64, result: MatchResult, frameTime: MonotonicTime)
}

/// Frame queue → detection → alignment → embedding → match.
///
/// Detection of frame N runs concurrently with embedding of frame N-1's crops, on
/// separate queues. Frames arrive through a `LatestValueSlot`, so at most one frame is
/// ever pending.
public final class FacePipeline: Sendable {
    public let detector: any FaceDetecting
    public let aligner: any FaceAligning
    public let embedder: any FaceEmbedder
    public let matcher: any IdentityMatching
    public let latency: LatencyTracker
    /// Track IDs and the embedding cache for the live loop (`run`).
    public let tracker: IoUTracker
    public let liveConfiguration: LivePipelineConfiguration

    private let liveRun = OSAllocatedUnfairLock<LivePipelineRun?>(initialState: nil)

    public init(detector: any FaceDetecting,
                aligner: any FaceAligning,
                embedder: any FaceEmbedder,
                matcher: any IdentityMatching,
                latency: LatencyTracker,
                tracker: IoUTracker = IoUTracker(),
                liveConfiguration: LivePipelineConfiguration = LivePipelineConfiguration()) {
        self.detector = detector
        self.aligner = aligner
        self.embedder = embedder
        self.matcher = matcher
        self.latency = latency
        self.tracker = tracker
        self.liveConfiguration = liveConfiguration
    }

    /// Runs the live loop over `frames` and reports two-tier events.
    ///
    /// - Frames go through a one-value `LatestValueSlot`: never more than one pending,
    ///   newest wins, drops counted.
    /// - A detection task takes the newest frame at most every
    ///   `liveConfiguration.minDetectionInterval` (about 15 fps), runs detection and the
    ///   tracker, and emits `.tracksUpdated` at once (tier 1). It then aligns and
    ///   quality-gates only the tracks the embedding cache says need it, and hands those
    ///   crops to the embedding task through a second one-value slot.
    /// - A separate embedding task embeds and matches those crops while detection moves
    ///   on to the next frame, and emits `.matched` per track (tier 2). A face that fails
    ///   the quality gate is never embedded and never gets a `.matched` event, so a track
    ///   keeps its last good label (or none).
    ///
    /// The stream finishes when `frames` ends; cancelling the consumer stops both tasks.
    /// Counters: `liveCounters()`. Only one run at a time per pipeline; starting a new run
    /// replaces the counters of the previous one.
    public func run(frames: AsyncStream<CameraFrame>,
                    templates: @escaping @Sendable () -> [IdentityTemplate]) -> AsyncStream<PipelineEvent> {
        let run = LivePipelineRun(pipeline: self, templates: templates)
        liveRun.withLock { $0 = run }
        return run.start(frames: frames)
    }

    /// Counters of the current (or last) live run; all zero before any run.
    public func liveCounters() -> LiveCounters {
        liveRun.withLock { $0?.counters() } ?? LiveCounters()
    }

    /// Processes one frame end to end: detect → (largest `TrackerConstants.maxTracks` faces)
    /// → align → quality gate → embed → match. Faces without landmarks, or that fail
    /// `gate`, are reported unmatched (`.unknown(bestSimilarity: nil)`) with no embedding.
    ///
    /// Used by the headless Gate 2 tests, and with `gate: .enrollment` by the enrollment
    /// capture (Gate 4), which keeps the returned embeddings. Detection, alignment and
    /// embedding time themselves when built with this pipeline's `LatencyTracker`; this
    /// method times only matching, so no stage is counted twice.
    public func processFrame(_ frame: CameraFrame,
                             templates: [IdentityTemplate],
                             gate: QualityGate = .recognition) async throws -> [ProcessedFace] {
        let detections = try await detector.detect(in: frame)
        let largestFirst = detections
            .sorted { $0.box.area > $1.box.area }
            .prefix(TrackerConstants.maxTracks)

        var results: [ProcessedFace] = []
        for detection in largestFirst {
            guard detection.landmarks != nil else {
                results.append(ProcessedFace(detection: detection, outcome: .noLandmarks))
                continue
            }
            let aligned: AlignedFace
            do {
                aligned = try aligner.align(detection, in: frame)
            } catch let error as AlignmentError {
                results.append(ProcessedFace(detection: detection, outcome: .alignmentFailed(error)))
                continue
            }
            let assessment = FaceQualityScorer.assess(aligned, against: gate)
            guard assessment.passes else {
                results.append(ProcessedFace(detection: aligned.detection, outcome: .rejected(assessment)))
                continue
            }
            let embedding = try await embedder.embed(aligned)
            let match = try latency.measure(.matching) {
                try matcher.match(embedding, against: templates)
            }
            results.append(ProcessedFace(detection: aligned.detection,
                                         outcome: .matched(assessment, embedding: embedding, match: match)))
        }
        return results
    }
}

/// One face from `FacePipeline.processFrame`, with how far it got through the pipeline.
public struct ProcessedFace: Sendable {
    public enum Outcome: Sendable {
        /// Vision found a face box but no landmarks, so it cannot be aligned.
        case noLandmarks
        /// The landmarks could not produce a valid similarity transform.
        case alignmentFailed(AlignmentError)
        /// Aligned, but failed the quality gate, so it was not embedded.
        case rejected(QualityAssessment)
        /// Passed the gate, embedded and matched.
        case matched(QualityAssessment, embedding: FaceEmbedding, match: MatchResult)
    }

    /// The detection. Once aligned, its quality includes the measured sharpness.
    public let detection: FaceDetection
    public let outcome: Outcome

    public init(detection: FaceDetection, outcome: Outcome) {
        self.detection = detection
        self.outcome = outcome
    }

    /// The match, or `.unknown(bestSimilarity: nil)` ("?") when the face was not embedded.
    public var match: MatchResult {
        if case .matched(_, _, let match) = outcome { return match }
        return .unknown(bestSimilarity: nil)
    }

    /// The embedding, when the face passed the gate.
    public var embedding: FaceEmbedding? {
        if case .matched(_, let embedding, _) = outcome { return embedding }
        return nil
    }

    /// The quality assessment, when the face could be aligned.
    public var assessment: QualityAssessment? {
        switch outcome {
        case .rejected(let assessment), .matched(let assessment, _, _): return assessment
        case .noLandmarks, .alignmentFailed: return nil
        }
    }
}
