import FacePipelineKit
import FaceTagCore
import LatencyKit
import Testing

/// Gate 1 only checks that the module links and that unfinished pieces say so honestly.
/// The vision-pipeline and ml-matching subagents replace these with real tests in Gate 2.
@Suite("FacePipelineKit skeleton")
struct FacePipelineKitSkeletonTests {
    @Test func arcFaceTemplateHasFivePoints() {
        #expect(FivePointAligner.arcFaceTemplate.count == 5)
    }

    @Test func matcherDefaultsComeFromConstants() {
        let matcher = CosineMatcher()
        #expect(matcher.threshold == RecognitionConstants.similarityThreshold)
        #expect(matcher.minimumMargin == RecognitionConstants.minimumMargin)
    }

    @Test func pipelineConstructs() {
        let pipeline = FacePipeline(
            detector: VisionFaceDetector(),
            aligner: FivePointAligner(),
            embedder: CoreMLFaceEmbedder(),
            matcher: CosineMatcher(),
            latency: LatencyTracker()
        )
        #expect(pipeline.latency.windowSize == LatencyTracker.defaultWindowSize)
    }
}
