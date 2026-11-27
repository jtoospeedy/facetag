import CoreGraphics
import FaceTagCore
import Foundation

/// Every tunable number in OverlayKit. Display values are in display pixels (the 600×600
/// panel). Values marked UNVERIFIED are estimates until the Gate 3 hardware session.
public enum OverlayConstants {
    /// Faces drawn at once, largest first (Phase 0 answer 11).
    public static let maxFaces = TrackerConstants.maxTracks
    /// Inset from the display edge where off-display arrows sit.
    public static let edgeMarginPx: CGFloat = 24
    /// IMU shift clamp per axis. A full display width: anything beyond is off the panel anyway.
    public static let maxIMUShiftPx: CGFloat = 600
    /// Two models whose positions differ by less than this show the same picture
    /// (`OverlayModel.looksSame`).
    public static let positionTolerancePx: CGFloat = 2
    /// Send gating: markers moving less than this are not re-sent (`SendPacingPolicy`).
    /// Gate 3 sent about 5 states per second, mostly sub-10 px detection jitter, while the BLE
    /// send p95 was 239 ms. Chosen by the pacing simulation (DECISIONS.md, 2026-11-25).
    public static let minMoveDisplayPx: CGFloat = 8
    /// Pacing: a move-only send waits recent send p50 × this after the last completion.
    public static let pacingFactor: Double = 0.5
    /// Pacing never waits longer than this after a completion.
    public static let maxPacingGap: TimeInterval = 0.12
    /// Completed sends the pacing p50 is taken over.
    public static let pacingWindow = 20
    /// IMU-driven re-render only when the shift changed by at least this much (the same
    /// threshold as send gating, so IMU ticks the renderer would skip aren't submitted)…
    public static var imuRerenderThresholdPx: CGFloat { minMoveDisplayPx }
    /// …and at most this often.
    public static let maxIMURenderHz: Double = 30
    /// Gyro history kept for integration.
    public static let motionHistory: TimeInterval = 2
    /// A gap between gyro samples longer than this is not integrated across.
    public static let maxGyroGap: TimeInterval = 0.1
    /// Interval assumed for the first gyro sample (no previous sample to measure from).
    public static var nominalGyroInterval: TimeInterval { 1.0 / Double(MotionConstants.gyroSamplingHz) }
    /// With no new detection for this long, the controller clears the faces
    /// (the pipeline has stalled or stopped; the tracker would have dropped them by now).
    public static let staleOverlayAfter: TimeInterval = 2 * TrackerConstants.trackTimeout
}

/// The display edge an off-display face's arrow points at.
public enum OverlayEdge: String, Sendable, CaseIterable {
    case left, right, top, bottom
}

/// One face as the strategies draw it, already in display pixels.
public struct OverlayItem: Sendable, Equatable, Identifiable {
    public enum Placement: Sendable, Equatable {
        /// Face rectangle on the display (may extend past an edge; its centre is inside).
        case onDisplay(CGRect)
        /// Face outside the display: an arrow at `anchor` on `edge`, pointing towards it.
        case offDisplay(OverlayEdge, anchor: CGPoint)
    }

    public let id: UInt64
    public let placement: Placement
    /// "Name 0.72", "?", or nil on tier 1 (box only).
    public let label: String?
    /// Arrival time of the frame whose match produced `label`.
    public let labelFrameTime: MonotonicTime?

    public init(id: UInt64, placement: Placement, label: String?, labelFrameTime: MonotonicTime?) {
        self.id = id
        self.placement = placement
        self.label = label
        self.labelFrameTime = labelFrameTime
    }
}

/// Everything one display send shows.
public struct OverlayModel: Sendable, Equatable {
    public let displaySize: CGSize
    /// At most `OverlayConstants.maxFaces`, largest face first.
    public let items: [OverlayItem]
    /// Arrival time of the frame the boxes were detected in.
    public let boxFrameTime: MonotonicTime

    public init(displaySize: CGSize, items: [OverlayItem], boxFrameTime: MonotonicTime) {
        self.displaySize = displaySize
        self.items = items
        self.boxFrameTime = boxFrameTime
    }

    public var isEmpty: Bool { items.isEmpty }

    /// Same faces, same labels, and every position within `tolerance`: re-sending would
    /// show the same picture.
    public func looksSame(as other: OverlayModel, tolerance: CGFloat = OverlayConstants.positionTolerancePx) -> Bool {
        guard items.count == other.items.count, displaySize == other.displaySize else { return false }
        for (a, b) in zip(items, other.items) {
            guard a.id == b.id, a.label == b.label else { return false }
            switch (a.placement, b.placement) {
            case let (.onDisplay(r1), .onDisplay(r2)):
                if abs(r1.minX - r2.minX) >= tolerance || abs(r1.minY - r2.minY) >= tolerance
                    || abs(r1.width - r2.width) >= tolerance || abs(r1.height - r2.height) >= tolerance { return false }
            case let (.offDisplay(e1, p1), .offDisplay(e2, p2)):
                if e1 != e2 || abs(p1.x - p2.x) >= tolerance || abs(p1.y - p2.y) >= tolerance { return false }
            default:
                return false
            }
        }
        return true
    }
}

/// Turns overlay state (stream pixels) into a display model.
public enum OverlayModelBuilder {
    /// - Parameters:
    ///   - shift: head-motion compensation in display pixels, added to every face.
    public static func build(_ state: OverlayState, mapping: any DisplayCoordinateMapping,
                             shift: CGVector = .zero) -> OverlayModel {
        let size = mapping.displaySize
        let faces = state.faces
            .sorted { $0.box.area != $1.box.area ? $0.box.area > $1.box.area : $0.id < $1.id }
            .prefix(OverlayConstants.maxFaces)
        let items = faces.map { face -> OverlayItem in
            let rect = mapping.displayRect(forStreamRect: face.box.rect).offsetBy(dx: shift.dx, dy: shift.dy)
            return OverlayItem(id: face.id, placement: placement(for: rect, in: size),
                               label: face.label, labelFrameTime: face.labelFrameTime)
        }
        return OverlayModel(displaySize: size, items: items, boxFrameTime: state.timestamp)
    }

    /// On the display when the face centre is inside it; otherwise an arrow on the edge
    /// the centre is furthest past, slid along that edge to sit level with the face.
    public static func placement(for rect: CGRect, in size: CGSize) -> OverlayItem.Placement {
        let c = CGPoint(x: rect.midX, y: rect.midY)
        if c.x >= 0, c.x <= size.width, c.y >= 0, c.y <= size.height { return .onDisplay(rect) }
        let beyond: [(OverlayEdge, CGFloat)] = [
            (.left, -c.x), (.right, c.x - size.width), (.top, -c.y), (.bottom, c.y - size.height),
        ]
        let edge = beyond.max { $0.1 < $1.1 }!.0
        let m = OverlayConstants.edgeMarginPx
        var anchor = CGPoint(x: min(max(c.x, m), size.width - m), y: min(max(c.y, m), size.height - m))
        switch edge {
        case .left: anchor.x = m
        case .right: anchor.x = size.width - m
        case .top: anchor.y = m
        case .bottom: anchor.y = size.height - m
        }
        return .offDisplay(edge, anchor: anchor)
    }
}
