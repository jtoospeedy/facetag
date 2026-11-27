import CoreGraphics
import CoreVideo
@testable import FacePipelineKit
import FaceTagCore
import Testing

@Suite("Five-point alignment (synthetic frames)")
struct AlignmentTests {
    static let template = FivePointAligner.arcFaceTemplate

    /// Where the template's points sit in a 720×1280 frame for a face about 280 px wide,
    /// tilted 10°: the inverse of a known crop transform.
    static let frameToCrop = SimilarityTransform(scale: 0.4, rotationRadians: -10 * .pi / 180, tx: -95, ty: -165)
    static var landmarkPositions: [CGPoint] {
        let cropToFrame = frameToCrop.inverse!
        return template.map(cropToFrame.apply)
    }

    static func detection(landmarks: FaceLandmarks5?, captureQuality: Float = 0.8) -> FaceDetection {
        FaceDetection(
            box: FaceBox(x: 250, y: 380, width: 280, height: 320),
            landmarks: landmarks,
            quality: FaceQuality(captureQuality: captureQuality, faceWidthPx: 280, yawDegrees: 3,
                                 rollDegrees: -10, sharpness: FaceQuality.sharpnessNotMeasured),
            frameSequence: 7,
            frameTime: MonotonicTime(nanoseconds: 1_000)
        )
    }

    static func landmarks(_ p: [CGPoint]) -> FaceLandmarks5 {
        FaceLandmarks5(leftEye: p[0], rightEye: p[1], nose: p[2], mouthLeft: p[3], mouthRight: p[4])
    }

    @Test func markersLandOnTemplatePoints() throws {
        let positions = Self.landmarkPositions
        for p in positions {
            #expect(p.x > 0 && p.x < 720 && p.y > 0 && p.y < 1280, "landmark \(p) outside the frame")
        }
        let buffer = try SyntheticImages.makeBGRABuffer(width: 720, height: 1280)
        // Radius 6 in the frame ≈ 2.4 px in the crop: small, but still several pixels to average.
        try SyntheticImages.drawMarkers(at: positions, radius: 6, into: buffer)
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 1)

        let aligned = try FivePointAligner().align(Self.detection(landmarks: Self.landmarks(positions)), in: frame)

        for (index, target) in Self.template.enumerated() {
            let centroid = try #require(SyntheticImages.brightCentroid(in: aligned.pixelBuffer, near: target, radius: 7),
                                        "no marker near template point \(index)")
            let error = hypot(centroid.x - target.x, centroid.y - target.y)
            #expect(error < 1.5, "point \(index): marker at \(centroid), template \(target), error \(error) px")
        }
    }

    @Test func cropMeetsEmbedderContract() throws {
        let buffer = try SyntheticImages.makeBGRABuffer(width: 720, height: 1280)
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 1)
        let aligned = try FivePointAligner().align(Self.detection(landmarks: Self.landmarks(Self.landmarkPositions)), in: frame)
        let crop = aligned.pixelBuffer
        #expect(CVPixelBufferGetWidth(crop) == 112)
        #expect(CVPixelBufferGetHeight(crop) == 112)
        #expect(CVPixelBufferGetPixelFormatType(crop) == kCVPixelFormatType_32BGRA)
        #expect(CVPixelBufferGetIOSurface(crop) != nil, "crop must be IOSurface-backed for Core ML")
    }

    @Test func outsideFrameIsOpaqueBlack() throws {
        // A face near the top-left corner: part of the crop falls outside the frame.
        let shifted = Self.landmarkPositions.map { CGPoint(x: $0.x - 280, y: $0.y - 470) }
        let buffer = try SyntheticImages.makeBGRABuffer(width: 720, height: 1280)
        try SyntheticImages.draw(into: buffer) { context in
            context.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 720, height: 1280))
        }
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 1)
        let aligned = try FivePointAligner().align(Self.detection(landmarks: Self.landmarks(shifted)), in: frame)
        let corner = SyntheticImages.pixel(aligned.pixelBuffer, x: 1, y: 1)
        #expect(corner.r == 0 && corner.g == 0 && corner.b == 0)
        #expect(corner.a == 255)
        let middle = SyntheticImages.pixel(aligned.pixelBuffer, x: 100, y: 100)
        #expect(middle.a == 255)
        #expect(middle.g > 100, "in-frame pixels keep the frame's grey")
    }

    @Test func valuesPassThroughWithoutColourManagement() throws {
        let buffer = try SyntheticImages.makeBGRABuffer(width: 720, height: 1280)
        try SyntheticImages.draw(into: buffer) { context in
            context.setFillColor(CGColor(red: 200.0 / 255, green: 100.0 / 255, blue: 50.0 / 255, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 720, height: 1280))
        }
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 1)
        let source = SyntheticImages.pixel(buffer, x: 360, y: 640)
        let aligned = try FivePointAligner().align(Self.detection(landmarks: Self.landmarks(Self.landmarkPositions)), in: frame)
        let out = SyntheticImages.pixel(aligned.pixelBuffer, x: 56, y: 56)
        #expect(abs(Int(out.r) - Int(source.r)) <= 1)
        #expect(abs(Int(out.g) - Int(source.g)) <= 1)
        #expect(abs(Int(out.b) - Int(source.b)) <= 1)
    }

    @Test func alignmentFillsInSharpnessAndKeepsTheRest() throws {
        let buffer = try SyntheticImages.makeBGRABuffer(width: 720, height: 1280)
        try SyntheticImages.drawMarkers(at: Self.landmarkPositions, radius: 6, into: buffer)
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 1)
        let detection = Self.detection(landmarks: Self.landmarks(Self.landmarkPositions))
        let aligned = try FivePointAligner().align(detection, in: frame)
        let quality = try #require(aligned.detection.quality)
        #expect(quality.sharpness > FaceQuality.sharpnessNotMeasured)
        #expect(quality.captureQuality == detection.quality?.captureQuality)
        #expect(aligned.detection.box == detection.box)
        #expect(aligned.detection.frameSequence == 7)
    }

    @Test func missingLandmarksThrow() throws {
        let buffer = try SyntheticImages.makeBGRABuffer(width: 64, height: 64)
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 1)
        #expect(throws: AlignmentError.missingLandmarks) {
            try FivePointAligner().align(Self.detection(landmarks: nil), in: frame)
        }
    }

    @Test func degenerateLandmarksThrow() throws {
        let buffer = try SyntheticImages.makeBGRABuffer(width: 64, height: 64)
        let frame = CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 1)
        let p = CGPoint(x: 30, y: 30)
        #expect(throws: AlignmentError.degenerateLandmarks) {
            try FivePointAligner().align(Self.detection(landmarks: FaceLandmarks5(leftEye: p, rightEye: p, nose: p,
                                                                                   mouthLeft: p, mouthRight: p)),
                                         in: frame)
        }
    }

    @Test func coreImageTransformAgreesWithTopLeftTransform() {
        // A stream point p (top-left) must land, in Core Image space, at the CI
        // position of toCrop(p) inside the crop.
        let toCrop = Self.frameToCrop
        let ci = FivePointAligner.coreImageTransform(toCrop, frameHeight: 1280, cropSize: 112)
        let p = CGPoint(x: 333, y: 444)
        let ciIn = CGPoint(x: p.x, y: 1280 - p.y)
        let ciOut = ciIn.applying(ci)
        let expected = toCrop.apply(p)
        #expect(abs(ciOut.x - expected.x) < 1e-9)
        #expect(abs(ciOut.y - (112 - expected.y)) < 1e-9)
    }
}
