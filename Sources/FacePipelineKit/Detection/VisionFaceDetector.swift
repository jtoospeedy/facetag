import CoreGraphics
import CoreML
import CoreVideo
import Dispatch
import FaceTagCore
import ImageIO
import LatencyKit
import Vision

/// Vision-based face detector: `VNDetectFaceRectanglesRequest`, then
/// `VNDetectFaceLandmarksRequest` and `VNDetectFaceCaptureQualityRequest` fed with those
/// rectangles, all on one `VNImageRequestHandler` per frame.
///
/// Each detection carries its box and five alignment points in stream pixels (top-left
/// origin), yaw and roll in degrees, the capture-quality score and the face width.
/// `FaceQuality.sharpness` is `FaceQuality.sharpnessNotMeasured` here: it is measured on
/// the aligned crop by `FivePointAligner`.
///
/// The Vision requests are created once and reused. They are not thread-safe, so all
/// Vision work runs on this detector's own serial queue, which is also the pipeline's
/// detection queue.
public final class VisionFaceDetector: FaceDetecting, @unchecked Sendable {
    // @unchecked: the VNRequest objects are only touched on `queue`.

    /// Orientation of stream frames as handed to Vision. DAT frames arrive upright
    /// (portrait, top row first), so `.up`. Re-check on real glasses frames at Gate 3.
    public static let frameOrientation: CGImagePropertyOrientation = .up

    /// Pinned Vision revisions, so results don't shift under an OS update.
    /// All are available on iOS 17 (the deployment floor is 17.2).
    public static let rectanglesRevision = VNDetectFaceRectanglesRequestRevision3
    public static let landmarksRevision = VNDetectFaceLandmarksRequestRevision3
    public static let captureQualityRevision = VNDetectFaceCaptureQualityRequestRevision3

    /// Faces narrower than this (stream px) get a box but no landmarks or capture quality:
    /// they can't pass even the recognition gate, and Vision's landmarks on tiny faces
    /// are noise. Same value as the recognition gate's minimum width.
    public static let landmarkMinFaceWidthPx = QualityGate.recognition.minFaceWidthPx

    private let queue = DispatchQueue(label: "com.jordanlee.facetag.detection", qos: .userInitiated)
    private let latency: LatencyTracker?
    /// This detector's landmark cutoff (stream px). Defaults to `landmarkMinFaceWidthPx`;
    /// the recognition-range tests lower it to measure smaller gates.
    public let minLandmarkFaceWidthPx: Double
    private let rectanglesRequest: VNDetectFaceRectanglesRequest
    private let landmarksRequest: VNDetectFaceLandmarksRequest
    private let qualityRequest: VNDetectFaceCaptureQualityRequest

    /// - Parameters:
    ///   - latency: when given, each `detect` call is recorded as `PipelineStage.detection`.
    ///   - minLandmarkFaceWidthPx: faces narrower than this get a box only.
    public init(latency: LatencyTracker? = nil, minLandmarkFaceWidthPx: Double = VisionFaceDetector.landmarkMinFaceWidthPx) {
        self.latency = latency
        self.minLandmarkFaceWidthPx = minLandmarkFaceWidthPx

        rectanglesRequest = VNDetectFaceRectanglesRequest()
        rectanglesRequest.revision = Self.rectanglesRevision

        landmarksRequest = VNDetectFaceLandmarksRequest()
        landmarksRequest.revision = Self.landmarksRevision
        landmarksRequest.constellation = .constellation76Points

        qualityRequest = VNDetectFaceCaptureQualityRequest()
        qualityRequest.revision = Self.captureQualityRevision

        #if targetEnvironment(simulator)
        // The iOS Simulator has no GPU/Neural Engine inference context for Vision
        // ("Could not create inference context", VNErrorCode 9). Simulator builds run every
        // stage on the CPU; devices keep Vision's default (GPU/ANE).
        // Known limitation: on the iOS 26.5 Simulator the CPU landmark detector returns wrong
        // points that drift further with every call (process-wide). Boxes are usable,
        // landmarks are not. Real-face tests run on "My Mac (Designed for iPad)" or a device.
        for request in [rectanglesRequest, landmarksRequest, qualityRequest] as [VNRequest] {
            Self.useCPU(for: request)
        }
        #endif
    }

    #if targetEnvironment(simulator)
    private static func useCPU(for request: VNRequest) {
        guard let stages = try? request.supportedComputeStageDevices else { return }
        for (stage, devices) in stages {
            let cpu = devices.first { device in
                if case .cpu = device { return true }
                return false
            }
            if let cpu { request.setComputeDevice(cpu, for: stage) }
        }
    }
    #endif

    public func detect(in frame: CameraFrame) async throws -> [FaceDetection] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                let interval = self.latency?.begin(.detection)
                defer { if let interval { self.latency?.end(interval) } }
                do {
                    continuation.resume(returning: try self.detectOnQueue(frame))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func detectOnQueue(_ frame: CameraFrame) throws -> [FaceDetection] {
        dispatchPrecondition(condition: .onQueue(queue))
        let imageSize = frame.size
        let handler = VNImageRequestHandler(cvPixelBuffer: frame.pixelBuffer,
                                            orientation: Self.frameOrientation,
                                            options: [:])

        // Pass 1: rectangles (with yaw/roll). Pass 2 on the same handler: landmarks and
        // capture quality for the rectangles big enough to be recognized.
        landmarksRequest.inputFaceObservations = nil
        qualityRequest.inputFaceObservations = nil
        try handler.perform([rectanglesRequest])
        let rectangles = rectanglesRequest.results ?? []
        guard !rectangles.isEmpty else { return [] }

        let measurable = rectangles.filter {
            Double($0.boundingBox.width * imageSize.width) >= minLandmarkFaceWidthPx
        }
        var landmarkResults: [UUID: VNFaceObservation] = [:]
        var qualityResults: [UUID: VNFaceObservation] = [:]
        if !measurable.isEmpty {
            do {
                (landmarkResults, qualityResults) = try secondPass(on: measurable, handler: handler)
            } catch {
                // One bad face (e.g. Vision failing to rotate a sideways one) must not cost
                // every face in the frame: retry one at a time, keeping what succeeds.
                for face in measurable {
                    guard let (landmarks, quality) = try? secondPass(on: [face], handler: handler) else { continue }
                    landmarkResults.merge(landmarks) { first, _ in first }
                    qualityResults.merge(quality) { first, _ in first }
                }
            }
        }

        return rectangles.map { rectangle in
            let box = FaceBox(rect: VisionGeometry.pixelRect(fromNormalized: rectangle.boundingBox,
                                                              imageSize: imageSize))
            let landmarks = landmarkResults[rectangle.uuid].flatMap {
                Self.fivePoints(from: $0, imageSize: imageSize)
            }
            let captureQuality = qualityResults[rectangle.uuid]?.faceCaptureQuality
            let quality = FaceQuality(
                captureQuality: captureQuality ?? 0,
                faceWidthPx: Double(box.width),
                yawDegrees: VisionGeometry.degrees(rectangle.yaw?.doubleValue ?? 0),
                rollDegrees: VisionGeometry.degrees(rectangle.roll?.doubleValue ?? 0),
                sharpness: FaceQuality.sharpnessNotMeasured
            )
            return FaceDetection(box: box,
                                 landmarks: landmarks,
                                 quality: quality,
                                 frameSequence: frame.sequence,
                                 frameTime: frame.arrivalTime)
        }
    }

    /// Landmarks and capture quality for `faces`, keyed by the rectangle's UUID.
    private func secondPass(on faces: [VNFaceObservation],
                            handler: VNImageRequestHandler) throws -> ([UUID: VNFaceObservation], [UUID: VNFaceObservation]) {
        landmarksRequest.inputFaceObservations = faces
        qualityRequest.inputFaceObservations = faces
        try handler.perform([landmarksRequest, qualityRequest])
        return (Self.keyed(landmarksRequest.results ?? [], inputs: faces),
                Self.keyed(qualityRequest.results ?? [], inputs: faces))
    }

    /// Pass-2 results keyed by the UUID of the rectangle they were computed for. Vision
    /// keeps each input observation's UUID; if it ever doesn't, fall back to position.
    private static func keyed(_ results: [VNFaceObservation], inputs: [VNFaceObservation]) -> [UUID: VNFaceObservation] {
        let inputIDs = Set(inputs.map(\.uuid))
        if results.allSatisfy({ inputIDs.contains($0.uuid) }) {
            return Dictionary(results.map { ($0.uuid, $0) }, uniquingKeysWith: { first, _ in first })
        }
        guard results.count == inputs.count else { return [:] }
        return Dictionary(zip(inputs.map(\.uuid), results), uniquingKeysWith: { first, _ in first })
    }

    private static func fivePoints(from observation: VNFaceObservation, imageSize: CGSize) -> FaceLandmarks5? {
        guard let landmarks = observation.landmarks else { return nil }
        func points(_ region: VNFaceLandmarkRegion2D?) -> [CGPoint] {
            guard let region else { return [] }
            return region.pointsInImage(imageSize: imageSize).map {
                VisionGeometry.pixelPoint(fromVisionImagePoint: $0, imageHeight: imageSize.height)
            }
        }
        let regions = FivePointExtractor.Regions(
            eyeA: points(landmarks.leftEye),
            eyeB: points(landmarks.rightEye),
            pupilA: points(landmarks.leftPupil),
            pupilB: points(landmarks.rightPupil),
            noseCrest: points(landmarks.noseCrest),
            nose: points(landmarks.nose),
            outerLips: points(landmarks.outerLips)
        )
        return FivePointExtractor.fivePoints(from: regions)
    }
}
