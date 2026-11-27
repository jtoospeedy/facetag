// No SwiftUI here: MWDATDisplay's `Text` and `Image` would collide.
import CoreGraphics
import FaceTagCore
import MWDATDisplay
import UIKit

/// Strategy A: the phone draws the whole overlay (hollow face-sized boxes, labels, edge
/// arrows) into one display-sized image and sends it as `Image(image:)`.
///
/// The background is black, which an additive waveguide display shows as transparent.
/// True face-sized boxes; the cost is an image per send over Bluetooth LE.
public struct BitmapOverlayStrategy: OverlayLayoutStrategy {
    public struct Style: Sendable, Equatable {
        public var boxLineWidth: CGFloat = 4
        public var boxCornerRadius: CGFloat = 6
        public var labelFontSize: CGFloat = 30
        /// Gap between a box and its label.
        public var labelGap: CGFloat = 6
        /// Side of the edge-arrow triangle.
        public var caretSize: CGFloat = 30
        /// White is the brightest colour on the panel; unknown faces ("?") are dimmer.
        /// Box colour: white for named faces, dimmer grey while unknown or not yet matched
        /// (green was tried on 2026-11-26 and reverted at the owner's request).
        public var knownColor = UIColor(white: 1.0, alpha: 1)
        public var unknownColor = UIColor(white: 0.6, alpha: 1)
        public var tierOneColor = UIColor(white: 0.85, alpha: 1)
        /// The image is rendered at this fraction of the display size, and `.fill` scales
        /// it back up. 0.5 sends about ¼ of the pixels (Gate 4: bitmap sends took about 210 ms
        /// p50 at full size over BLE); lines get a little softer.
        public var renderScale: CGFloat = 0.5

        public init() {}
    }

    public let kind = OverlayStrategyKind.bitmap
    public let style: Style
    /// Box size and style, read at draw time (the Live slider changes `.shared`).
    public let appearance: OverlayAppearance

    public init(style: Style = Style(), appearance: OverlayAppearance = .shared) {
        self.style = style
        self.appearance = appearance
    }

    public func makeRoot(for model: OverlayModel) throws -> OverlayRoot {
        let image = image(for: model)
        let root = FlexBox {
            Image(image: image, sizePreset: .fill)
        }
        return OverlayRoot(root: root, image: image)
    }

    /// The overlay as an image at `style.renderScale` of the display size (drawn in display
    /// coordinates; `.fill` scales it back up on the glasses).
    public func image(for model: OverlayModel) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let size = model.displaySize
        let scale = max(0.1, min(style.renderScale, 1))
        let pixelSize = CGSize(width: (size.width * scale).rounded(), height: (size.height * scale).rounded())
        return UIGraphicsImageRenderer(size: pixelSize, format: format).image { context in
            let cg = context.cgContext
            cg.scaleBy(x: pixelSize.width / size.width, y: pixelSize.height / size.height)
            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(origin: .zero, size: size))
            let appearance = self.appearance.values
            for item in model.items {
                let color = color(for: item.label)
                switch item.placement {
                case .onDisplay(let faceRect):
                    let rect = OverlayAppearance.drawnRect(for: faceRect, appearance)
                    if appearance.cornersOnly {
                        drawCorners(rect, color: color, in: cg)
                    } else {
                        drawBox(rect, color: color, in: cg)
                    }
                    if let label = item.label { drawLabel(label, under: rect, in: size, color: color) }
                case .offDisplay(let edge, let anchor):
                    drawCaret(edge, at: anchor, color: color, in: cg)
                    if let label = item.label { drawLabel(label, beside: edge, anchor: anchor, in: size, color: color) }
                }
            }
        }
    }

    private func color(for label: String?) -> UIColor {
        guard let label else { return style.tierOneColor }
        return label == RecognitionConstants.unknownLabel ? style.unknownColor : style.knownColor
    }

    /// Four L-shaped corners, each arm a quarter of the shorter side.
    private func drawCorners(_ rect: CGRect, color: UIColor, in cg: CGContext) {
        let r = rect.insetBy(dx: style.boxLineWidth / 2, dy: style.boxLineWidth / 2)
        let arm = max(8, min(r.width, r.height) / 4)
        cg.setStrokeColor(color.cgColor)
        cg.setLineWidth(style.boxLineWidth)
        cg.setLineCap(.round)
        for (corner, dx, dy) in [(CGPoint(x: r.minX, y: r.minY), arm, arm), (CGPoint(x: r.maxX, y: r.minY), -arm, arm),
                                 (CGPoint(x: r.minX, y: r.maxY), arm, -arm), (CGPoint(x: r.maxX, y: r.maxY), -arm, -arm)] {
            cg.move(to: CGPoint(x: corner.x + dx, y: corner.y))
            cg.addLine(to: corner)
            cg.addLine(to: CGPoint(x: corner.x, y: corner.y + dy))
        }
        cg.strokePath()
    }

    private func drawBox(_ rect: CGRect, color: UIColor, in cg: CGContext) {
        let inset = rect.insetBy(dx: style.boxLineWidth / 2, dy: style.boxLineWidth / 2)
        let path = UIBezierPath(roundedRect: inset, cornerRadius: style.boxCornerRadius)
        path.lineWidth = style.boxLineWidth
        cg.setStrokeColor(color.cgColor)
        cg.addPath(path.cgPath)
        cg.setLineWidth(style.boxLineWidth)
        cg.strokePath()
    }

    private func attributed(_ label: String, color: UIColor) -> NSAttributedString {
        NSAttributedString(string: label, attributes: [
            .font: UIFont.systemFont(ofSize: style.labelFontSize, weight: .bold),
            .foregroundColor: color,
        ])
    }

    private func drawLabel(_ label: String, under rect: CGRect, in size: CGSize, color: UIColor) {
        let text = attributed(label, color: color)
        let textSize = text.size()
        var y = rect.maxY + style.labelGap
        if y + textSize.height > size.height { y = rect.minY - style.labelGap - textSize.height }
        y = min(max(y, 0), size.height - textSize.height)
        let x = min(max(rect.midX - textSize.width / 2, 4), size.width - textSize.width - 4)
        text.draw(at: CGPoint(x: x, y: y))
    }

    private func drawLabel(_ label: String, beside edge: OverlayEdge, anchor: CGPoint, in size: CGSize, color: UIColor) {
        let text = attributed(label, color: color)
        let t = text.size()
        let gap = style.caretSize / 2 + style.labelGap
        var origin: CGPoint
        switch edge {
        case .left: origin = CGPoint(x: anchor.x + gap, y: anchor.y - t.height / 2)
        case .right: origin = CGPoint(x: anchor.x - gap - t.width, y: anchor.y - t.height / 2)
        case .top: origin = CGPoint(x: anchor.x - t.width / 2, y: anchor.y + gap)
        case .bottom: origin = CGPoint(x: anchor.x - t.width / 2, y: anchor.y - gap - t.height)
        }
        origin.x = min(max(origin.x, 4), size.width - t.width - 4)
        origin.y = min(max(origin.y, 0), size.height - t.height)
        text.draw(at: origin)
    }

    private func drawCaret(_ edge: OverlayEdge, at anchor: CGPoint, color: UIColor, in cg: CGContext) {
        let h = style.caretSize / 2
        let points: [CGPoint]
        switch edge {
        case .left: points = [CGPoint(x: anchor.x - h, y: anchor.y), CGPoint(x: anchor.x + h, y: anchor.y - h), CGPoint(x: anchor.x + h, y: anchor.y + h)]
        case .right: points = [CGPoint(x: anchor.x + h, y: anchor.y), CGPoint(x: anchor.x - h, y: anchor.y - h), CGPoint(x: anchor.x - h, y: anchor.y + h)]
        case .top: points = [CGPoint(x: anchor.x, y: anchor.y - h), CGPoint(x: anchor.x - h, y: anchor.y + h), CGPoint(x: anchor.x + h, y: anchor.y + h)]
        case .bottom: points = [CGPoint(x: anchor.x, y: anchor.y + h), CGPoint(x: anchor.x - h, y: anchor.y - h), CGPoint(x: anchor.x + h, y: anchor.y - h)]
        }
        cg.setFillColor(color.cgColor)
        cg.addLines(between: points)
        cg.closePath()
        cg.fillPath()
    }
}
