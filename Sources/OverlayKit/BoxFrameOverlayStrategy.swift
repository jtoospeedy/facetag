// No SwiftUI here: MWDATDisplay's `Text` and `Image` would collide.
import CoreGraphics
import FaceTagCore
import MWDATDisplay

/// Sizes for the box-frame strategy, in display pixels.
public enum BoxFrameLayout {
    /// Thickness of each side of the face box.
    public static let lineWidthPx: CGFloat = 4
    /// Smallest box side drawn, so a distant face still gets a visible frame.
    public static let minimumSidePx: CGFloat = 40
    /// Gap between the bottom of the box and the label.
    public static let labelGapPx: CGFloat = 4
}

/// Strategy C: a **face-sized hollow box** built from four thin `.card` bars, with the
/// label under it. It uses the same padding-placement code (`IconLabelOverlayStrategy.flowLayout`)
/// as the icon+label strategy, so the payload stays small. It doesn't depend on the
/// `fourCornerFrame` icon, which didn't show on the owner's glasses at Gate 4.
///
/// Each face is a column: top bar, a row of (left bar, transparent spacer, right bar),
/// bottom bar, then the label. A bar is an empty FlexBox whose padding sets its size,
/// filled with `.background(.card)`. Off-display faces keep the caret and label.
public struct BoxFrameOverlayStrategy: OverlayLayoutStrategy {
    public let kind = OverlayStrategyKind.boxFrame
    /// Box size (Live "Box size" slider), shared with the bitmap strategy.
    public let appearance: OverlayAppearance

    public init(appearance: OverlayAppearance = .shared) {
        self.appearance = appearance
    }

    public func makeRoot(for model: OverlayModel) throws -> OverlayRoot {
        let values = appearance.values
        // Scale each face box first (centred), so placement and bars use the drawn size.
        let items = model.items.map { item -> OverlayItem in
            guard case .onDisplay(let rect) = item.placement else { return item }
            return OverlayItem(id: item.id, placement: .onDisplay(OverlayAppearance.drawnRect(for: rect, values)),
                               label: item.label, labelFrameTime: item.labelFrameTime)
        }
        let placed = items.map { ($0, Self.targetFrame(for: $0, in: model.displaySize)) }
        return OverlayRoot(root: IconLabelOverlayStrategy.flowLayout(placed, filling: model.displaySize, content: Self.content(for:)), image: nil)
    }

    /// The box for an on-display face: the face rect, at least `minimumSidePx` square,
    /// clamped inside the panel.
    static func boxRect(for faceRect: CGRect, in display: CGSize) -> CGRect {
        let side = BoxFrameLayout.minimumSidePx
        var rect = faceRect
        if rect.width < side { rect = rect.insetBy(dx: -(side - rect.width) / 2, dy: 0) }
        if rect.height < side { rect = rect.insetBy(dx: 0, dy: -(side - rect.height) / 2) }
        rect.size.width = min(rect.width, display.width)
        rect.size.height = min(rect.height, display.height)
        rect.origin.x = min(max(rect.minX, 0), display.width - rect.width)
        rect.origin.y = min(max(rect.minY, 0), display.height - rect.height)
        return rect
    }

    /// Element frame: the box (plus the label below it) for faces on the display; the
    /// icon+label caret frame at the edges.
    static func targetFrame(for item: OverlayItem, in display: CGSize) -> CGRect {
        guard case .onDisplay(let rect) = item.placement else {
            return IconLabelOverlayStrategy.targetFrame(for: item, in: display)
        }
        let box = boxRect(for: rect, in: display)
        let labelWidth = CGFloat(item.label?.count ?? 0) * IconLabelLayout.charWidthPx
        let labelHeight = item.label == nil ? 0 : BoxFrameLayout.labelGapPx + IconLabelLayout.labelHeightPx
        return CGRect(x: box.minX, y: box.minY, width: max(box.width, labelWidth), height: box.height + labelHeight)
    }

    static func content(for item: OverlayItem) -> FlexBox {
        guard case .onDisplay(let rect) = item.placement else {
            return IconLabelOverlayStrategy.content(for: item)
        }
        // Size from the face rect only (the clamp to the panel happened in targetFrame;
        // a face that big is rare and its box just reaches the panel edge).
        let box = boxRect(for: rect, in: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        let t = BoxFrameLayout.lineWidthPx
        let innerWidth = max(0, box.width - 2 * t)
        let innerHeight = max(0, box.height - 2 * t)
        let label = item.label
        return FlexBox(direction: .column, alignment: .start, crossAlignment: .start) {
            Self.bar(width: box.width, height: t)
            FlexBox(direction: .row, alignment: .start, crossAlignment: .start) {
                Self.bar(width: t, height: innerHeight)
                Self.spacer(width: innerWidth, height: innerHeight)
                Self.bar(width: t, height: innerHeight)
            }
            .alignSelf(.start)
            Self.bar(width: box.width, height: t)
            if let label {
                FlexBox(direction: .column, alignment: .start, crossAlignment: .start) {
                    MWDATDisplay.Text(label, style: .body, color: IconLabelOverlayStrategy.textColor(for: label))
                }
                .padding(EdgeInsets(top: BoxFrameLayout.labelGapPx))
            }
        }
    }

    /// A filled bar: an empty FlexBox whose padding sets its size.
    static func bar(width: CGFloat, height: CGFloat) -> FlexBox {
        // `alignSelf(.start)` and no grow: Meta's renderer otherwise stretches an empty
        // box across the parent's full width (seen in the mock display at Gate 4).
        FlexBox(direction: .row) {}
            .padding(EdgeInsets(top: height / 2, bottom: height / 2, leading: width / 2, trailing: width / 2))
            .background(.card)
            .alignSelf(.start)
            .flexGrow(0)
            .flexShrink(0)
    }

    /// A transparent spacer of the given size (the hollow middle of the box).
    static func spacer(width: CGFloat, height: CGFloat) -> FlexBox {
        FlexBox(direction: .row) {}
            .padding(EdgeInsets(top: height / 2, bottom: height / 2, leading: width / 2, trailing: width / 2))
            .alignSelf(.start)
            .flexGrow(0)
            .flexShrink(0)
    }
}
