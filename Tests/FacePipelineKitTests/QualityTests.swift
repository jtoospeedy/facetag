import CoreGraphics
import CoreVideo
@testable import FacePipelineKit
import FaceTagCore
import Testing

@Suite("Laplacian sharpness")
struct LaplacianSharpnessTests {
    @Test func sharpCheckerboardScoresHighBlurredScoresLow() throws {
        let sharp = try SyntheticImages.checkerboard(width: 112, height: 112, cell: 4)
        let blurred = try SyntheticImages.gaussianBlurred(sharp, sigma: 3)
        let sharpScore = LaplacianSharpness.variance(ofBGRA: sharp)
        let blurredScore = LaplacianSharpness.variance(ofBGRA: blurred)
        #expect(sharpScore > 10_000, "sharp checkerboard: \(sharpScore)")
        #expect(blurredScore < sharpScore / 50, "blurred \(blurredScore) vs sharp \(sharpScore)")
        #expect(blurredScore < QualityGate.defaultMinSharpness)
    }

    @Test func uniformImageIsZero() throws {
        let flat = try SyntheticImages.makeBGRABuffer(width: 112, height: 112)
        #expect(LaplacianSharpness.variance(ofBGRA: flat) == 0)
    }

    @Test func matchesHandComputedValue() {
        // 4×3 image; interior pixels are (1,1) and (2,1).
        let gray: [Double] = [0, 0, 0, 0,
                              10, 0, 10, 0,
                              0, 0, 0, 0]
        // (1,1): up 0 + down 0 + left 10 + right 10 − 4·0 = 20.  (2,1): 0 + 0 + 0 + 0 − 4·10 = −40.
        let variance = LaplacianSharpness.variance(ofGray: gray, width: 4, height: 3)
        // mean = (20 − 40)/2 = −10; E[x²] = (400 + 1600)/2 = 1000; var = 1000 − 100 = 900.
        #expect(abs(variance - 900) < 1e-9)
    }

    @Test func wrongFormatOrTooSmallIsZero() throws {
        var yuv: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 16, 16, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange, nil, &yuv)
        #expect(LaplacianSharpness.variance(ofBGRA: try #require(yuv)) == 0)
        let tiny = try SyntheticImages.makeBGRABuffer(width: 2, height: 2)
        #expect(LaplacianSharpness.variance(ofBGRA: tiny) == 0)
    }
}

@Suite("Quality gates")
struct QualityGateTests {
    /// Exactly on every recognition threshold.
    static let onThreshold = FaceQuality(
        captureQuality: QualityGate.recognition.minCaptureQuality,
        faceWidthPx: QualityGate.recognition.minFaceWidthPx,
        yawDegrees: QualityGate.recognition.maxAbsYawDegrees,
        rollDegrees: -QualityGate.recognition.maxAbsRollDegrees,
        sharpness: QualityGate.recognition.minSharpness
    )

    @Test func exactlyOnThresholdPasses() {
        let assessment = FaceQualityScorer.assess(Self.onThreshold, against: .recognition)
        #expect(assessment.passes)
        #expect(Self.onThreshold.passes(.recognition))
    }

    @Test(arguments: QualityFailure.allCases)
    func eachRuleFailsOnItsOwn(_ failure: QualityFailure) {
        var q = Self.onThreshold
        switch failure {
        case .lowCaptureQuality: q.captureQuality -= 0.01
        case .faceTooSmall: q.faceWidthPx -= 1
        case .yawTooLarge: q.yawDegrees = -(QualityGate.recognition.maxAbsYawDegrees + 0.5)
        case .rollTooLarge: q.rollDegrees = QualityGate.recognition.maxAbsRollDegrees + 0.5
        case .tooBlurry: q.sharpness -= 0.01
        }
        let assessment = FaceQualityScorer.assess(q, against: .recognition)
        #expect(assessment.failures == [failure])
        #expect(!assessment.passes)
        #expect(!q.passes(.recognition), "scorer and FaceQuality.passes must agree")
    }

    @Test func enrollmentIsStricterThanRecognition() {
        // On the recognition thresholds, enrollment fails on capture quality and size.
        let assessment = FaceQualityScorer.assess(Self.onThreshold, against: .enrollment)
        #expect(assessment.failures.contains(.lowCaptureQuality))
        #expect(assessment.failures.contains(.faceTooSmall))
        #expect(QualityGate.enrollment.minCaptureQuality > QualityGate.recognition.minCaptureQuality)
        #expect(QualityGate.enrollment.minFaceWidthPx > QualityGate.recognition.minFaceWidthPx)
    }

    @Test func unmeasuredSharpnessFails() {
        var q = Self.onThreshold
        q.sharpness = FaceQuality.sharpnessNotMeasured
        #expect(FaceQualityScorer.assess(q, against: .recognition).failures == [.tooBlurry])
    }

    @Test func alignedFaceWithoutQualityFailsEverything() throws {
        let crop = try SyntheticImages.makeBGRABuffer(width: 112, height: 112)
        let detection = FaceDetection(box: FaceBox(x: 0, y: 0, width: 100, height: 100), landmarks: nil,
                                      quality: nil, frameSequence: 0, frameTime: MonotonicTime(nanoseconds: 0))
        let assessment = FaceQualityScorer.assess(AlignedFace(pixelBuffer: crop, detection: detection), against: .recognition)
        #expect(Set(assessment.failures) == Set(QualityFailure.allCases))
    }
}

@Suite("Private fixture loader")
struct PrivateFixtureLoaderTests {
    /// Top half red, bottom half blue, 900×1600 (9:16): must land upright in a 720×1280 frame.
    @Test func framesAreUprightAndStreamSized() throws {
        let width = 900, height = 1600
        let context = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height / 2))         // CG bottom half
        context.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: height / 2, width: width, height: height / 2)) // CG top half
        let image = try #require(context.makeImage())

        let frame = try PrivateFixtures.frame(from: image)
        #expect(frame.width == 720)
        #expect(frame.height == 1280)
        let top = SyntheticImages.pixel(frame.pixelBuffer, x: 360, y: 10)
        let bottom = SyntheticImages.pixel(frame.pixelBuffer, x: 360, y: 1270)
        #expect(top.r > 200 && top.b < 50, "top row should be red, got \(top)")
        #expect(bottom.b > 200 && bottom.r < 50, "bottom row should be blue, got \(bottom)")
    }

    @Test func wideImagesAreCentreCropped() throws {
        // 2000×1000 landscape: left quarter green, rest grey. Aspect-fill to 720×1280 keeps
        // only the middle 562.5 px of width, so no green survives.
        let context = try #require(CGContext(data: nil, width: 2000, height: 1000, bitsPerComponent: 8,
                                             bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                             bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.setFillColor(CGColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 2000, height: 1000))
        context.setFillColor(CGColor(red: 0, green: 1, blue: 0, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: 500, height: 1000))
        let frame = try PrivateFixtures.frame(from: try #require(context.makeImage()))
        let leftEdge = SyntheticImages.pixel(frame.pixelBuffer, x: 0, y: 640)
        #expect(abs(Int(leftEdge.g) - Int(leftEdge.r)) < 10, "left edge should be grey, got \(leftEdge)")
    }
}
