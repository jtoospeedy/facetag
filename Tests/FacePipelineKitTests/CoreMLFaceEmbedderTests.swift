import CoreML
import CoreVideo
import FacePipelineKit
import FaceTagCore
import Foundation
import LatencyKit
import Testing

/// The embedder on synthetic buffers. Real faces are covered by the lead's Gate 2
/// integration test.
@Suite("CoreMLFaceEmbedder")
struct CoreMLFaceEmbedderTests {
    let embedder = CoreMLFaceEmbedder()

    @Test func modelIsBundledAndLoads() throws {
        #expect(CoreMLFaceEmbedder.bundledModelURL != nil)
        try embedder.prepare()
    }

    @Test func modelDescribesTheContractInputAndOutput() throws {
        let url = try #require(CoreMLFaceEmbedder.bundledModelURL)
        let description = try MLModel(contentsOf: url).modelDescription
        let input = try #require(description.inputDescriptionsByName[CoreMLFaceEmbedder.inputName])
        let constraint = try #require(input.imageConstraint)
        #expect(constraint.pixelsWide == 112)
        #expect(constraint.pixelsHigh == 112)
        let output = try #require(description.outputDescriptionsByName[CoreMLFaceEmbedder.outputName])
        #expect(output.multiArrayConstraint?.shape.map(\.intValue).reduce(1, *) == 512)
    }

    @Test func producesUnitLength512DimensionalEmbedding() async throws {
        let embedding = try await embedder.embed(EmbedderTestBuffers.aligned(EmbedderTestBuffers.pattern(0)))
        #expect(embedding.dimension == RecognitionConstants.embeddingDimension)
        let norm = embedding.vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
        #expect(abs(norm - 1) < 1e-4)
        let allFinite = embedding.vector.allSatisfy { $0.isFinite }
        #expect(allFinite)
    }

    /// Bundle loading, BGRA → RGB conversion, the model's scale/bias and output decoding
    /// all have to be right for this to match the original ONNX model.
    @Test(arguments: [0, 1])
    func matchesOnnxRuntimeReference(variant: Int) async throws {
        let embedding = try await embedder.embed(EmbedderTestBuffers.aligned(EmbedderTestBuffers.pattern(variant)))
        let reference = try #require(FaceEmbedding(normalizing: variant == 0 ? EmbeddingReference.pattern0 : EmbeddingReference.pattern1))
        let similarity = try #require(embedding.cosineSimilarity(with: reference))
        #expect(similarity >= 0.98, "int8 Core ML vs onnxruntime cosine \(similarity)")
    }

    @Test func swappingRedAndBlueChangesTheEmbedding() async throws {
        let correct = try await embedder.embed(EmbedderTestBuffers.aligned(EmbedderTestBuffers.pattern(0)))
        let swapped = try await embedder.embed(EmbedderTestBuffers.aligned(EmbedderTestBuffers.patternSwappedRB(0)))
        let reference = try #require(FaceEmbedding(normalizing: EmbeddingReference.pattern0))
        let correctScore = try #require(correct.cosineSimilarity(with: reference))
        let swappedScore = try #require(swapped.cosineSimilarity(with: reference))
        #expect(swappedScore < correctScore - 0.05, "correct \(correctScore), swapped \(swappedScore)")
    }

    @Test func isDeterministic() async throws {
        let buffer = try EmbedderTestBuffers.noise(seed: 7)
        let first = try await embedder.embed(EmbedderTestBuffers.aligned(buffer))
        let second = try await embedder.embed(EmbedderTestBuffers.aligned(buffer))
        #expect(try #require(first.cosineSimilarity(with: second)) > 0.9999)
    }

    @Test func clearlyDifferentInputsGiveDifferentEmbeddings() async throws {
        let a = try await embedder.embed(EmbedderTestBuffers.aligned(EmbedderTestBuffers.pattern(0)))
        let b = try await embedder.embed(EmbedderTestBuffers.aligned(EmbedderTestBuffers.noise(seed: 99)))
        let c = try await embedder.embed(EmbedderTestBuffers.aligned(EmbedderTestBuffers.solid(200)))
        #expect(try #require(a.cosineSimilarity(with: b)) < 0.95)
        #expect(try #require(a.cosineSimilarity(with: c)) < 0.95)
        #expect(try #require(b.cosineSimilarity(with: c)) < 0.95)
    }

    @Test func rejectsWrongSizedBuffer() async throws {
        let buffer = try EmbedderTestBuffers.make(width: 100, height: 112) { _, _ in (0, 0, 0) }
        await #expect(throws: FaceEmbedderError.wrongInputSize(width: 100, height: 112)) {
            _ = try await embedder.embed(EmbedderTestBuffers.aligned(buffer))
        }
    }

    @Test func rejectsWrongPixelFormat() async throws {
        let format = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
        let buffer = try EmbedderTestBuffers.make(format: format) { _, _ in (0, 0, 0) }
        await #expect(throws: FaceEmbedderError.wrongPixelFormat(format)) {
            _ = try await embedder.embed(EmbedderTestBuffers.aligned(buffer))
        }
    }

    @Test func concurrentCallsAgree() async throws {
        let buffer = try EmbedderTestBuffers.pattern(1)
        let face = EmbedderTestBuffers.aligned(buffer)
        let embedder = self.embedder
        let results = try await withThrowingTaskGroup(of: FaceEmbedding.self) { group in
            for _ in 0..<8 { group.addTask { try await embedder.embed(face) } }
            return try await group.reduce(into: [FaceEmbedding]()) { $0.append($1) }
        }
        #expect(results.count == 8)
        for result in results {
            #expect(try #require(result.cosineSimilarity(with: results[0])) > 0.9999)
        }
    }

    /// Records the embedding stage when given a tracker. Prints per-call timing, which on
    /// the Simulator runs on the Mac CPU and is NOT representative of the iPhone's ANE.
    @Test func recordsEmbeddingLatency() async throws {
        let latency = LatencyTracker()
        let timed = CoreMLFaceEmbedder(latency: latency)
        try timed.prepare()
        let face = try EmbedderTestBuffers.aligned(EmbedderTestBuffers.pattern(0))
        let runs = 30
        for _ in 0..<runs { _ = try await timed.embed(face) }
        let stats = latency.stats(for: .embedding)
        #expect(stats.totalCount == runs)
        let p50 = try #require(stats.p50Ms)
        let p95 = try #require(stats.p95Ms)
        print("FACETAG-EMBED-TIMING (simulator, not representative): p50 \(String(format: "%.2f", p50)) ms, p95 \(String(format: "%.2f", p95)) ms over \(runs) calls")
    }
}
