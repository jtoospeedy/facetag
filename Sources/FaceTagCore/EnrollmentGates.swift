import Foundation

extension QualityGate {
    /// Gate for enrolling from still photos the friend chose (Phase 0 answer 24 covered only
    /// live capture). This is the recognition gate's capture-quality, pose and blur rules plus
    /// the enrollment gate's face-size rule.
    ///
    /// Why not `.enrollment`: at Gate 2, its 0.5 capture-quality floor rejected most frontal
    /// fixture close-ups (Jordan 2 of 5, Sam 1 of 3), while those same embeddings recognised
    /// every held-out photo correctly. Vision's capture-quality score is tuned for picking
    /// the best frame of a burst, not for judging one good still. See DECISIONS.md.
    public static let photoImport = QualityGate(
        minCaptureQuality: recognition.minCaptureQuality,
        minFaceWidthPx: enrollment.minFaceWidthPx,
        maxAbsYawDegrees: recognition.maxAbsYawDegrees,
        maxAbsRollDegrees: recognition.maxAbsRollDegrees,
        minSharpness: recognition.minSharpness
    )
}

extension EnrollmentConstants {
    /// Live capture: accepted frames are at least this far apart, so the 5 templates are
    /// not 5 copies of one moment.
    public static let liveCaptureSpacing: TimeInterval = 0.3
    /// Live capture gives up (keeping whatever it has) after this long.
    public static let liveCaptureTimeout: TimeInterval = 30
    /// Photo import: how many photos may be picked at once.
    public static let maxPhotosPerImport = 9
    /// A second face counts as a competing subject when its box area is at least this
    /// fraction of the largest face's. Such photos are rejected, so a bystander can't be
    /// enrolled by mistake.
    public static let competingFaceAreaRatio: CGFloat = 0.5
    /// Close-up crops make the face this fraction of the frame width, as if the friend
    /// stood about 1 m away (the Gate 2 fixture protocol).
    public static let closeUpFaceWidthFraction: CGFloat = 0.35
}
