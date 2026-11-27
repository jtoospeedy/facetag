// No SwiftUI here: MWDATDisplay's `Text` and `Image` would collide.
import CoreGraphics
import FaceTagCore
import MWDATDisplay
import UIKit

/// The crosshair the 5-point display calibration shows on the glasses.
///
/// It is placed with **the same code path as the live marker**: the element frame comes
/// from `IconLabelOverlayStrategy.targetFrame(for:in:)`, for an on-display item whose box
/// is centred on the target point, and the tree is built by the same layout function
/// (`IconLabelOverlayStrategy.flowLayout`). So any systematic error in the
/// `IconLabelLayout` size estimates (icon size, padding behaviour) is the same for the
/// crosshair and the live marker, and calibration absorbs it. A face mapped to display
/// point P then gets its marker drawn exactly where the crosshair for P appeared.
///
/// No label: a label wider than the marker would widen the element and shift the icon's
/// centre, which the live marker only does for long names.
public enum CalibrationTarget {
    /// A crosshair-like built-in icon.
    public static let iconName = IconName.plus

    /// Display-pixel frame of the target element when centred on `point` (clamped to the panel,
    /// exactly as the live marker is).
    public static func frame(centeredAt point: CGPoint, displaySize: CGSize) -> CGRect {
        IconLabelOverlayStrategy.targetFrame(for: item(centeredAt: point), in: displaySize)
    }

    /// Where the crosshair's centre lands for `point` (equals `point` unless it was clamped).
    public static func center(for point: CGPoint, displaySize: CGSize) -> CGPoint {
        let f = frame(centeredAt: point, displaySize: displaySize)
        return CGPoint(x: f.midX, y: f.minY + IconLabelLayout.markerSizePx / 2)
    }

    /// The root view to send: one crosshair centred on `point`, built by the live
    /// overlay's own layout code (`IconLabelOverlayStrategy.flowLayout`).
    public static func root(centeredAt point: CGPoint, displaySize: CGSize) -> FlexBox {
        let item = item(centeredAt: point)
        let frame = IconLabelOverlayStrategy.targetFrame(for: item, in: displaySize)
        return IconLabelOverlayStrategy.flowLayout([(item, frame)], filling: displaySize) { _ in
            FlexBox(direction: .column, alignment: .start, crossAlignment: .center) {
                Icon(name: iconName, style: .filled)
            }
        }
    }

    /// The crosshair drawn into a full-panel image (sent like the bitmap overlay), so its
    /// position is baked into the pixels. Used on hardware: at Gate 4 the glasses did not
    /// honour padding-based positions the way the mock display does.
    public static func bitmapRoot(centeredAt point: CGPoint, displaySize: CGSize,
                                  armPx: CGFloat = 36, lineWidthPx: CGFloat = 6) -> FlexBox {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        let image = UIGraphicsImageRenderer(size: displaySize, format: format).image { context in
            let cg = context.cgContext
            cg.setFillColor(UIColor.black.cgColor)
            cg.fill(CGRect(origin: .zero, size: displaySize))
            cg.setFillColor(UIColor.white.cgColor)
            cg.fill(CGRect(x: point.x - armPx, y: point.y - lineWidthPx / 2, width: 2 * armPx, height: lineWidthPx))
            cg.fill(CGRect(x: point.x - lineWidthPx / 2, y: point.y - armPx, width: lineWidthPx, height: 2 * armPx))
        }
        return FlexBox {
            Image(image: image, sizePreset: .fill)
        }
    }

    /// The equivalent live-overlay item: a marker-sized box centred on `point`, no label.
    public static func item(centeredAt point: CGPoint) -> OverlayItem {
        let m = IconLabelLayout.markerSizePx
        return OverlayItem(id: 0, placement: .onDisplay(CGRect(x: point.x - m / 2, y: point.y - m / 2, width: m, height: m)),
                           label: nil, labelFrameTime: nil)
    }
}
