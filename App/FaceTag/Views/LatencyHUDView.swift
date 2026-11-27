import LatencyKit
import SwiftUI

/// Rolling p50/p95 per pipeline stage, refreshed twice a second.
struct LatencyHUDView: View {
    let tracker: LatencyTracker
    var showsAllStages = false
    /// Explicit stages to show (overrides the compact set).
    var stages: Set<PipelineStage>? = nil

    /// Stages shown in the compact HUD.
    private static let compactStages: Set<PipelineStage> = [.detection, .embedding, .displaySend, .endToEndBox]

    var body: some View {
        TimelineView(.periodic(from: .now, by: 0.5)) { _ in
            let shown = stages ?? Self.compactStages
            let stats = tracker.snapshot().filter { showsAllStages || shown.contains($0.stage) }
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow {
                    Text("Stage").bold()
                    Text("p50").bold()
                    Text("p95").bold()
                    Text("n").bold()
                }
                ForEach(stats) { row in
                    GridRow {
                        Text(row.stage.displayName)
                        Text(Self.format(row.p50Ms))
                        Text(Self.format(row.p95Ms))
                        Text("\(row.windowCount)")
                    }
                }
            }
            .font(.caption.monospacedDigit())
        }
    }

    private static func format(_ ms: Double?) -> String {
        guard let ms else { return "—" }
        return String(format: "%.1f ms", ms)
    }
}
