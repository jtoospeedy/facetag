import CoreGraphics
@testable import FacePipelineKit
import FaceTagCore
import Testing

@Suite("Similarity transform (Umeyama)")
struct SimilarityTransformTests {
    static let template = FivePointAligner.arcFaceTemplate

    @Test func recoversKnownRotationScaleTranslation() throws {
        let truth = SimilarityTransform(scale: 0.37, rotationRadians: 17 * .pi / 180, tx: 12.5, ty: -5.25)
        let source = [CGPoint(x: 300, y: 500), CGPoint(x: 420, y: 498), CGPoint(x: 362, y: 570),
                      CGPoint(x: 310, y: 640), CGPoint(x: 410, y: 642)]
        let destination = source.map(truth.apply)
        let estimated = try #require(SimilarityTransform.estimate(from: source, to: destination))
        #expect(abs(estimated.scale - 0.37) < 1e-9)
        #expect(abs(estimated.rotationRadians - 17 * .pi / 180) < 1e-9)
        #expect(abs(estimated.tx - 12.5) < 1e-7)
        #expect(abs(estimated.ty - -5.25) < 1e-7)
        #expect(estimated.rmsError(from: source, to: destination) < 1e-9)
    }

    @Test func templateMapsToItself() throws {
        let estimated = try #require(SimilarityTransform.estimate(from: Self.template, to: Self.template))
        #expect(abs(estimated.a - 1) < 1e-12)
        #expect(abs(estimated.b) < 1e-12)
        #expect(abs(estimated.tx) < 1e-9)
        #expect(abs(estimated.ty) < 1e-9)
    }

    @Test func leastSquaresWithNoiseStaysClose() throws {
        let truth = SimilarityTransform(scale: 0.4, rotationRadians: -0.2, tx: -90, ty: -160)
        let source = [CGPoint(x: 300, y: 500), CGPoint(x: 420, y: 498), CGPoint(x: 362, y: 570),
                      CGPoint(x: 310, y: 640), CGPoint(x: 410, y: 642)]
        let noise: [CGPoint] = [CGPoint(x: 0.5, y: -0.3), CGPoint(x: -0.4, y: 0.2), CGPoint(x: 0.1, y: 0.6),
                                CGPoint(x: -0.2, y: -0.5), CGPoint(x: 0.3, y: 0.1)]
        let destination = zip(source.map(truth.apply), noise).map { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        let estimated = try #require(SimilarityTransform.estimate(from: source, to: destination))
        #expect(abs(estimated.scale - 0.4) < 0.01)
        #expect(abs(estimated.rotationRadians - -0.2) < 0.01)
        #expect(estimated.rmsError(from: source, to: destination) < 0.6)
    }

    @Test func inverseUndoesTransform() throws {
        let t = SimilarityTransform(scale: 2.5, rotationRadians: 0.7, tx: 40, ty: -12)
        let inverse = try #require(t.inverse)
        let p = CGPoint(x: 13.25, y: -7.5)
        let roundTrip = inverse.apply(t.apply(p))
        #expect(abs(roundTrip.x - p.x) < 1e-9)
        #expect(abs(roundTrip.y - p.y) < 1e-9)
    }

    @Test func affineMatchesApply() {
        let t = SimilarityTransform(scale: 1.3, rotationRadians: -0.4, tx: 5, ty: 9)
        let p = CGPoint(x: 21, y: 34)
        let viaAffine = p.applying(t.affine)
        let direct = t.apply(p)
        #expect(abs(viaAffine.x - direct.x) < 1e-9)
        #expect(abs(viaAffine.y - direct.y) < 1e-9)
    }

    @Test func degenerateInputGivesNil() {
        let same = Array(repeating: CGPoint(x: 10, y: 10), count: 5)
        #expect(SimilarityTransform.estimate(from: same, to: Self.template) == nil)
        #expect(SimilarityTransform.estimate(from: [CGPoint(x: 1, y: 1)], to: [CGPoint(x: 2, y: 2)]) == nil)
        #expect(SimilarityTransform.estimate(from: Self.template, to: Array(Self.template.prefix(4))) == nil)
    }
}

@Suite("Vision ↔ stream pixel coordinates")
struct VisionGeometryTests {
    static let streamSize = CGSize(width: 720, height: 1280)

    @Test func normalizedRectFlipsToTopLeft() {
        let rect = VisionGeometry.pixelRect(fromNormalized: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
                                            imageSize: Self.streamSize)
        #expect(abs(rect.minX - 72) < 1e-9)
        #expect(abs(rect.minY - 512) < 1e-9)   // 1280 − (0.2 + 0.4)·1280
        #expect(abs(rect.width - 216) < 1e-9)
        #expect(abs(rect.height - 512) < 1e-9)
    }

    @Test func fullFrameRectIsWholeImage() {
        let rect = VisionGeometry.pixelRect(fromNormalized: CGRect(x: 0, y: 0, width: 1, height: 1),
                                            imageSize: Self.streamSize)
        #expect(rect == CGRect(origin: .zero, size: Self.streamSize))
    }

    @Test func pointsFlipToTopLeft() {
        let fromNormalized = VisionGeometry.pixelPoint(fromNormalized: CGPoint(x: 0.25, y: 0.75), imageSize: Self.streamSize)
        #expect(fromNormalized == CGPoint(x: 180, y: 320))
        let fromImage = VisionGeometry.pixelPoint(fromVisionImagePoint: CGPoint(x: 100, y: 1000), imageHeight: 1280)
        #expect(fromImage == CGPoint(x: 100, y: 280))
    }

    @Test func degreesFromRadians() {
        #expect(abs(VisionGeometry.degrees(.pi / 2) - 90) < 1e-12)
        #expect(abs(VisionGeometry.degrees(-.pi / 6) - -30) < 1e-12)
    }
}

@Suite("Five-point extraction")
struct FivePointExtractorTests {
    /// A face in stream pixels: eyes at y 500, nose crest down to y 570, mouth at y 640.
    static func regions(swapEyes: Bool, withPupils: Bool) -> FivePointExtractor.Regions {
        let eyeOnLeft = [CGPoint(x: 290, y: 500), CGPoint(x: 310, y: 495), CGPoint(x: 330, y: 500), CGPoint(x: 310, y: 505)]
        let eyeOnRight = [CGPoint(x: 410, y: 500), CGPoint(x: 430, y: 495), CGPoint(x: 450, y: 500), CGPoint(x: 430, y: 505)]
        return FivePointExtractor.Regions(
            eyeA: swapEyes ? eyeOnRight : eyeOnLeft,
            eyeB: swapEyes ? eyeOnLeft : eyeOnRight,
            pupilA: withPupils ? [swapEyes ? CGPoint(x: 431, y: 501) : CGPoint(x: 309, y: 501)] : [],
            pupilB: withPupils ? [swapEyes ? CGPoint(x: 309, y: 501) : CGPoint(x: 431, y: 501)] : [],
            noseCrest: [CGPoint(x: 370, y: 510), CGPoint(x: 371, y: 540), CGPoint(x: 370, y: 570)],
            nose: [CGPoint(x: 350, y: 575), CGPoint(x: 370, y: 585), CGPoint(x: 390, y: 575)],
            outerLips: [CGPoint(x: 330, y: 640), CGPoint(x: 370, y: 630), CGPoint(x: 410, y: 641), CGPoint(x: 370, y: 655)]
        )
    }

    @Test(arguments: [false, true])
    func ordersByImagePositionNotVisionName(swapEyes: Bool) throws {
        let points = try #require(FivePointExtractor.fivePoints(from: Self.regions(swapEyes: swapEyes, withPupils: false)))
        #expect(points.leftEye == CGPoint(x: 310, y: 500))
        #expect(points.rightEye == CGPoint(x: 430, y: 500))
        #expect(points.leftEye.x < points.rightEye.x)
        #expect(points.mouthLeft == CGPoint(x: 330, y: 640))
        #expect(points.mouthRight == CGPoint(x: 410, y: 641))
    }

    @Test func prefersPupilsOverEyeContourMean() throws {
        let points = try #require(FivePointExtractor.fivePoints(from: Self.regions(swapEyes: true, withPupils: true)))
        #expect(points.leftEye == CGPoint(x: 309, y: 501))
        #expect(points.rightEye == CGPoint(x: 431, y: 501))
    }

    @Test func noseTipIsBottomOfCrest() throws {
        let points = try #require(FivePointExtractor.fivePoints(from: Self.regions(swapEyes: false, withPupils: false)))
        #expect(points.nose == CGPoint(x: 370, y: 570))
    }

    @Test func noseFallsBackToOutlineWithoutCrest() throws {
        var regions = Self.regions(swapEyes: false, withPupils: false)
        regions.noseCrest = []
        let points = try #require(FivePointExtractor.fivePoints(from: regions))
        #expect(points.nose == CGPoint(x: 370, y: 585))
    }

    @Test func missingRegionGivesNil() {
        var noEye = Self.regions(swapEyes: false, withPupils: false)
        noEye.eyeB = []
        #expect(FivePointExtractor.fivePoints(from: noEye) == nil)
        var noLips = Self.regions(swapEyes: false, withPupils: false)
        noLips.outerLips = []
        #expect(FivePointExtractor.fivePoints(from: noLips) == nil)
        var noNose = Self.regions(swapEyes: false, withPupils: false)
        noNose.noseCrest = []
        noNose.nose = []
        #expect(FivePointExtractor.fivePoints(from: noNose) == nil)
    }
}
