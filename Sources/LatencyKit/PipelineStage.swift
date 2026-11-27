/// The measured stages of the FaceTag loop. Each one is an OSSignposter interval with
/// the same name, so Instruments (os_signpost / Points of Interest) shows them directly.
public enum PipelineStage: String, CaseIterable, Sendable, Identifiable {
    /// SDK frame callback → frame handed to the pipeline (conversion + slot hand-off).
    case frameIntake
    /// Vision face rectangles + landmarks + capture quality on one frame.
    case detection
    /// Five-point similarity transform → 112×112 aligned crop.
    case alignment
    /// Core ML embedding of one aligned crop.
    case embedding
    /// Cosine match against the enrolled templates.
    case matching
    /// Building the display tree + `Display.send` round trip.
    case displaySend
    /// Frame arrival on the phone → box sent to the glasses (felt latency, tier 1).
    case endToEndBox
    /// Frame arrival on the phone → name label sent to the glasses (tier 2).
    case endToEndLabel

    public var id: String { rawValue }

    /// Human-readable name for the HUD and reports.
    public var displayName: String {
        switch self {
        case .frameIntake: "Frame intake"
        case .detection: "Detection"
        case .alignment: "Alignment"
        case .embedding: "Embedding"
        case .matching: "Matching"
        case .displaySend: "Display send"
        case .endToEndBox: "End-to-end (box)"
        case .endToEndLabel: "End-to-end (label)"
        }
    }

    /// OSSignposter needs a `StaticString` interval name.
    var signpostName: StaticString {
        switch self {
        case .frameIntake: "FrameIntake"
        case .detection: "Detection"
        case .alignment: "Alignment"
        case .embedding: "Embedding"
        case .matching: "Matching"
        case .displaySend: "DisplaySend"
        case .endToEndBox: "EndToEndBox"
        case .endToEndLabel: "EndToEndLabel"
        }
    }
}
