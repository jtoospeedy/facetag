import FacePipelineKit
import FaceTagCore
import Foundation
import Testing

/// Matching rules on hand-built vectors (Phase 0 answers 19 and 20).
@Suite("CosineMatcher")
struct CosineMatcherTests {
    let maya = Identity(displayName: "Maya")
    let leo = Identity(displayName: "Leo")
    let matcher = CosineMatcher()

    /// A unit vector in 3-D whose cosine with `axis(0)` is `cosine`.
    func vector(cosineWithX cosine: Float, towards axis: Int = 1) throws -> FaceEmbedding {
        var raw: [Float] = [cosine, 0, 0]
        raw[axis] = (1 - cosine * cosine).squareRoot()
        return try #require(FaceEmbedding(normalizing: raw))
    }

    var query: FaceEmbedding { FaceEmbedding(normalizing: [1, 0, 0])! }

    @Test func exactMatchIsKnown() throws {
        let result = try matcher.match(query, against: [IdentityTemplate(identity: maya, embeddings: [query])])
        #expect(result.identity == maya)
        if case .known(_, let similarity) = result { #expect(abs(similarity - 1) < 1e-5) }
        #expect(result.glassesLabel == "Maya 1.00")
    }

    @Test func justAboveThresholdIsKnownJustBelowIsUnknown() throws {
        let above = try matcher.match(query, against: [IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.61)])])
        #expect(above.identity == maya)
        let below = try matcher.match(query, against: [IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.59)])])
        #expect(below.identity == nil)
        guard case .unknown(let best) = below else { Issue.record("expected unknown"); return }
        #expect(abs((best ?? 0) - 0.59) < 1e-4)
        #expect(below.glassesLabel == RecognitionConstants.unknownLabel)
    }

    @Test func bestEmbeddingPerPersonWins() throws {
        let template = IdentityTemplate(identity: maya, embeddings: [
            try vector(cosineWithX: 0.2), try vector(cosineWithX: 0.75), try vector(cosineWithX: 0.4),
        ])
        let result = try matcher.match(query, against: [template])
        guard case .known(let identity, let similarity) = result else { Issue.record("expected known"); return }
        #expect(identity == maya)
        #expect(abs(similarity - 0.75) < 1e-4)
    }

    @Test func runnerUpWithinMarginIsUnknown() throws {
        // 0.80 vs 0.75: both above threshold, but only 0.05 apart (< 0.08).
        let result = try matcher.match(query, against: [
            IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.80)]),
            IdentityTemplate(identity: leo, embeddings: [vector(cosineWithX: 0.75, towards: 2)]),
        ])
        guard case .unknown(let best) = result else { Issue.record("expected unknown"); return }
        #expect(abs((best ?? 0) - 0.80) < 1e-4)
    }

    @Test func runnerUpOutsideMarginIsKnown() throws {
        // 0.85 vs 0.70: 0.15 apart.
        let result = try matcher.match(query, against: [
            IdentityTemplate(identity: leo, embeddings: [vector(cosineWithX: 0.70, towards: 2)]),
            IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.85)]),
        ])
        #expect(result.identity == maya)
    }

    @Test func runnerUpBelowThresholdStillCountsForMargin() throws {
        // 0.65 vs 0.59: the runner-up fails the threshold but is within 0.08, so unknown.
        let result = try matcher.match(query, against: [
            IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.65)]),
            IdentityTemplate(identity: leo, embeddings: [vector(cosineWithX: 0.59, towards: 2)]),
        ])
        #expect(result.identity == nil)
    }

    @Test func singleIdentityHasNoMarginRule() throws {
        let result = try matcher.match(query, against: [IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.62)])])
        #expect(result.identity == maya)
    }

    @Test func nobodyEnrolledIsUnknownWithNoScore() throws {
        #expect(try matcher.match(query, against: []) == .unknown(bestSimilarity: nil))
        let empty = IdentityTemplate(identity: maya, embeddings: [])
        #expect(try matcher.match(query, against: [empty]) == .unknown(bestSimilarity: nil))
    }

    @Test func exactTieBetweenTwoPeopleIsUnknown() throws {
        let result = try matcher.match(query, against: [
            IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.9)]),
            IdentityTemplate(identity: leo, embeddings: [vector(cosineWithX: 0.9, towards: 2)]),
        ])
        #expect(result.identity == nil)
    }

    @Test func templatesForTheSamePersonAreMergedNotCompeting() throws {
        // Two templates with the same identity must not trip the margin rule against each other.
        let result = try matcher.match(query, against: [
            IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.80)]),
            IdentityTemplate(identity: maya, embeddings: [vector(cosineWithX: 0.78)]),
        ])
        #expect(result.identity == maya)
    }

    @Test func dimensionMismatchThrows() throws {
        let twoD = try #require(FaceEmbedding(normalizing: [1, 0]))
        #expect(throws: IdentityMatchingError.self) {
            try matcher.match(query, against: [IdentityTemplate(identity: maya, embeddings: [twoD])])
        }
    }

    @Test func thresholdAndMarginAreTunable() throws {
        var lenient = CosineMatcher()
        lenient.threshold = 0.5
        lenient.minimumMargin = 0.01
        let templates = [
            IdentityTemplate(identity: maya, embeddings: [try vector(cosineWithX: 0.55)]),
            IdentityTemplate(identity: leo, embeddings: [try vector(cosineWithX: 0.52, towards: 2)]),
        ]
        #expect(try lenient.match(query, against: templates).identity == maya)
        #expect(try matcher.match(query, against: templates).identity == nil)
    }
}
