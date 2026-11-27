extension FaceQuality {
    /// The `sharpness` value a detection carries before it has been aligned.
    ///
    /// Sharpness is the Laplacian variance of the aligned 112×112 crop, so the detector
    /// can't know it. Zero fails every quality gate, which is the honest default: a face
    /// only passes once its crop has actually been measured (`FivePointAligner` does that).
    public static let sharpnessNotMeasured: Double = 0
}
