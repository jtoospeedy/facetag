import CoreGraphics
import FaceTagCore
import OverlayKit
import Testing

/// Stream px → display px by `scale` + `offset`; gyro y → display x, gyro x → display y,
/// `pixelsPerRadian` each.
struct FakeMapping: DisplayCoordinateMapping {
    var scale: CGFloat = 0.5
    var offset = CGVector(dx: 0, dy: 0)
    var pixelsPerRadian: CGFloat = 1000
    var motionClockOffsetMs: Double = 0

    var displaySize: CGSize { CGSize(width: 600, height: 600) }

    func displayRect(forStreamRect rect: CGRect) -> CGRect {
        CGRect(x: rect.minX * scale + offset.dx, y: rect.minY * scale + offset.dy,
               width: rect.width * scale, height: rect.height * scale)
    }

    func displayShift(forRotation radians: SIMD3<Float>) -> CGVector {
        CGVector(dx: CGFloat(radians.y) * pixelsPerRadian, dy: CGFloat(radians.x) * pixelsPerRadian)
    }
}

let overlayT0 = MonotonicTime(nanoseconds: 50_000_000_000)

func overlayState(_ faces: [OverlayFace], at time: MonotonicTime = overlayT0) -> OverlayState {
    OverlayState(faces: faces, streamSize: CGSize(width: 720, height: 1280), timestamp: time)
}

@Suite("Overlay model")
struct OverlayModelTests {
    @Test func faceInsideTheDisplayIsMappedToDisplayPixels() {
        let state = overlayState([OverlayFace(id: 1, box: FaceBox(x: 200, y: 300, width: 200, height: 200), label: "Ann 0.72")])
        let model = OverlayModelBuilder.build(state, mapping: FakeMapping())
        #expect(model.items.count == 1)
        #expect(model.items[0].placement == .onDisplay(CGRect(x: 100, y: 150, width: 100, height: 100)))
        #expect(model.items[0].label == "Ann 0.72")
        #expect(model.boxFrameTime == overlayT0)
    }

    @Test func facesOutsideGetAnArrowOnTheNearestEdge() {
        let m = OverlayConstants.edgeMarginPx
        // Display rect centre (650, 300): past the right edge.
        let right = OverlayModelBuilder.placement(for: CGRect(x: 600, y: 250, width: 100, height: 100), in: CGSize(width: 600, height: 600))
        #expect(right == .offDisplay(.right, anchor: CGPoint(x: 600 - m, y: 300)))
        // Centre (300, 700): below.
        let below = OverlayModelBuilder.placement(for: CGRect(x: 250, y: 650, width: 100, height: 100), in: CGSize(width: 600, height: 600))
        #expect(below == .offDisplay(.bottom, anchor: CGPoint(x: 300, y: 600 - m)))
        // Centre (-20, 300): left.
        let left = OverlayModelBuilder.placement(for: CGRect(x: -70, y: 250, width: 100, height: 100), in: CGSize(width: 600, height: 600))
        #expect(left == .offDisplay(.left, anchor: CGPoint(x: m, y: 300)))
        // Centre (610, 900): 10 px right but 300 px below, so the bottom edge, slid to the corner margin.
        let corner = OverlayModelBuilder.placement(for: CGRect(x: 560, y: 850, width: 100, height: 100), in: CGSize(width: 600, height: 600))
        #expect(corner == .offDisplay(.bottom, anchor: CGPoint(x: 600 - m, y: 600 - m)))
    }

    @Test func atMostThreeFacesLargestFirst() {
        let faces = [40, 120, 80, 100].enumerated().map { i, size in
            OverlayFace(id: UInt64(i + 1), box: FaceBox(x: CGFloat(i) * 150, y: 100, width: CGFloat(size), height: CGFloat(size)), label: nil)
        }
        let model = OverlayModelBuilder.build(overlayState(faces), mapping: FakeMapping())
        #expect(model.items.map(\.id) == [2, 4, 3])
    }

    @Test func tierOneFacesHaveNoLabel() {
        let model = OverlayModelBuilder.build(
            overlayState([OverlayFace(id: 7, box: FaceBox(x: 200, y: 300, width: 200, height: 200), label: nil)]),
            mapping: FakeMapping())
        #expect(model.items[0].label == nil)
    }

    @Test func headMotionShiftMovesEveryFace() {
        let state = overlayState([OverlayFace(id: 1, box: FaceBox(x: 200, y: 300, width: 200, height: 200), label: nil)])
        let model = OverlayModelBuilder.build(state, mapping: FakeMapping(), shift: CGVector(dx: -30, dy: 12))
        #expect(model.items[0].placement == .onDisplay(CGRect(x: 70, y: 162, width: 100, height: 100)))
    }

    @Test func looksSameIgnoresSubPixelJitterButNotLabels() {
        let a = OverlayModelBuilder.build(overlayState([OverlayFace(id: 1, box: FaceBox(x: 200, y: 300, width: 200, height: 200), label: nil)]),
                                          mapping: FakeMapping())
        let jitter = OverlayModelBuilder.build(overlayState([OverlayFace(id: 1, box: FaceBox(x: 202, y: 301, width: 200, height: 200), label: nil)]),
                                               mapping: FakeMapping())
        let labelled = OverlayModelBuilder.build(overlayState([OverlayFace(id: 1, box: FaceBox(x: 200, y: 300, width: 200, height: 200), label: "?")]),
                                                 mapping: FakeMapping())
        let moved = OverlayModelBuilder.build(overlayState([OverlayFace(id: 1, box: FaceBox(x: 220, y: 300, width: 200, height: 200), label: nil)]),
                                              mapping: FakeMapping())
        #expect(a.looksSame(as: jitter))
        #expect(!a.looksSame(as: labelled))
        #expect(!a.looksSame(as: moved))
    }

    @Test func strategyKindsMakeTheirStrategies() {
        #expect(OverlayStrategyKind.allCases == [.bitmap, .iconLabel, .boxFrame])
        #expect(OverlayStrategyKind.bitmap.makeStrategy().kind == .bitmap)
        #expect(OverlayStrategyKind.iconLabel.makeStrategy().kind == .iconLabel)
    }
}
