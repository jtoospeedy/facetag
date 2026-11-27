import CoreGraphics

/// One face as it should appear on the glasses.
public struct OverlayFace: Sendable, Equatable, Identifiable {
    /// The track this face belongs to.
    public let id: UInt64
    /// Face box in stream pixels. The renderer maps it to display coordinates.
    public var box: FaceBox
    /// Nil on tier 1 (box only, sent as soon as a face is detected). Set on tier 2 once
    /// the match completes: "Name 0.72" or "?".
    public var label: String?
    /// Arrival time of the frame whose match produced `label` (for label latency).
    public var labelFrameTime: MonotonicTime?

    public init(id: UInt64, box: FaceBox, label: String?, labelFrameTime: MonotonicTime? = nil) {
        self.id = id
        self.box = box
        self.label = label
        self.labelFrameTime = labelFrameTime
    }
}

/// The whole overlay at one instant. Each display send replaces the previous screen,
/// so renderers always receive the complete state, never a diff.
public struct OverlayState: Sendable, Equatable {
    public var faces: [OverlayFace]
    /// Size of the stream the boxes are measured in.
    public var streamSize: CGSize
    /// Arrival time of the frame the boxes were detected in.
    public var timestamp: MonotonicTime

    public init(faces: [OverlayFace], streamSize: CGSize, timestamp: MonotonicTime) {
        self.faces = faces
        self.streamSize = streamSize
        self.timestamp = timestamp
    }

    public static func empty(streamSize: CGSize, at time: MonotonicTime) -> OverlayState {
        OverlayState(faces: [], streamSize: streamSize, timestamp: time)
    }
}

/// Draws overlay state somewhere: the glasses display today (`OverlayKit`), something
/// else in a later project.
///
/// Implementations keep at most one send in flight; when a new state arrives while a
/// send is running, it replaces any state still waiting (newest wins).
public protocol OverlayRenderer: AnyObject, Sendable {
    func render(_ state: OverlayState) async throws
    func clear() async throws
}

/// Maps glasses-camera stream pixels onto the in-lens display, and head rotation onto
/// display shift. `DATIntegration.FOVCalibration` provides it; `OverlayKit` consumes it,
/// so the two modules never depend on each other.
public protocol DisplayCoordinateMapping: Sendable {
    /// Display size in display pixels.
    var displaySize: CGSize { get }
    /// Where a stream-pixel rectangle lands on the display (may fall outside it).
    func displayRect(forStreamRect rect: CGRect) -> CGRect
    /// Display-pixel shift caused by a head rotation (gyro-integrated radians, glasses axes).
    func displayShift(forRotation radians: SIMD3<Float>) -> CGVector
    /// Added to gyro arrival times before they are lined up with frames (ms).
    var motionClockOffsetMs: Double { get }
}
