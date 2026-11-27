import DATIntegration
import FaceTagCore
import Foundation
import MWDATCamera
import MWDATCore
import MWDATDisplay
import MWDATMotion
import Testing

@Suite("Frame source selection")
struct FrameSourceKindTests {
    @Test func tierParsing() {
        #expect(SigningTier.tier(fromInfoPlistValue: "Personal") == .personal)
        #expect(SigningTier.tier(fromInfoPlistValue: "Paid") == .paid)
        #expect(SigningTier.tier(fromInfoPlistValue: nil) == .personal, "missing counts as Personal")
        #expect(SigningTier.tier(fromInfoPlistValue: "$(FACETAG_SIGNING_TIER)") == .personal)
    }

    @Test func defaultsFollowTheTierAndLink() {
        #expect(FrameSourceKind.defaultKind(for: .personal) == .phoneCamera)
        #expect(FrameSourceKind.defaultKind(for: .personal, bluetoothClassic: true) == .glassesCamera)
        #expect(FrameSourceKind.defaultKind(for: .paid) == .glassesCamera)
        #expect(FrameSourceKind.defaultKind(for: .paid, bluetoothClassic: true) == .glassesCamera)
        #expect(DATCameraLink.link(tier: .personal, bluetoothClassic: true) == .bluetoothClassic)
        #expect(DATCameraLink.link(tier: .personal, bluetoothClassic: false) == .wifi)
        #expect(DATCameraLink.link(tier: .paid, bluetoothClassic: true) == .wifi, "BTC keys are Personal-only")
        #expect(!FrameSourceKind.phoneCamera.usesDATCamera)
        #expect(FrameSourceKind.glassesCamera.usesDATCamera)
        #expect(FrameSourceKind.mockGlasses.usesDATCamera)
    }

    /// Runs in both builds (FACETAG_BT_CLASSIC NO and YES): the declared keys must be exactly
    /// one link's set, and the runtime view must agree with them.
    @Test func infoPlistDeclaresExactlyOneLink() {
        let info = Bundle.main
        let accessoryProtocols = info.object(forInfoDictionaryKey: "UISupportedExternalAccessoryProtocols") as? [String]
        let backgroundModes = info.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        let bonjour = info.object(forInfoDictionaryKey: "NSBonjourServices") as? [String]
        let localNetwork = info.object(forInfoDictionaryKey: "NSLocalNetworkUsageDescription") as? String
        #expect(SigningTier.current == .personal, "the test host is built on the Personal tier")
        #expect(backgroundModes.contains("bluetooth-central"))
        #expect(info.object(forInfoDictionaryKey: "NSBluetoothAlwaysUsageDescription") != nil)
        switch DATCameraLink.current {
        case .bluetoothClassic:
            #expect(BuildFlags.bluetoothClassicEnabled)
            #expect(accessoryProtocols == ["com.meta.ar.wearable"])
            #expect(backgroundModes.contains("external-accessory"))
            #expect(bonjour == nil && localNetwork == nil, "no Wi-Fi keys alongside Bluetooth Classic")
            #expect(FrameSourceKind.defaultForCurrentBuild == .glassesCamera)
        case .wifi:
            #expect(!BuildFlags.bluetoothClassicEnabled)
            #expect(accessoryProtocols == nil)
            #expect(!backgroundModes.contains("external-accessory"))
            #expect(bonjour == ["_bonjour._tcp"] && localNetwork?.isEmpty == false)
            #expect(FrameSourceKind.defaultForCurrentBuild == .phoneCamera)
        }
        print("BUILD-LINK|link=\(DATCameraLink.current.rawValue)|defaultSource=\(FrameSourceKind.defaultForCurrentBuild.rawValue)")
    }

    @Test func bluetoothFlagParsing() {
        #expect(BuildFlags.flag(fromInfoPlistValue: "YES"))
        #expect(BuildFlags.flag(fromInfoPlistValue: "yes"))
        #expect(!BuildFlags.flag(fromInfoPlistValue: "NO"))
        #expect(!BuildFlags.flag(fromInfoPlistValue: nil))
    }
}

@Suite("DAT error text")
struct DATErrorTextTests {
    @Test func sessionErrorsCarryAHint() {
        #expect(DATErrorText.message(for: DeviceSessionError.thermalCritical).contains("too hot"))
        #expect(DATErrorText.message(for: DeviceSessionError.thermalEmergency).contains("too hot"))
        #expect(DATErrorText.message(for: DeviceSessionError.batteryCritical).contains("battery"))
        #expect(DATErrorText.message(for: DeviceSessionError.datAppOnTheGlassesUpdateRequired).contains("update"))
        #expect(DATErrorText.message(for: DeviceSessionError.notRegistered).contains("Register"))
        #expect(DATErrorText.message(for: DeviceSessionError.noEligibleDevice).contains("glasses"))
    }

    @Test func streamErrorsExplainTheTier() {
        let personal = DATErrorText.message(for: StreamError.deviceNotConnected("id"), tier: .personal)
        let paid = DATErrorText.message(for: StreamError.deviceNotConnected("id"), tier: .paid)
        #expect(personal.contains("Paid tier"))
        #expect(personal.contains("iPhone camera"))
        #expect(paid.contains("Local Network"))
        #expect(DATErrorText.message(for: StreamError.hingesClosed).contains("arms"))
        #expect(DATErrorText.message(for: StreamError.thermalHot).contains("too hot"))
        #expect(DATErrorText.message(for: StreamError.batteryLow).contains("battery"))
        #expect(DATErrorText.message(for: StreamError.permissionDenied).contains("permission"))
    }

    @Test func motionAndDisplayErrors() {
        #expect(DATErrorText.message(for: MotionError.sensorUnavailable).contains("tracker prediction"))
        #expect(DATErrorText.message(for: DisplayError.deviceDisconnected).contains("disconnected"))
    }

    @Test func faceTagErrorsAreReadable() {
        #expect(DATIntegrationError.notRegistered.description.contains("Register"))
        #expect(DATIntegrationError.timeout("starting").description == "Timed out while starting.")
        #expect(DATIntegrationError.cameraNotAttached.localizedDescription.contains("camera"))
    }

    @MainActor
    @Test func capabilityStatusUsability() {
        #expect(CapabilityStatus.ready.isUsable)
        #expect(CapabilityStatus.running.isUsable)
        #expect(!CapabilityStatus.off.isUsable)
        #expect(!CapabilityStatus.unavailable("x").isUsable)
    }
}

@Suite("Motion sample mapping")
struct MotionSampleMappingTests {
    let arrival = MonotonicTime(nanoseconds: 42)

    @Test func glassesSamplesMapToGyro() throws {
        let sample = try #require(DATMotionSource.gyroSample(timestampNs: 7, gyroscope: SIMD3(0.1, -0.2, 0.3),
                                                            origin: .glasses, arrivalTime: arrival))
        #expect(sample.angularVelocity == SIMD3(0.1, -0.2, 0.3))
        #expect(sample.deviceTimestampNs == 7)
        #expect(sample.arrivalTime == arrival)
    }

    @Test func unknownSourceIsKept() {
        #expect(DATMotionSource.gyroSample(timestampNs: 1, gyroscope: SIMD3(1, 0, 0), origin: .unknown,
                                           arrivalTime: arrival) != nil)
    }

    @Test func neuralBandAndMissingGyroAreDropped() {
        #expect(DATMotionSource.gyroSample(timestampNs: 1, gyroscope: SIMD3(1, 0, 0), origin: .neuralBand,
                                           arrivalTime: arrival) == nil)
        #expect(DATMotionSource.gyroSample(timestampNs: 1, gyroscope: nil, origin: .glasses,
                                           arrivalTime: arrival) == nil)
        #expect(DATMotionSource.gyroSample(timestampNs: 1, gyroscope: SIMD3(.nan, 0, 0), origin: .glasses,
                                           arrivalTime: arrival) == nil)
    }
}
