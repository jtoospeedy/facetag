import CoreGraphics
import Foundation

/// A face rectangle in stream pixel coordinates (origin top-left, y down).
public struct FaceBox: Sendable, Hashable {
    public var rect: CGRect

    public init(rect: CGRect) {
        self.rect = rect
    }

    public init(x: CGFloat, y: CGFloat, width: CGFloat, height: CGFloat) {
        self.rect = CGRect(x: x, y: y, width: width, height: height)
    }

    public var center: CGPoint { CGPoint(x: rect.midX, y: rect.midY) }
    public var width: CGFloat { rect.width }
    public var area: CGFloat { max(0, rect.width) * max(0, rect.height) }

    /// Intersection-over-union, 0…1. Used by the tracker to associate detections.
    public func iou(with other: FaceBox) -> Double {
        let intersection = rect.intersection(other.rect)
        guard !intersection.isNull, intersection.width > 0, intersection.height > 0 else { return 0 }
        let inter = intersection.width * intersection.height
        let union = area + other.area - inter
        return union > 0 ? Double(inter / union) : 0
    }

    /// Distance between box centers, in pixels. Used by the embedding-cache rule.
    public func centerDistance(to other: FaceBox) -> Double {
        let dx = center.x - other.center.x
        let dy = center.y - other.center.y
        return Double((dx * dx + dy * dy).squareRoot())
    }

    /// The box moved by a pixel offset.
    public func offsetBy(dx: CGFloat, dy: CGFloat) -> FaceBox {
        FaceBox(rect: rect.offsetBy(dx: dx, dy: dy))
    }
}

/// The five alignment points ArcFace-style models expect, in stream pixels.
public struct FaceLandmarks5: Sendable, Equatable {
    public var leftEye: CGPoint
    public var rightEye: CGPoint
    public var nose: CGPoint
    public var mouthLeft: CGPoint
    public var mouthRight: CGPoint

    public init(leftEye: CGPoint, rightEye: CGPoint, nose: CGPoint, mouthLeft: CGPoint, mouthRight: CGPoint) {
        self.leftEye = leftEye
        self.rightEye = rightEye
        self.nose = nose
        self.mouthLeft = mouthLeft
        self.mouthRight = mouthRight
    }

    public var points: [CGPoint] { [leftEye, rightEye, nose, mouthLeft, mouthRight] }
}

/// Measured quality of one detected face.
public struct FaceQuality: Sendable, Equatable {
    /// `VNDetectFaceCaptureQualityRequest` score, 0…1.
    public var captureQuality: Float
    /// Face box width in stream pixels.
    public var faceWidthPx: Double
    public var yawDegrees: Double
    public var rollDegrees: Double
    /// Variance of the Laplacian over the aligned crop; higher is sharper.
    public var sharpness: Double

    public init(captureQuality: Float, faceWidthPx: Double, yawDegrees: Double, rollDegrees: Double, sharpness: Double) {
        self.captureQuality = captureQuality
        self.faceWidthPx = faceWidthPx
        self.yawDegrees = yawDegrees
        self.rollDegrees = rollDegrees
        self.sharpness = sharpness
    }

    public func passes(_ gate: QualityGate) -> Bool {
        captureQuality >= gate.minCaptureQuality
            && faceWidthPx >= gate.minFaceWidthPx
            && abs(yawDegrees) <= gate.maxAbsYawDegrees
            && abs(rollDegrees) <= gate.maxAbsRollDegrees
            && sharpness >= gate.minSharpness
    }

    /// True when this quality is better than `other` for the embedding-cache rule.
    public func isBetter(than other: FaceQuality) -> Bool {
        captureQuality > other.captureQuality
    }

    /// True when this capture quality beats `other`'s by at least `margin`.
    public func isBetter(than other: FaceQuality, byAtLeast margin: Float) -> Bool {
        captureQuality >= other.captureQuality + margin
    }
}

/// One face found in one frame.
public struct FaceDetection: Sendable, Equatable {
    public var box: FaceBox
    public var landmarks: FaceLandmarks5?
    public var quality: FaceQuality?
    public var frameSequence: UInt64
    public var frameTime: MonotonicTime

    public init(box: FaceBox, landmarks: FaceLandmarks5?, quality: FaceQuality?, frameSequence: UInt64, frameTime: MonotonicTime) {
        self.box = box
        self.landmarks = landmarks
        self.quality = quality
        self.frameSequence = frameSequence
        self.frameTime = frameTime
    }
}

/// An enrolled person, as the recognizer sees them.
public struct Identity: Sendable, Hashable, Identifiable, Codable {
    public let id: UUID
    public var displayName: String

    public init(id: UUID = UUID(), displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

/// An L2-normalized face embedding.
public struct FaceEmbedding: Sendable, Equatable, Codable {
    /// Unit-length vector (length `RecognitionConstants.embeddingDimension` for MobileFaceNet).
    public let vector: [Float]

    /// Normalizes `raw` to unit length. Returns nil for an empty or all-zero vector.
    public init?(normalizing raw: [Float]) {
        let norm = raw.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        guard !raw.isEmpty, norm > .ulpOfOne, norm.isFinite else { return nil }
        self.vector = raw.map { $0 / norm }
    }

    public var dimension: Int { vector.count }

    /// Cosine similarity. Both vectors are unit length, so this is the dot product.
    /// Returns nil if the dimensions differ.
    public func cosineSimilarity(with other: FaceEmbedding) -> Float? {
        guard vector.count == other.vector.count else { return nil }
        var dot: Float = 0
        for i in vector.indices { dot += vector[i] * other.vector[i] }
        return dot
    }
}

/// Everything the matcher knows about one enrolled person: all their enrollment
/// embeddings (Phase 0 answer 20). Matching takes the best score across them.
public struct IdentityTemplate: Sendable, Equatable {
    public let identity: Identity
    public let embeddings: [FaceEmbedding]

    public init(identity: Identity, embeddings: [FaceEmbedding]) {
        self.identity = identity
        self.embeddings = embeddings
    }
}

/// The recognizer's answer for one face.
public enum MatchResult: Sendable, Equatable {
    case known(Identity, similarity: Float)
    /// No enrolled person passed the threshold and margin rules. `bestSimilarity` is
    /// the top score seen (nil when nobody is enrolled), for the debug HUD.
    case unknown(bestSimilarity: Float?)

    /// The text shown on the glasses: name plus confidence (Phase 0 answer 13), or "?".
    public var glassesLabel: String {
        switch self {
        case .known(let identity, let similarity):
            return "\(identity.displayName) \(String(format: "%.2f", similarity))"
        case .unknown:
            return RecognitionConstants.unknownLabel
        }
    }

    public var identity: Identity? {
        if case .known(let identity, _) = self { return identity }
        return nil
    }
}

/// A face being tracked across frames.
public struct TrackedFace: Sendable, Identifiable, Equatable {
    /// Stable for the life of the track.
    public let id: UInt64
    public var box: FaceBox
    public var lastDetectionTime: MonotonicTime
    public var quality: FaceQuality?
    /// Nil until the first embedding + match completes (tier 1 vs tier 2 of the overlay).
    public var match: MatchResult?

    public init(id: UInt64, box: FaceBox, lastDetectionTime: MonotonicTime, quality: FaceQuality?, match: MatchResult?) {
        self.id = id
        self.box = box
        self.lastDetectionTime = lastDetectionTime
        self.quality = quality
        self.match = match
    }
}

/// Thrown by code paths that a later gate delivers. Never used to fake success.
public struct NotImplementedYet: Error, CustomStringConvertible, Equatable {
    public let feature: String
    public let gate: Int

    public init(_ feature: String, gate: Int) {
        self.feature = feature
        self.gate = gate
    }

    public var description: String { "\(feature) is not implemented yet (delivered at Gate \(gate))." }
}
