import FaceTagCore
import os

/// `CosineMatcher` with a threshold that can change while the live pipeline runs. This
/// backs the debug threshold slider (Phase 0 answer 19). The committed default stays
/// `RecognitionConstants.similarityThreshold`; this only overrides it at runtime.
public final class AdjustableThresholdMatcher: IdentityMatching, Sendable {
    /// Slider range. Below 0.35 the fixtures start to approach cross-person scores
    /// (highest about 0.26).
    public static let allowedRange: ClosedRange<Float> = 0.35...0.80

    private let current: OSAllocatedUnfairLock<Float>
    public let minimumMargin: Float

    public init(threshold: Float = RecognitionConstants.similarityThreshold,
                minimumMargin: Float = RecognitionConstants.minimumMargin) {
        self.current = OSAllocatedUnfairLock(initialState: Self.clamp(threshold))
        self.minimumMargin = minimumMargin
    }

    public var threshold: Float { current.withLock { $0 } }

    /// Changes the threshold for every later match, clamped to `allowedRange`.
    public func setThreshold(_ value: Float) {
        current.withLock { $0 = Self.clamp(value) }
    }

    public func match(_ embedding: FaceEmbedding, against templates: [IdentityTemplate]) throws -> MatchResult {
        try CosineMatcher(threshold: threshold, minimumMargin: minimumMargin).match(embedding, against: templates)
    }

    private static func clamp(_ value: Float) -> Float {
        min(max(value, allowedRange.lowerBound), allowedRange.upperBound)
    }
}
