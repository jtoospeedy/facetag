// No SwiftUI here: MWDATDisplay's `Text` and `Image` would collide.
import CoreGraphics
import FaceTagCore
import MWDATDisplay

/// Size estimates for strategy B's elements, in display pixels. The Display DSL has no
/// absolute positioning and does not report rendered sizes, so positions are built from
/// these. UNVERIFIED: measure on the glasses at Gate 3 and update.
public enum IconLabelLayout {
    /// Rendered side of an `Icon` (the `fourCornerFrame` marker and the carets).
    public static let markerSizePx: CGFloat = 48
    /// Height of one `.body` text line.
    public static let labelHeightPx: CGFloat = 32
    /// Average width of one `.body` character.
    public static let charWidthPx: CGFloat = 14
}

/// Strategy B: the built-in `fourCornerFrame` icon plus a `Text` label per face,
/// positioned with FlexBox padding. A tiny payload, but the marker is fixed-size.
///
/// Layout: the display DSL is a flexbox with no absolute positioning, so faces are laid
/// out as a flow. Elements are sorted top to bottom and grouped into rows wherever their
/// estimated vertical extents overlap. A row of two or more faces is a `.row` FlexBox whose
/// top padding is the gap from the row above. Each element is a FlexBox whose leading padding
/// is the gap from the element to its left, and whose top padding is its offset within the
/// row. A row of one face is just its element, sitting in the root column with the gap as its
/// top padding (Gate 4: fewer nodes per send). With accurate `IconLabelLayout` sizes, every
/// element lands at its target position.
public struct IconLabelOverlayStrategy: OverlayLayoutStrategy {
    public let kind = OverlayStrategyKind.iconLabel

    public init() {}

    /// Where one element should go, and its estimated size.
    public struct PlacedElement: Sendable, Equatable {
        public let itemID: UInt64
        public let frame: CGRect
    }

    public func makeRoot(for model: OverlayModel) throws -> OverlayRoot {
        let placed = model.items.map { ($0, Self.targetFrame(for: $0, in: model.displaySize)) }
        return OverlayRoot(root: Self.flowLayout(placed, filling: model.displaySize, content: Self.content(for:)), image: nil)
    }

    /// Lays out elements at target frames with padding only (the DSL has no absolute
    /// positioning). Elements are sorted top to bottom and grouped into rows where they
    /// overlap vertically. Shared with `BoxFrameOverlayStrategy` and the calibration target,
    /// so every overlay element is placed by the same code.
    ///
    /// **Full-frame layout (Gate 4 latency work).** With `filling` set, every row is padded
    /// out to the display width (trailing padding) and the root to the display height (bottom
    /// padding), so the tree's outer size is always exactly the panel. Whatever container the
    /// glasses put our root in (centring, stretching), positions then depend only on the
    /// paddings. On hardware, content placed by padding alone sat compressed and at the bottom
    /// centre, which pushed us onto the slow bitmap.
    static func flowLayout(_ placed: [(OverlayItem, CGRect)], filling displaySize: CGSize? = nil,
                           content: (OverlayItem) -> FlexBox) -> FlexBox {
        let fillWidth = displaySize?.width
        func trailing(after usedWidth: CGFloat) -> CGFloat {
            guard let fillWidth else { return 0 }
            return max(0, fillWidth - usedWidth)
        }
        let rows = Self.rows(for: placed.map { PlacedElement(itemID: $0.0.id, frame: $0.1) })
        let itemsByID = Dictionary(placed.map { ($0.0.id, $0.0) }, uniquingKeysWith: { first, _ in first })

        var rowBoxes: [FlexBox] = []
        var cursorY: CGFloat = 0
        for row in rows {
            let rowTop = row.map(\.frame.minY).min() ?? 0
            let rowHeight = row.map { $0.frame.maxY - rowTop }.max() ?? 0
            let gap = max(0, rowTop - cursorY)
            if row.count == 1, let only = row.first, let item = itemsByID[only.itemID] {
                // A row of one needs no row box: the element sits directly in the root
                // column, its top padding carrying the gap (Gate 4: smaller send trees).
                let leading = max(0, only.frame.minX)
                rowBoxes.append(content(item).padding(EdgeInsets(top: gap, leading: leading,
                                                                  trailing: trailing(after: leading + only.frame.width))))
            } else {
                var cursorX: CGFloat = 0
                var elements: [FlexBox] = []
                for element in row.sorted(by: { $0.frame.minX < $1.frame.minX }) {
                    guard let item = itemsByID[element.itemID] else { continue }
                    let leading = max(0, element.frame.minX - cursorX)
                    let top = element.frame.minY - rowTop
                    elements.append(content(item).padding(EdgeInsets(top: top, leading: leading)))
                    cursorX += leading + element.frame.width
                }
                rowBoxes.append(FlexBox(direction: .row, alignment: .start, crossAlignment: .start,
                                        padding: EdgeInsets(top: gap, trailing: trailing(after: cursorX))) {
                    for element in elements { element }
                })
            }
            cursorY += gap + rowHeight
        }
        let root = FlexBox(direction: .column, alignment: .start, crossAlignment: .start) {
            for row in rowBoxes { row }
        }
        guard let displaySize else { return root }
        return root.padding(EdgeInsets(bottom: max(0, displaySize.height - cursorY)))
    }

    /// Nodes in a display tree (every FlexBox, Icon, Text and Image counts as one).
    public static func nodeCount(_ root: FlexBox) -> Int {
        1 + root.children.reduce(0) { total, child in
            total + ((child as? FlexBox).map(nodeCount) ?? 1)
        }
    }

    /// Estimated element size: marker (and label) stacked for faces on the display, caret
    /// beside or above/below the label at the edges.
    static func size(of item: OverlayItem) -> CGSize {
        let marker = IconLabelLayout.markerSizePx
        let labelWidth = CGFloat(item.label?.count ?? 0) * IconLabelLayout.charWidthPx
        let labelHeight: CGFloat = item.label == nil ? 0 : IconLabelLayout.labelHeightPx
        switch item.placement {
        case .onDisplay:
            return CGSize(width: max(marker, labelWidth), height: marker + labelHeight)
        case .offDisplay(let edge, _):
            switch edge {
            case .left, .right: return CGSize(width: marker + labelWidth, height: max(marker, labelHeight))
            case .top, .bottom: return CGSize(width: max(marker, labelWidth), height: marker + labelHeight)
            }
        }
    }

    /// Top-left target for an element. On the display, the marker is centred on the face
    /// centre; at an edge, the element is centred on the arrow anchor. Either way it is
    /// kept inside the display.
    static func targetFrame(for item: OverlayItem, in display: CGSize) -> CGRect {
        let s = size(of: item)
        let marker = IconLabelLayout.markerSizePx
        var origin: CGPoint
        switch item.placement {
        case .onDisplay(let rect):
            origin = CGPoint(x: rect.midX - s.width / 2, y: rect.midY - marker / 2)
        case .offDisplay(_, let anchor):
            origin = CGPoint(x: anchor.x - s.width / 2, y: anchor.y - s.height / 2)
        }
        origin.x = min(max(origin.x, 0), max(0, display.width - s.width))
        origin.y = min(max(origin.y, 0), max(0, display.height - s.height))
        return CGRect(origin: origin, size: s)
    }

    /// Groups elements into rows: top to bottom, joining a row while it overlaps the row's
    /// vertical extent.
    static func rows(for elements: [PlacedElement]) -> [[PlacedElement]] {
        var rows: [[PlacedElement]] = []
        var rowBottom: CGFloat = -.infinity
        for element in elements.sorted(by: { ($0.frame.minY, $0.frame.minX) < ($1.frame.minY, $1.frame.minX) }) {
            if !rows.isEmpty, element.frame.minY < rowBottom {
                rows[rows.count - 1].append(element)
                rowBottom = max(rowBottom, element.frame.maxY)
            } else {
                rows.append([element])
                rowBottom = element.frame.maxY
            }
        }
        return rows
    }

    /// The element itself: marker over label, or caret beside/above/below the label.
    static func content(for item: OverlayItem) -> FlexBox {
        let label = item.label
        switch item.placement {
        case .onDisplay:
            return FlexBox(direction: .column, alignment: .start, crossAlignment: .center) {
                Icon(name: .fourCornerFrame, style: .outline)
                if let label { Text(label, style: .body, color: textColor(for: label)) }
            }
        case .offDisplay(let edge, _):
            let caret = Icon(name: caretName(for: edge), style: .filled)
            switch edge {
            case .left:
                return FlexBox(direction: .row, crossAlignment: .center) {
                    caret
                    if let label { Text(label, style: .body, color: textColor(for: label)) }
                }
            case .right:
                return FlexBox(direction: .row, crossAlignment: .center) {
                    if let label { Text(label, style: .body, color: textColor(for: label)) }
                    caret
                }
            case .top:
                return FlexBox(direction: .column, crossAlignment: .center) {
                    caret
                    if let label { Text(label, style: .body, color: textColor(for: label)) }
                }
            case .bottom:
                return FlexBox(direction: .column, crossAlignment: .center) {
                    if let label { Text(label, style: .body, color: textColor(for: label)) }
                    caret
                }
            }
        }
    }

    static func caretName(for edge: OverlayEdge) -> IconName {
        switch edge {
        case .left: .caretLeft
        case .right: .caretRight
        case .top: .caretUp
        case .bottom: .caretDown
        }
    }

    /// "?" is drawn in the secondary (dimmer) colour.
    static func textColor(for label: String) -> TextColor {
        label == RecognitionConstants.unknownLabel ? .secondary : .primary
    }
}
