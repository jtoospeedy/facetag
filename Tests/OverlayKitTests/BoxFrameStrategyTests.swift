import CoreGraphics
import FaceTagCore
import MWDATDisplay
import OverlayKit
import Testing

@Suite("Box-frame overlay strategy")
struct BoxFrameStrategyTests {
    let display = CGSize(width: 600, height: 600)
    /// Draws the box at the full face size, so geometry checks can use the face rect.
    let full: BoxFrameOverlayStrategy = {
        let appearance = OverlayAppearance()
        appearance.update { $0.boxScale = 1; $0.maxBoxSidePx = 10_000 }
        return BoxFrameOverlayStrategy(appearance: appearance)
    }()

    private func model(_ items: [OverlayItem]) -> OverlayModel {
        OverlayModel(displaySize: display, items: items, boxFrameTime: MonotonicTime(nanoseconds: 0))
    }

    private func face(_ id: UInt64, _ rect: CGRect, _ label: String?) -> OverlayItem {
        OverlayItem(id: id, placement: .onDisplay(rect), label: label, labelFrameTime: nil)
    }

    /// The (width, height) a padding-sized empty bar occupies.
    private func size(of box: FlexBox) -> CGSize {
        let p = box.padding
        return CGSize(width: (p?.leading ?? 0) + (p?.trailing ?? 0), height: (p?.top ?? 0) + (p?.bottom ?? 0))
    }

    @Test func oneFaceIsAHollowBoxAtItsPositionWithTheLabelBelow() throws {
        let rect = CGRect(x: 200, y: 150, width: 120, height: 140)
        let root = try full.makeRoot(for: model([face(1, rect, "Jordan 0.61")])).root
        #expect(root.children.count == 1)
        let element = try #require(root.children[0] as? FlexBox)
        #expect(element.padding?.top == 150)
        #expect(element.padding?.leading == 200)

        // top bar, middle row, bottom bar, label
        #expect(element.children.count == 4)
        let top = try #require(element.children[0] as? FlexBox)
        let middle = try #require(element.children[1] as? FlexBox)
        let bottom = try #require(element.children[2] as? FlexBox)
        let t = BoxFrameLayout.lineWidthPx
        #expect(size(of: top) == CGSize(width: 120, height: t))
        #expect(size(of: bottom) == CGSize(width: 120, height: t))
        #expect(top.background == .card && bottom.background == .card)

        #expect(middle.direction == .row)
        #expect(middle.children.count == 3)
        let left = try #require(middle.children[0] as? FlexBox)
        let hollow = try #require(middle.children[1] as? FlexBox)
        let right = try #require(middle.children[2] as? FlexBox)
        #expect(size(of: left) == CGSize(width: t, height: 140 - 2 * t))
        #expect(size(of: right) == CGSize(width: t, height: 140 - 2 * t))
        #expect(size(of: hollow) == CGSize(width: 120 - 2 * t, height: 140 - 2 * t))
        #expect(left.background == .card && right.background == .card)
        #expect(hollow.background != .card, "the middle must stay see-through")

        let labelBox = try #require(element.children[3] as? FlexBox)
        #expect(labelBox.children.first is MWDATDisplay.Text)
    }

    @Test func tinyFacesStillGetAVisibleBox() throws {
        let rect = CGRect(x: 300, y: 300, width: 10, height: 12)
        let root = try full.makeRoot(for: model([face(1, rect, nil)])).root
        let element = try #require(root.children[0] as? FlexBox)
        let top = try #require(element.children[0] as? FlexBox)
        #expect(size(of: top).width == BoxFrameLayout.minimumSidePx)
    }

    @Test func offDisplayFacesKeepTheCaretAndLabel() throws {
        let item = OverlayItem(id: 2, placement: .offDisplay(.left, anchor: CGPoint(x: 30, y: 300)),
                               label: "Sam 0.64", labelFrameTime: nil)
        let root = try full.makeRoot(for: model([item])).root
        let element = try #require(root.children[0] as? FlexBox)
        #expect(element.children.contains { $0 is Icon })
    }

    @Test func threeFacesStayASmallTree() throws {
        let items = [face(1, CGRect(x: 20, y: 40, width: 100, height: 120), "A 0.70"),
                     face(2, CGRect(x: 250, y: 60, width: 90, height: 110), "?"),
                     face(3, CGRect(x: 420, y: 300, width: 120, height: 140), "B 0.62")]
        let root = try full.makeRoot(for: model(items)).root
        let nodes = IconLabelOverlayStrategy.nodeCount(root)
        #expect(nodes < 40, "box-frame tree has \(nodes) nodes")
    }

    @Test func boxFollowsTheBoxSizeSetting() throws {
        let appearance = OverlayAppearance()   // default 60%
        let strategy = BoxFrameOverlayStrategy(appearance: appearance)
        let rect = CGRect(x: 200, y: 150, width: 120, height: 140)
        let root = try strategy.makeRoot(for: model([face(1, rect, nil)])).root
        let element = try #require(root.children[0] as? FlexBox)
        let top = try #require(element.children[0] as? FlexBox)
        #expect(abs(size(of: top).width - 72) < 0.001, "60% of 120 px")
        #expect(abs((element.padding?.leading ?? 0) - (260 - 36)) < 0.001, "centred on the face")
    }

    @Test func treeIsPaddedToTheFullDisplay() throws {
        let rect = CGRect(x: 200, y: 150, width: 120, height: 140)
        let root = try full.makeRoot(for: model([face(1, rect, nil)])).root
        let element = try #require(root.children[0] as? FlexBox)
        let p = element.padding
        #expect((p?.leading ?? 0) + rect.width + (p?.trailing ?? 0) == 600, "row padded to the display width")
        #expect((p?.top ?? 0) + rect.height + (root.padding?.bottom ?? 0) == 600, "root padded to the display height")
    }

    @Test func kindRoundTrips() {
        #expect(OverlayStrategyKind.boxFrame.makeStrategy().kind == .boxFrame)
    }
}
