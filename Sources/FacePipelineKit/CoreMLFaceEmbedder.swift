import CoreML
import CoreVideo
import FaceTagCore
import Foundation
import LatencyKit
import os

/// Why an embedding could not be produced.
public enum FaceEmbedderError: Error, Equatable, CustomStringConvertible {
    /// The compiled model is missing from the FacePipelineKit bundle.
    case modelNotFound(resource: String)
    /// Core ML refused to load the model.
    case modelLoadFailed(String)
    /// The aligned crop is not 112×112.
    case wrongInputSize(width: Int, height: Int)
    /// The aligned crop is not `kCVPixelFormatType_32BGRA`.
    case wrongPixelFormat(OSType)
    /// Core ML failed during prediction.
    case predictionFailed(String)
    /// The model output has no `embedding` multi-array, or it is not 1×512 float.
    case unexpectedOutput(String)
    /// The model produced an all-zero or non-finite vector.
    case degenerateEmbedding

    public var description: String {
        switch self {
        case .modelNotFound(let resource): "Face model \(resource).mlmodelc is missing from FacePipelineKit."
        case .modelLoadFailed(let reason): "Face model failed to load: \(reason)"
        case .wrongInputSize(let w, let h):
            "Aligned face must be \(CoreMLFaceEmbedder.inputSide)×\(CoreMLFaceEmbedder.inputSide), got \(w)×\(h)."
        case .wrongPixelFormat(let format): "Aligned face must be 32BGRA, got pixel format \(format)."
        case .predictionFailed(let reason): "Face model prediction failed: \(reason)"
        case .unexpectedOutput(let reason): "Face model output was unexpected: \(reason)"
        case .degenerateEmbedding: "Face model produced an empty embedding."
        }
    }
}

/// Core ML MobileFaceNet (InsightFace `w600k_mbf`, int8 weights) embedder.
///
/// **Input contract** (shared with `FivePointAligner`): `AlignedFace.pixelBuffer` is a
/// 112×112 `kCVPixelFormatType_32BGRA` buffer aligned to the ArcFace five-point template,
/// with plain 0–255 pixel values. The model's image input converts BGRA to RGB and applies
/// InsightFace's `(x − 127.5) / 127.5` itself.
///
/// **Output:** a 512-d `FaceEmbedding`, L2-normalized.
///
/// The model is compiled into the FacePipelineKit framework (`MobileFaceNet.mlmodelc`) and
/// loaded once, lazily on first use or eagerly with `prepare()`. Conversion, provenance and
/// license: `tools/model-conversion/README.md`.
public final class CoreMLFaceEmbedder: FaceEmbedder {
    /// Compiled model resource name inside the FacePipelineKit bundle.
    public static let modelResourceName = "MobileFaceNet"
    /// Image input feature name.
    public static let inputName = "face"
    /// 1×512 float output feature name.
    public static let outputName = "embedding"
    /// Side length of the aligned crop.
    public static let inputSide = RecognitionConstants.alignedCropSize
    /// Required pixel format of the aligned crop.
    public static let inputPixelFormat = kCVPixelFormatType_32BGRA

    private let computeUnits: MLComputeUnits
    private let latency: LatencyTracker?
    private let loaded = OSAllocatedUnfairLock<LoadedModel?>(initialState: nil)

    /// - Parameters:
    ///   - computeUnits: defaults to `.all` (Neural Engine when available).
    ///   - latency: if given, each prediction is recorded as `PipelineStage.embedding`.
    ///     Pass nil when the caller already times that stage, to avoid double counting.
    public init(computeUnits: MLComputeUnits = .all, latency: LatencyTracker? = nil) {
        self.computeUnits = computeUnits
        self.latency = latency
    }

    /// URL of the compiled model in the FacePipelineKit bundle, if present.
    public static var bundledModelURL: URL? {
        Bundle(for: CoreMLFaceEmbedder.self)
            .url(forResource: modelResourceName, withExtension: "mlmodelc")
    }

    /// Loads the model now instead of on the first `embed(_:)`, so the first live frame
    /// doesn't pay the load cost.
    public func prepare() throws(FaceEmbedderError) {
        _ = try model()
    }

    public func embed(_ face: AlignedFace) async throws -> FaceEmbedding {
        try Self.validate(face.pixelBuffer)
        let model = try model()
        let input = try Self.inputFeatures(face.pixelBuffer)
        if let latency {
            return try await latency.measure(.embedding) { try await Self.predict(model, input) }
        }
        return try await Self.predict(model, input)
    }

    // MARK: - Internals

    /// MLModel's async prediction API (iOS 17+) is safe to call concurrently.
    private struct LoadedModel: @unchecked Sendable {
        let model: MLModel
    }

    private func model() throws(FaceEmbedderError) -> LoadedModel {
        let result: Result<LoadedModel, FaceEmbedderError> = loaded.withLock { cached in
            if let cached { return .success(cached) }
            guard let url = Self.bundledModelURL else {
                return .failure(.modelNotFound(resource: Self.modelResourceName))
            }
            let configuration = MLModelConfiguration()
            configuration.computeUnits = computeUnits
            do {
                let model = LoadedModel(model: try MLModel(contentsOf: url, configuration: configuration))
                cached = model
                return .success(model)
            } catch {
                return .failure(.modelLoadFailed(error.localizedDescription))
            }
        }
        return try result.get()
    }

    static func validate(_ buffer: CVPixelBuffer) throws(FaceEmbedderError) {
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        guard width == inputSide, height == inputSide else {
            throw .wrongInputSize(width: width, height: height)
        }
        let format = CVPixelBufferGetPixelFormatType(buffer)
        guard format == inputPixelFormat else { throw .wrongPixelFormat(format) }
    }

    private struct InputFeatures: @unchecked Sendable {
        // Wraps an immutable MLDictionaryFeatureProvider built from one aligned crop.
        let provider: MLDictionaryFeatureProvider
    }

    private static func inputFeatures(_ buffer: CVPixelBuffer) throws(FaceEmbedderError) -> InputFeatures {
        do {
            let provider = try MLDictionaryFeatureProvider(
                dictionary: [inputName: MLFeatureValue(pixelBuffer: buffer)])
            return InputFeatures(provider: provider)
        } catch {
            throw .predictionFailed(error.localizedDescription)
        }
    }

    private static func predict(_ loaded: LoadedModel, _ input: InputFeatures) async throws -> FaceEmbedding {
        let output: any MLFeatureProvider
        do {
            output = try await loaded.model.prediction(from: input.provider, options: MLPredictionOptions())
        } catch {
            throw FaceEmbedderError.predictionFailed(error.localizedDescription)
        }
        guard let array = output.featureValue(for: outputName)?.multiArrayValue else {
            throw FaceEmbedderError.unexpectedOutput("no \(outputName) multi-array")
        }
        let raw = try floats(from: array)
        guard raw.count == RecognitionConstants.embeddingDimension else {
            throw FaceEmbedderError.unexpectedOutput(
                "expected \(RecognitionConstants.embeddingDimension) values, got \(raw.count)")
        }
        guard raw.allSatisfy(\.isFinite), let embedding = FaceEmbedding(normalizing: raw) else {
            throw FaceEmbedderError.degenerateEmbedding
        }
        return embedding
    }

    private static func floats(from array: MLMultiArray) throws(FaceEmbedderError) -> [Float] {
        switch array.dataType {
        case .float32:
            return array.withUnsafeBufferPointer(ofType: Float.self) { Array($0.prefix(array.count)) }
        case .float16:
            return array.withUnsafeBufferPointer(ofType: Float16.self) { $0.prefix(array.count).map(Float.init) }
        default:
            throw .unexpectedOutput("unsupported data type \(array.dataType.rawValue)")
        }
    }
}
