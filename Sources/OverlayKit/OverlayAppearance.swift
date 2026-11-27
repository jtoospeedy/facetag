import CoreGraphics
import os

/// Owner-adjustable look of the drawn face box, read at draw time (so a slider change shows
/// on the next send). Gate 4: on calibrated glasses a face about 1 m away fills much of the
/// 20° display, and the owner asked for a smaller box.
public final class OverlayAppearance: Sendable {
    public static let shared = OverlayAppearance()

    public struct Values: Sendable, Equatable {
        /// Drawn box side as a fraction of the face box (centred on the face).
        public var boxScale: CGFloat = 0.6
        /// Largest drawn box side, in display px (600 px panel).
        public var maxBoxSidePx: CGFloat = 220
        /// Draw only the four corners instead of a full rectangle.
        public var cornersOnly = false
        public init() {}
    }

    public static let boxScaleRange: ClosedRange<CGFloat> = 0.3...1.0

    private let state = OSAllocatedUnfairLock(initialState: Values())

    public init() {}

    public var values: Values { state.withLock { $0 } }

    public func update(_ change: (inout Values) -> Void) {
        var values = self.values
        change(&values)
        values.boxScale = min(max(values.boxScale, Self.boxScaleRange.lowerBound), Self.boxScaleRange.upperBound)
        let updated = values
        state.withLock { $0 = updated }
    }

    /// The rectangle actually drawn for a face at `faceRect`: scaled about its centre,
    /// capped at `maxBoxSidePx` per side, aspect kept.
    public static func drawnRect(for faceRect: CGRect, _ values: Values) -> CGRect {
        var width = faceRect.width * values.boxScale
        var height = faceRect.height * values.boxScale
        let longest = max(width, height)
        if longest > values.maxBoxSidePx, longest > 0 {
            let shrink = values.maxBoxSidePx / longest
            width *= shrink
            height *= shrink
        }
        return CGRect(x: faceRect.midX - width / 2, y: faceRect.midY - height / 2, width: width, height: height)
    }
}
