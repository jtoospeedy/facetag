import FaceTagCore

/// One reason a face failed a quality gate.
public enum QualityFailure: String, Sendable, CaseIterable, Equatable {
    case lowCaptureQuality
    case faceTooSmall
    case yawTooLarge
    case rollTooLarge
    case tooBlurry
}

/// A face's quality measured against one gate, with every reason it failed.
public struct QualityAssessment: Sendable, Equatable {
    public let quality: FaceQuality
    public let gate: QualityGate
    /// Empty when the face passes.
    public let failures: [QualityFailure]

    public var passes: Bool { failures.isEmpty }
}

/// Scores faces against `QualityGate.enrollment` and `QualityGate.recognition`.
///
/// Uses exactly the rules of `FaceQuality.passes(_:)`, and also says which rule failed,
/// so the enrollment UI can tell a friend to turn towards the camera or hold still.
/// Sharpness is only meaningful after alignment (`FaceQuality.sharpnessNotMeasured`
/// fails the blur rule), so assess `AlignedFace.detection.quality`, not the raw detection.
public enum FaceQualityScorer {
    public static func assess(_ quality: FaceQuality, against gate: QualityGate) -> QualityAssessment {
        var failures: [QualityFailure] = []
        if quality.captureQuality < gate.minCaptureQuality { failures.append(.lowCaptureQuality) }
        if quality.faceWidthPx < gate.minFaceWidthPx { failures.append(.faceTooSmall) }
        if abs(quality.yawDegrees) > gate.maxAbsYawDegrees { failures.append(.yawTooLarge) }
        if abs(quality.rollDegrees) > gate.maxAbsRollDegrees { failures.append(.rollTooLarge) }
        if quality.sharpness < gate.minSharpness { failures.append(.tooBlurry) }
        return QualityAssessment(quality: quality, gate: gate, failures: failures)
    }

    /// Assessment of an aligned face (whose quality includes the measured sharpness).
    /// A face with no quality at all fails every rule.
    public static func assess(_ face: AlignedFace, against gate: QualityGate) -> QualityAssessment {
        guard let quality = face.detection.quality else {
            let empty = FaceQuality(captureQuality: 0, faceWidthPx: 0, yawDegrees: .infinity,
                                    rollDegrees: .infinity, sharpness: FaceQuality.sharpnessNotMeasured)
            return QualityAssessment(quality: empty, gate: gate, failures: QualityFailure.allCases)
        }
        return assess(quality, against: gate)
    }
}
