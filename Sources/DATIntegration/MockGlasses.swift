// MockDeviceKit lives in its own file: MWDATMockDevice declares its own `Vector3`,
// `Quaternion` and `MotionSample`, which collide with MWDATMotion's.
#if DEBUG
import FaceTagCore
import Foundation
import MWDATCore
import MWDATMockDevice
import UIKit

/// What the simulated glasses camera shows.
public enum MockCameraFeed: Sendable, Equatable {
    /// An HEVC video file replayed as the glasses camera (headless tests, Simulator).
    case videoFile(URL)
    /// The iPhone's own camera standing in for the glasses camera (device testing).
    case phoneCamera(backFacing: Bool)
}

/// One simulated IMU reading for `MockGlassesController.replayMotion(_:)`.
public struct MockMotionReading: Sendable, Equatable {
    public var timestampNs: Int64
    /// rad/s, glasses axes.
    public var gyroscope: SIMD3<Float>
    /// Defaults to the glasses' own IMU.
    public var origin: MotionSampleOrigin

    public init(timestampNs: Int64, gyroscope: SIMD3<Float>, origin: MotionSampleOrigin = .glasses) {
        self.timestampNs = timestampNs
        self.gyroscope = gyroscope
        self.origin = origin
    }
}

/// Debug-only simulated Meta Ray-Ban Display glasses, so the full DAT path runs without
/// hardware: session, display (with an on-phone preview), motion replay and a camera feed.
@MainActor
public final class MockGlassesController {
    private var glasses: (any MockGlasses)?

    public init() {}

    public var isPaired: Bool { glasses != nil }

    /// Enables MockDeviceKit (registered, permissions granted) and pairs a powered-on,
    /// unfolded, worn `.metaRayBanDisplay` whose camera shows `feed`.
    public func pairDisplayGlasses(feed: MockCameraFeed) throws {
        let kit = MockDeviceKit.shared
        if !kit.isEnabled {
            kit.enable(config: MockDeviceKitConfig(initiallyRegistered: true, initialPermissionsGranted: true))
        }
        if glasses == nil {
            let paired = try kit.pairGlasses(model: .metaRayBanDisplay)
            paired.powerOn()
            paired.unfold()
            paired.don()
            glasses = paired
        }
        setCameraFeed(feed)
    }

    /// Waits until the SDK sees the simulated glasses as connected. Returns false on timeout.
    public func waitUntilConnected(timeout: Duration = .seconds(10)) async -> Bool {
        guard let id = glasses?.deviceIdentifier else { return false }
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if Wearables.shared.deviceForIdentifier(id)?.linkState == .connected { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return false
    }

    /// Changes what the simulated camera shows.
    public func setCameraFeed(_ feed: MockCameraFeed) {
        guard let camera = glasses?.services.camera else { return }
        switch feed {
        case .videoFile(let url): camera.setCameraFeed(fileURL: url)
        case .phoneCamera(let backFacing): camera.setCameraFeed(cameraFacing: backFacing ? .back : .front)
        }
    }

    /// The image an in-stream `capturePhoto` returns.
    public func setCapturedPhoto(fileURL: URL) {
        glasses?.services.camera.setCapturedImage(fileURL: fileURL)
    }

    /// Replays IMU readings through the simulated Motion capability.
    public func replayMotion(_ readings: [MockMotionReading]) {
        let samples = readings.map { reading in
            MotionSample(timestampNs: reading.timestampNs,
                         gyroscope: Vector3(reading.gyroscope),
                         source: Self.mockSource(reading.origin))
        }
        glasses?.services.motion.setMotionFeed(samples)
    }

    /// Replays a motion CSV (MockDeviceKit's format).
    public func replayMotion(csv: URL) {
        glasses?.services.motion.setMotionFeed(fileURL: csv)
    }

    /// Whether the simulated Motion capability is streaming (for assertions only).
    public var isMotionStreaming: Bool { glasses?.services.motion.isStreaming ?? false }

    /// A live phone-side preview of what the simulated display shows (Debug screen).
    public func makeDisplayPreviewView() -> UIView? {
        glasses?.services.display.createPreviewView()
    }

    /// Simulates selecting a display button (by its identifier, e.g. its label).
    @discardableResult
    public func clickDisplay(identifier: String) -> Bool {
        glasses?.services.display.sendClick(identifier: identifier) ?? false
    }

    /// A single touchpad tap (pauses an active stream, per the known SDK behaviour).
    public func tapTouchpad() { glasses?.services.captouch.tap() }
    public func doff() { glasses?.doff() }
    public func don() { glasses?.don() }
    public func fold() { glasses?.fold() }
    public func unfold() { glasses?.unfold() }
    public func setThermalCritical(_ critical: Bool) {
        glasses?.setThermalLevel(critical ? .critical : .none)
    }

    /// Unpairs everything and disables MockDeviceKit.
    public func unpairAll() async {
        let kit = MockDeviceKit.shared
        for device in kit.pairedDevices {
            await kit.unpairDevice(device)
        }
        glasses = nil
        if kit.isEnabled { await kit.disable() }
    }

    private static func mockSource(_ origin: MotionSampleOrigin) -> MWDATMockDevice.MotionSource {
        switch origin {
        case .glasses: .glasses
        case .neuralBand: .neuralBand
        case .unknown: .unknown
        }
    }
}
#endif
