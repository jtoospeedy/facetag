import FaceTagCore
import FacePipelineKit
import Testing

@Suite("AdjustableThresholdMatcher")
struct AdjustableThresholdMatcherTests {
    /// A unit vector at `cosine` similarity to `base` (both 512-d).
    private func pair(cosine: Float) -> (FaceEmbedding, FaceEmbedding) {
        var a = [Float](repeating: 0, count: RecognitionConstants.embeddingDimension)
        var b = a
        a[0] = 1
        b[0] = cosine
        b[1] = (1 - cosine * cosine).squareRoot()
        return (FaceEmbedding(normalizing: a)!, FaceEmbedding(normalizing: b)!)
    }

    @Test func defaultsToTheCommittedThreshold() {
        #expect(AdjustableThresholdMatcher().threshold == RecognitionConstants.similarityThreshold)
    }

    @Test func loweringTheThresholdNamesAFaceThatWasUnknown() throws {
        let (enrolled, probe) = pair(cosine: 0.55)
        let riley = IdentityTemplate(identity: Identity(displayName: "Riley"), embeddings: [enrolled])
        let matcher = AdjustableThresholdMatcher()
        #expect(try matcher.match(probe, against: [riley]).identity == nil)
        matcher.setThreshold(0.50)
        #expect(try matcher.match(probe, against: [riley]).identity?.displayName == "Riley")
    }

    @Test func clampsToTheAllowedRange() {
        let matcher = AdjustableThresholdMatcher()
        matcher.setThreshold(0.1)
        #expect(matcher.threshold == AdjustableThresholdMatcher.allowedRange.lowerBound)
        matcher.setThreshold(0.99)
        #expect(matcher.threshold == AdjustableThresholdMatcher.allowedRange.upperBound)
    }

    @Test func keepsTheMarginRule() throws {
        let (a, probe) = pair(cosine: 0.70)
        // A second person at 0.66 to the probe (0.66·probe + an orthogonal axis), only
        // 0.04 behind A, so the 0.08 margin must still reject the match.
        var close = probe.vector.map { $0 * 0.66 }
        close[2] = (1 - 0.66 * 0.66).squareRoot()
        let templates = [IdentityTemplate(identity: Identity(displayName: "A"), embeddings: [a]),
                         IdentityTemplate(identity: Identity(displayName: "B"), embeddings: [FaceEmbedding(normalizing: close)!])]
        let matcher = AdjustableThresholdMatcher(threshold: 0.5)
        #expect(try matcher.match(probe, against: templates).identity == nil)
    }
}
