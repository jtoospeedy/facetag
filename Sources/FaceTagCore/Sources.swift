/// Where frames come from. Today that is the glasses camera (`DATIntegration`); a later
/// project swaps in a different camera, so the pipeline depends only on this protocol.
///
/// Frame-drop discipline: implementations must never queue more than one pending
/// frame. Return a stream built with `.bufferingNewest(1)` (or feed a
/// `LatestValueSlot`) so a slow consumer always gets the newest frame and stale ones
/// are dropped.
public protocol FrameSource: AnyObject, Sendable {
    /// Frames as they arrive. Starting this stream does not start the camera; call `start()`.
    func frames() -> AsyncStream<CameraFrame>
    func start() async throws
    func stop() async
}

/// One gyroscope reading from the glasses.
public struct GyroSample: Sendable, Equatable {
    /// When the sample arrived on the phone (used for alignment with frames).
    public let arrivalTime: MonotonicTime
    /// The glasses' own monotonic timestamp, kept for diagnostics only.
    public let deviceTimestampNs: Int64
    /// Angular velocity in rad/s, in the glasses' axes. Which axis maps to display x/y,
    /// and with what sign, is measured at calibration (`FOVCalibration.gyroAxes`).
    public let angularVelocity: SIMD3<Float>

    public init(arrivalTime: MonotonicTime, deviceTimestampNs: Int64, angularVelocity: SIMD3<Float>) {
        self.arrivalTime = arrivalTime
        self.deviceTimestampNs = deviceTimestampNs
        self.angularVelocity = angularVelocity
    }
}

/// Head-motion input for overlay compensation between detections.
public protocol MotionSource: AnyObject, Sendable {
    /// Gyro samples as they arrive (requested at `MotionConstants.gyroSamplingHz`).
    func gyroSamples() -> AsyncStream<GyroSample>
    func start() async throws
    func stop() async
}
