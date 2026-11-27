import Foundation

// Every tunable number in FaceTag lives here or in `FOVCalibration`, with the Phase 0
// answer it comes from. No magic numbers elsewhere.

/// Matching rules (Phase 0 answers 17, 19, 20).
public enum RecognitionConstants {
    /// MobileFaceNet `w600k_mbf` output size.
    public static let embeddingDimension = 512
    /// Aligned crop side length the model expects.
    public static let alignedCropSize = 112
    /// Minimum cosine similarity for a match (owner spec).
    public static let similarityThreshold: Float = 0.6
    /// The best person must beat the runner-up by at least this much.
    public static let minimumMargin: Float = 0.08
    /// Shown on the glasses for faces that match nobody.
    public static let unknownLabel = "?"
}

/// Face quality gates (Phase 0 answer 21).
public struct QualityGate: Sendable, Equatable {
    public var minCaptureQuality: Float
    public var minFaceWidthPx: Double
    public var maxAbsYawDegrees: Double
    public var maxAbsRollDegrees: Double
    /// Minimum Laplacian variance on the aligned crop.
    public var minSharpness: Double

    public init(minCaptureQuality: Float, minFaceWidthPx: Double, maxAbsYawDegrees: Double, maxAbsRollDegrees: Double, minSharpness: Double) {
        self.minCaptureQuality = minCaptureQuality
        self.minFaceWidthPx = minFaceWidthPx
        self.maxAbsYawDegrees = maxAbsYawDegrees
        self.maxAbsRollDegrees = maxAbsRollDegrees
        self.minSharpness = minSharpness
    }

    /// Default Laplacian-variance floor on the 112×112 aligned crop.
    ///
    /// Tuned at Gate 2 on the 20 private fixture photos as 720×1280 frames (Vision on an
    /// Apple-silicon Mac). Every face within the pose limits scored ≥ 141.9, and every copy
    /// blurred with σ = 1.5 crop px scored ≤ 57.8. 75 sits between them, closer to the blurred
    /// side because live glasses frames will be softer than downscaled phone photos.
    /// Re-check on real stream frames at Gate 3.
    public static let defaultMinSharpness: Double = 75

    /// Gate for enrollment captures.
    public static let enrollment = QualityGate(
        minCaptureQuality: 0.5, minFaceWidthPx: 96,
        maxAbsYawDegrees: 25, maxAbsRollDegrees: 20,
        minSharpness: defaultMinSharpness
    )

    /// Gate for live recognition.
    ///
    /// Gate 4 (was 48 px / 0.3): the glasses camera's Bluetooth Classic stream runs at
    /// 504×896 and drops to 360×640, where faces are small. The recognition-range sweep
    /// (`RecognitionRangeTests`, 16 held-out fixture photos of 3 people at 360×640, 504×896
    /// and 720×1280) found no wrong name at any width from 24 to 48 px, capture floor 0.2 or 0.3,
    /// or sharpness floor 20 to 75. Width 32 admits one more face at 360×640, and capture 0.2
    /// one more at 504×896. Rank-1 stayed 100% of admitted faces. Sharpness made no
    /// difference, so it stays at 75. The detector's landmark cutoff follows this width.
    ///
    /// Roll is 35° (was 20°): the five-point similarity alignment removes in-plane
    /// rotation before embedding, so roll barely affects the embedding. On the glasses
    /// (Gate 4 hardware) roll was the top rejection reason (326 of 366 rejected faces at
    /// about −20° to −30°). Yaw, which alignment cannot undo, stays at 25°.
    public static let recognition = QualityGate(
        minCaptureQuality: 0.2, minFaceWidthPx: 32,
        maxAbsYawDegrees: 25, maxAbsRollDegrees: 35,
        minSharpness: defaultMinSharpness
    )
}

/// Tracker and embedding-cache rules (Phase 0 answer 23 and owner spec).
public enum TrackerConstants {
    /// Minimum IoU to associate a detection with an existing track.
    public static let iouAssociationThreshold = 0.3
    /// Drop a track not seen for this long.
    public static let trackTimeout: TimeInterval = 0.5
    /// Maximum faces tracked (and drawn) at once, largest first.
    public static let maxTracks = 3
    /// Re-embed a track when its box center moves more than this many stream pixels…
    public static let reembedMovementPx = 15.0
    /// …or when this much time has passed since its last embedding…
    public static let reembedInterval: TimeInterval = 0.5
    // …or when its face quality improves by at least `reembedQualityGain`
    // (`FaceQuality.isBetter(than:byAtLeast:)`).
    /// Capture-quality gain that counts as "improved". Vision's score jitters by a few
    /// hundredths between frames of a still face; without a margin almost every frame
    /// would re-embed.
    public static let reembedQualityGain: Float = 0.05
    /// Longest a box is extrapolated (constant velocity) past its last detection.
    public static let predictionHorizon: TimeInterval = 0.25
    /// Speed clamp for constant-velocity prediction, in stream pixels per second.
    public static let maxPredictedSpeedPxPerSecond = 2000.0
}

/// Glasses camera stream settings (Phase 0 answer 22).
public enum StreamConstants {
    /// Portrait stream size for `StreamingResolution.high`.
    public static let width = 720
    public static let height = 1280
    public static let frameRate: UInt = 15
    /// Detection target range from the owner spec.
    public static let detectionTargetFPS: ClosedRange<Double> = 10...15
}

/// Motion settings (Phase 0 answer 14).
public enum MotionConstants {
    public static let gyroSamplingHz = 60
}

/// Enrollment capture (Phase 0 answers 24, 25).
public enum EnrollmentConstants {
    /// Quality-gated frames to auto-capture per person.
    public static let framesToCapture = 5
    /// Fewest frames that still make a usable template.
    public static let minimumFrames = 3
}

/// Performance targets (owner spec).
public enum PerformanceTargets {
    public static let feltLatencyMs = 150.0
    /// Never queue more than this many pending frames.
    public static let maxPendingFrames = 1
}
