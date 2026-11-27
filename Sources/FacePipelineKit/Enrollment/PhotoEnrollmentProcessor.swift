import CoreGraphics
import FaceTagCore
import Foundation

/// The outcome of one photo offered for enrollment.
public struct PhotoEnrollmentResult: Sendable {
    public enum Outcome: Sendable {
        /// The photo's face passed the gate; this is its embedding.
        case accepted(embedding: FaceEmbedding, quality: FaceQuality)
        /// Not usable, with a reason a person can act on.
        case rejected(reason: String)
    }

    /// How the photo is named in the UI ("Photo 3", or a file name in tests).
    public let label: String
    public let outcome: Outcome

    public var embedding: FaceEmbedding? {
        if case .accepted(let embedding, _) = outcome { return embedding }
        return nil
    }

    public var quality: FaceQuality? {
        if case .accepted(_, let quality) = outcome { return quality }
        return nil
    }

    public var rejectionReason: String? {
        if case .rejected(let reason) = outcome { return reason }
        return nil
    }
}

/// Enrollment from still photos, in memory only.
///
/// 1. Decode (EXIF orientation applied) and find faces on an **aspect-fit** stream frame,
///    so a face off-centre in a landscape photo isn't cropped away.
/// 2. Reject photos with no face, or with a second face of similar size (a bystander must
///    not be enrolled by mistake).
/// 3. Crop a **close-up** around the subject from the full-resolution photo (face about 35% of
///    the frame width, like a friend about 1 m away) and run it through
///    `FacePipeline.processFrame` with `gate` (default `.photoImport`).
///
/// The photo bytes and every decoded image are dropped when `process` returns.
public struct PhotoEnrollmentProcessor: Sendable {
    public let pipeline: FacePipeline
    public let gate: QualityGate

    public init(pipeline: FacePipeline, gate: QualityGate = .photoImport) {
        self.pipeline = pipeline
        self.gate = gate
    }

    /// Processes one photo's encoded bytes (JPEG, HEIC, PNG…).
    public func process(imageData: Data, label: String, sequence: UInt64 = 0) async -> PhotoEnrollmentResult {
        do {
            let preview = try PhotoFrames.decode(imageData, maxPixelSize: PhotoFrames.detectionDecodeMaxPixelSize)
            return try await process(preview: preview, label: label, sequence: sequence) {
                try PhotoFrames.decode(imageData)
            }
        } catch {
            return PhotoEnrollmentResult(label: label, outcome: .rejected(reason: Self.describe(error)))
        }
    }

    /// Processes one photo file (tests and Files imports read the same way).
    public func process(contentsOf url: URL, label: String, sequence: UInt64 = 0) async -> PhotoEnrollmentResult {
        guard let data = try? Data(contentsOf: url) else {
            return PhotoEnrollmentResult(label: label, outcome: .rejected(reason: PhotoFrames.Failure.unreadable.description))
        }
        return await process(imageData: data, label: label, sequence: sequence)
    }

    private func process(preview: CGImage, label: String, sequence: UInt64,
                         fullResolution: () throws -> CGImage) async throws -> PhotoEnrollmentResult {
        // Pass 1: find the subject without cropping anything away.
        let (fitFrame, placement) = try PhotoFrames.aspectFitFrame(from: preview, sequence: sequence)
        let faces = try await pipeline.detector.detect(in: fitFrame).sorted { $0.box.area > $1.box.area }
        guard let subject = faces.first else {
            return PhotoEnrollmentResult(label: label, outcome: .rejected(reason: "No face found."))
        }
        if let second = faces.dropFirst().first,
           second.box.area >= subject.box.area * EnrollmentConstants.competingFaceAreaRatio {
            return PhotoEnrollmentResult(
                label: label,
                outcome: .rejected(reason: "\(faces.count) faces of similar size. Use a photo of just this person."))
        }

        // Pass 2: the close-up, from the full-resolution photo.
        let full = try fullResolution()
        let faceInPreview = placement.imageRect(forFrameRect: subject.box.rect)
        let toFull = CGFloat(full.width) / CGFloat(preview.width)
        let faceInFull = CGRect(x: faceInPreview.minX * toFull, y: faceInPreview.minY * toFull,
                                width: faceInPreview.width * toFull, height: faceInPreview.height * toFull)
        let closeUp = try PhotoFrames.closeUpFrame(from: full, faceInImage: faceInFull, sequence: sequence)
        let processed = try await pipeline.processFrame(closeUp, templates: [], gate: gate)
        guard let face = processed.first else {
            return PhotoEnrollmentResult(label: label, outcome: .rejected(reason: "No face found in the close-up."))
        }
        switch face.outcome {
        case .matched(let assessment, let embedding, _):
            return PhotoEnrollmentResult(label: label, outcome: .accepted(embedding: embedding, quality: assessment.quality))
        case .rejected(let assessment):
            return PhotoEnrollmentResult(label: label, outcome: .rejected(reason: Self.describe(assessment)))
        case .noLandmarks:
            return PhotoEnrollmentResult(label: label, outcome: .rejected(reason: "Face too small or unclear to align."))
        case .alignmentFailed:
            return PhotoEnrollmentResult(label: label, outcome: .rejected(reason: "Face could not be aligned."))
        }
    }

    /// A short, plain reason for a failed quality gate.
    public static func describe(_ assessment: QualityAssessment) -> String {
        let q = assessment.quality
        let parts = assessment.failures.map { failure -> String in
            switch failure {
            case .lowCaptureQuality: String(format: "low image quality (%.2f)", q.captureQuality)
            case .faceTooSmall: String(format: "face too small (%.0f px)", q.faceWidthPx)
            case .yawTooLarge: String(format: "head turned %.0f°", abs(q.yawDegrees))
            case .rollTooLarge: String(format: "head tilted %.0f°", abs(q.rollDegrees))
            case .tooBlurry: "too blurry"
            }
        }
        guard let first = parts.first else { return "Rejected." }
        let joined = ([first.prefix(1).uppercased() + first.dropFirst()] + parts.dropFirst()).joined(separator: ", ")
        return joined + "."
    }

    static func describe(_ error: Error) -> String {
        (error as? CustomStringConvertible)?.description ?? error.localizedDescription
    }
}
