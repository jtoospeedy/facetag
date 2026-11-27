#if DEBUG
import CoreGraphics
import DATIntegration
import FaceTagCore
import Foundation
import OverlayKit

/// DEBUG-only display layout probe: sends a fixed test pattern so we can compare where the
/// glasses (or the mock display) actually draw overlay content with where the layout
/// code intends it. Added at Gate 4 after the owner saw the box pinned to the bottom of
/// the lens while the phone preview tracked the face correctly.
extension LiveSession {
    /// Three faces at known display positions: top-left, centre and bottom-right.
    nonisolated static let probeItems: [OverlayItem] = [
        OverlayItem(id: 1, placement: .onDisplay(CGRect(x: 40, y: 40, width: 110, height: 130)),
                    label: "TL", labelFrameTime: nil),
        OverlayItem(id: 2, placement: .onDisplay(CGRect(x: 245, y: 235, width: 110, height: 130)),
                    label: "C", labelFrameTime: nil),
        OverlayItem(id: 3, placement: .onDisplay(CGRect(x: 450, y: 420, width: 110, height: 130)),
                    label: "BR", labelFrameTime: nil),
    ]

    /// Pauses the live overlay and sends the probe pattern with `kind`'s layout.
    func runLayoutProbe(_ kind: OverlayStrategyKind, items: [OverlayItem] = LiveSession.probeItems) async {
        await suspendOverlay()
        let model = OverlayModel(displaySize: DisplayGeometry.size, items: items, boxFrameTime: .now())
        do {
            let root = try kind.makeStrategy().makeRoot(for: model).root
            guard let display = calibrationDisplay else {
                liveLog("FACETAG-PROBE|noDisplay")
                return
            }
            try await display.sendRoot(root)
            liveLog("FACETAG-PROBE|sent|strategy=\(kind)|items=\(items.count)|nodes=\(IconLabelOverlayStrategy.nodeCount(root))")
        } catch {
            liveLog("FACETAG-PROBE|failed|\(error)")
        }
    }
}
#endif
