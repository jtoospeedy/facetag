import CoreGraphics
import FaceTagCore
import MWDATDisplay
import OverlayKit
import Testing

@Suite("Calibration crosshair target")
struct CalibrationTargetTests {
    let display = CGSize(width: 600, height: 600)
    let targets = [CGPoint(x: 300, y: 300), CGPoint(x: 130, y: 130), CGPoint(x: 470, y: 130),
                   CGPoint(x: 130, y: 470), CGPoint(x: 470, y: 470)]

    @Test func crosshairCentreLandsOnTheRequestedPoint() {
        for point in targets {
            let center = CalibrationTarget.center(for: point, displaySize: display)
            #expect(abs(center.x - point.x) < 1e-9 && abs(center.y - point.y) < 1e-9, "\(point) → \(center)")
        }
    }

    /// The target is placed with the live marker's code path: same frame, same tree shape,
    /// same paddings as IconLabelOverlayStrategy for an equivalent face, so layout errors
    /// in the size estimates hit both identically and calibration absorbs them.
    @Test func placementMatchesTheLiveMarkerExactly() throws {
        for point in targets {
            let target = CalibrationTarget.root(centeredAt: point, displaySize: display)
            let model = OverlayModel(displaySize: display, items: [CalibrationTarget.item(centeredAt: point)],
                                     boxFrameTime: MonotonicTime(nanoseconds: 0))
            let live = try IconLabelOverlayStrategy().makeRoot(for: model).root

            #expect(target.children.count == 1)
            #expect(live.children.count == 1)
            // A single element sits directly in the root column (no row box), with its
            // panel position carried as top and leading padding, the same for both trees.
            let targetElement = try #require(target.children[0] as? FlexBox)
            let liveElement = try #require(live.children[0] as? FlexBox)
            #expect(targetElement.padding?.top == liveElement.padding?.top)
            #expect(targetElement.padding?.leading == liveElement.padding?.leading)
            #expect(targetElement.crossAlignment == liveElement.crossAlignment)

            let icon = try #require(targetElement.children.first as? Icon)
            #expect(icon.name == CalibrationTarget.iconName)
            #expect(targetElement.children.count == 1, "no label, so nothing widens the element")
        }
    }

    @Test func frameIsMarkerSizedAndCentred() {
        let marker = IconLabelLayout.markerSizePx
        let frame = CalibrationTarget.frame(centeredAt: CGPoint(x: 300, y: 300), displaySize: display)
        #expect(frame == CGRect(x: 300 - marker / 2, y: 300 - marker / 2, width: marker, height: marker))
    }

    @Test func pointsNearTheEdgeAreClampedLikeTheLiveMarker() {
        let marker = IconLabelLayout.markerSizePx
        let frame = CalibrationTarget.frame(centeredAt: CGPoint(x: 5, y: 590), displaySize: display)
        #expect(frame.minX == 0)
        #expect(frame.maxY == 600)
        let center = CalibrationTarget.center(for: CGPoint(x: 5, y: 590), displaySize: display)
        #expect(center == CGPoint(x: marker / 2, y: 600 - marker / 2))
    }
}
