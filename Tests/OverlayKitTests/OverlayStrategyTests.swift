import CoreGraphics
import FaceTagCore
import MWDATDisplay
import OverlayKit
import Testing
import UIKit

private func model(_ items: [OverlayItem]) -> OverlayModel {
    OverlayModel(displaySize: CGSize(width: 600, height: 600), items: items, boxFrameTime: overlayT0)
}

private func onDisplay(_ id: UInt64, _ rect: CGRect, _ label: String?) -> OverlayItem {
    OverlayItem(id: id, placement: .onDisplay(rect), label: label, labelFrameTime: nil)
}

/// Gray value 0…255 at (x, y), reading the image through an 8-bit RGBA context.
private func gray(_ image: UIImage, x: Int, y: Int) -> Int {
    guard let cg = image.cgImage else { return -1 }
    var pixel = [UInt8](repeating: 0, count: 4)
    let space = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4, space: space,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return -1 }
    ctx.draw(cg, in: CGRect(x: -x, y: y - cg.height + 1, width: cg.width, height: cg.height))
    // Brightest channel: the overlay is drawn green (2026-11-26), not white.
    return max(Int(pixel[0]), Int(pixel[1]), Int(pixel[2]))
}

/// Box drawn at the full face size, so pixel checks can use the face rect.
private let fullFaceBox: OverlayAppearance = {
    let appearance = OverlayAppearance()
    appearance.update { $0.boxScale = 1; $0.maxBoxSidePx = 10_000 }
    return appearance
}()

/// Full-resolution renderer, so pixel checks can use display coordinates.
private let fullSize: BitmapOverlayStrategy = {
    var style = BitmapOverlayStrategy.Style()
    style.renderScale = 1
    return BitmapOverlayStrategy(style: style, appearance: fullFaceBox)
}()

@Suite("Strategy A: bitmap")
struct BitmapStrategyTests {
    @Test func imageIsHalfDisplaySizeByDefault() {
        let image = BitmapOverlayStrategy(appearance: fullFaceBox)
            .image(for: model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), "Ann 0.72")]))
        // Rendered at the default renderScale (0.5); `.fill` scales it up on the glasses.
        #expect(image.size == CGSize(width: 300, height: 300))
        #expect(image.scale == 1)
        #expect(image.cgImage?.width == 300)
        // The same box at half scale: left edge at x 51, inside at 100.
        #expect(gray(image, x: 51, y: 100) > 150, "left edge of the box is bright at half scale")
        #expect(gray(image, x: 100, y: 100) < 10, "inside stays black at half scale")
    }

    @Test func fullScaleImageIsDisplaySized() {
        let image = fullSize.image(for: model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), "Ann 0.72")]))
        #expect(image.size == CGSize(width: 600, height: 600))
        #expect(image.cgImage?.width == 600)
    }

    @Test func defaultBoxIsSmallerThanTheFace() {
        let appearance = OverlayAppearance()   // default 60% of the face, max 220 px
        let image = BitmapOverlayStrategy(style: { var s = BitmapOverlayStrategy.Style(); s.renderScale = 1; return s }(),
                                          appearance: appearance)
            .image(for: model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), nil)]))
        #expect(gray(image, x: 102, y: 200) < 10, "nothing at the face edge")
        #expect(gray(image, x: 142, y: 200) > 200, "box edge at 60%: x = 200 - 60 + 2")
    }

    @Test func boxesAreHollowOnBlack() {
        let image = fullSize.image(for: model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), "Ann 0.72")]))
        #expect(gray(image, x: 102, y: 200) > 200, "left edge of the box is bright")
        #expect(gray(image, x: 200, y: 200) < 10, "inside of the box is black (transparent on the glasses)")
        #expect(gray(image, x: 500, y: 500) < 10, "background is black")
    }

    @Test func offDisplayFacesGetACaret() {
        let item = OverlayItem(id: 1, placement: .offDisplay(.right, anchor: CGPoint(x: 576, y: 300)), label: "Ann 0.72", labelFrameTime: nil)
        let image = fullSize.image(for: model([item]))
        #expect(gray(image, x: 580, y: 300) > 200, "caret drawn at the anchor")
    }

    @Test func rootIsOneImageAndPayloadIsReported() throws {
        let one = try BitmapOverlayStrategy().makeRoot(for: model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), "Ann 0.72")]))
        #expect(one.root.children.count == 1)
        let image = try #require(one.root.children.first as? MWDATDisplay.Image)
        #expect(image.sizePreset == .fill)
        let onePNG = try #require(one.image?.pngData()?.count)

        let three = try BitmapOverlayStrategy().makeRoot(for: model([
            onDisplay(1, CGRect(x: 40, y: 60, width: 180, height: 180), "Jordan 0.81"),
            onDisplay(2, CGRect(x: 330, y: 80, width: 140, height: 140), "Sam 0.66"),
            OverlayItem(id: 3, placement: .offDisplay(.bottom, anchor: CGPoint(x: 300, y: 576)), label: "?", labelFrameTime: nil),
        ]))
        let threePNG = try #require(three.image?.pngData()?.count)
        let empty = try BitmapOverlayStrategy().makeRoot(for: model([]))
        let emptyPNG = try #require(empty.image?.pngData()?.count)
        // What the SDK's Image(image:) carries for a UIImage, if it is visible.
        print("BITMAP-PAYLOAD|pngBytes one=\(onePNG) three=\(threePNG) empty=\(emptyPNG)|sdkUriChars=\(image.uri.count)|uriPrefix=\(image.uri.prefix(32))")
        #expect(onePNG > 0 && onePNG < 100_000)
        #expect(threePNG > onePNG)
    }
}

@Suite("Strategy B: icon + label")
struct IconLabelStrategyTests {
    /// The `element`-th face element of the `row`-th row. Rows of one face are the element
    /// itself (Gate 4: no row box); wider rows are a `.row` box of elements.
    private func firstElement(of root: FlexBox, row: Int = 0, element: Int = 0) throws -> FlexBox {
        let unit = try #require(root.children[row] as? FlexBox)
        if unit.children.contains(where: { $0 is Icon }) {
            #expect(element == 0)
            return unit
        }
        return try #require(unit.children[element] as? FlexBox)
    }

    @Test func oneFaceIsTheMarkerAndLabelAtItsCentreWithNoRowBox() throws {
        let rect = CGRect(x: 100, y: 100, width: 200, height: 200)   // centre (200, 200)
        let built = try IconLabelOverlayStrategy().makeRoot(for: model([onDisplay(1, rect, "Ann 0.72")]))
        #expect(built.image == nil)
        #expect(built.root.children.count == 1)
        let element = try firstElement(of: built.root)
        let marker = IconLabelLayout.markerSizePx
        let width = max(marker, CGFloat("Ann 0.72".count) * IconLabelLayout.charWidthPx)
        // Top padding puts the marker's centre on the face centre; leading padding centres it.
        #expect(element.padding?.top == 200 - marker / 2)
        #expect(element.padding?.leading == 200 - width / 2)
        let icon = try #require(element.children.first as? Icon)
        #expect(icon.name == .fourCornerFrame)
        let text = try #require(element.children.last as? MWDATDisplay.Text)
        #expect(text.content == "Ann 0.72")
        // Root column → element → icon + text.
        #expect(IconLabelOverlayStrategy.nodeCount(built.root) == 4)
    }

    /// Gate 4 tree slimming: rows of one face lose their row box. Gate 3 trees were
    /// 1 + 4 nodes per single-face row.
    @Test func treesAreSmallerThanAtGate3() throws {
        let separateRows = model([
            onDisplay(1, CGRect(x: 50, y: 20, width: 100, height: 100), "A 0.70"),
            onDisplay(2, CGRect(x: 300, y: 220, width: 100, height: 100), "B 0.70"),
            onDisplay(3, CGRect(x: 150, y: 440, width: 100, height: 100), "?"),
        ])
        let sharedRow = model([
            onDisplay(1, CGRect(x: 20, y: 200, width: 100, height: 100), "A 0.70"),
            onDisplay(2, CGRect(x: 250, y: 205, width: 100, height: 100), "B 0.70"),
            onDisplay(3, CGRect(x: 450, y: 210, width: 100, height: 100), "?"),
        ])
        let one = model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), nil)])
        let strategy = IconLabelOverlayStrategy()
        let counts = try [one, separateRows, sharedRow].map { IconLabelOverlayStrategy.nodeCount(try strategy.makeRoot(for: $0).root) }
        print("NODECOUNT|oneTier1=\(counts[0])(gate3: 4)|threeRows=\(counts[1])(gate3: 13)|oneRowOfThree=\(counts[2])(gate3: 11)")
        #expect(counts[0] == 3)    // root, element, icon
        #expect(counts[1] == 10)   // root + 3 × (element, icon, text)
        #expect(counts[2] == 11)   // root, row box + 3 × (element, icon, text): unchanged
    }

    @Test func tierOneIsTheMarkerAlone() throws {
        let built = try IconLabelOverlayStrategy().makeRoot(for: model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), nil)]))
        let content = try firstElement(of: built.root)
        #expect(content.children.count == 1)
        #expect(content.children.first is Icon)
    }

    @Test func facesAtTheSameHeightShareARow() throws {
        let built = try IconLabelOverlayStrategy().makeRoot(for: model([
            onDisplay(1, CGRect(x: 50, y: 200, width: 100, height: 100), "A 0.70"),
            onDisplay(2, CGRect(x: 400, y: 210, width: 100, height: 100), "B 0.70"),
        ]))
        #expect(built.root.children.count == 1)
        let rowBox = try #require(built.root.children[0] as? FlexBox)
        #expect(rowBox.children.count == 2)
        let second = try firstElement(of: built.root, element: 1)
        let firstWidth = max(IconLabelLayout.markerSizePx, 6 * IconLabelLayout.charWidthPx)
        let firstX = 100 - firstWidth / 2
        let secondX = 450 - firstWidth / 2
        // Leading padding is the gap from the first element's right edge.
        #expect(abs((second.padding?.leading ?? -1) - (secondX - (firstX + firstWidth))) < 0.001)
        // Offset within the row: B's marker is 10 px lower than A's.
        #expect(second.padding?.top == 10)
    }

    @Test func facesAtDifferentHeightsGetSeparateRows() throws {
        let built = try IconLabelOverlayStrategy().makeRoot(for: model([
            onDisplay(1, CGRect(x: 50, y: 50, width: 100, height: 100), "A 0.70"),
            onDisplay(2, CGRect(x: 300, y: 400, width: 100, height: 100), "B 0.70"),
        ]))
        #expect(built.root.children.count == 2)
        let row0 = try #require(built.root.children[0] as? FlexBox)
        let row1 = try #require(built.root.children[1] as? FlexBox)
        let marker = IconLabelLayout.markerSizePx
        let firstTop = 100 - marker / 2
        let firstHeight = marker + IconLabelLayout.labelHeightPx
        #expect(row0.padding?.top == firstTop)
        #expect(row1.padding?.top == (450 - marker / 2) - (firstTop + firstHeight))
    }

    @Test func edgeFacesGetTheMatchingCaret() throws {
        let cases: [(OverlayEdge, IconName)] = [(.left, .caretLeft), (.right, .caretRight), (.top, .caretUp), (.bottom, .caretDown)]
        for (edge, caret) in cases {
            let item = OverlayItem(id: 1, placement: .offDisplay(edge, anchor: CGPoint(x: 300, y: 300)), label: "Ann 0.72", labelFrameTime: nil)
            let built = try IconLabelOverlayStrategy().makeRoot(for: model([item]))
            let content = try firstElement(of: built.root)
            let icons = content.children.compactMap { $0 as? Icon }
            #expect(icons.map(\.name) == [caret], "\(edge)")
            #expect(content.children.contains { ($0 as? MWDATDisplay.Text)?.content == "Ann 0.72" })
        }
    }

    @Test func unknownLabelUsesTheDimmerColour() throws {
        let built = try IconLabelOverlayStrategy().makeRoot(for: model([onDisplay(1, CGRect(x: 100, y: 100, width: 200, height: 200), "?")]))
        let content = try firstElement(of: built.root)
        let text = try #require(content.children.last as? MWDATDisplay.Text)
        #expect(text.color == .secondary)
    }
}
