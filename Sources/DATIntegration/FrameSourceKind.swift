import Foundation

/// The Apple signing tier the app was built with (`FACETAG_SIGNING_TIER`, exposed to Swift
/// through the `FaceTagSigningTier` Info.plist key).
///
/// A free Personal Team cannot sign the Hotspot Configuration and Access Wi-Fi Information
/// entitlements, so the glasses camera stream (Wi-Fi only) is unavailable on `.personal`.
public enum SigningTier: String, Sendable, Equatable {
    case personal = "Personal"
    case paid = "Paid"

    public static let infoPlistKey = "FaceTagSigningTier"

    /// The tier of the running app. Unknown or missing values count as `.personal`, the
    /// tier that cannot stream the glasses camera.
    public static var current: SigningTier {
        tier(fromInfoPlistValue: Bundle.main.object(forInfoDictionaryKey: infoPlistKey) as? String)
    }

    public static func tier(fromInfoPlistValue value: String?) -> SigningTier {
        value.flatMap(SigningTier.init(rawValue:)) ?? .personal
    }
}

/// The link the SDK streams the glasses camera over. The Info.plist keys decide it (one key
/// set per build): Wi-Fi keys by default, External Accessory keys for the Bluetooth Classic
/// build (`FACETAG_BT_CLASSIC = YES`, Personal tier only).
public enum DATCameraLink: String, Sendable, Equatable {
    /// Wi-Fi (needs the Paid tier's Hotspot entitlement to work).
    case wifi
    /// Bluetooth Classic. Reported to work on a free team; UNVERIFIED on our hardware.
    case bluetoothClassic

    public static func link(tier: SigningTier, bluetoothClassic: Bool) -> DATCameraLink {
        tier == .personal && bluetoothClassic ? .bluetoothClassic : .wifi
    }

    /// The link this build declares.
    public static var current: DATCameraLink {
        link(tier: .current, bluetoothClassic: BuildFlags.bluetoothClassicEnabled)
    }
}

/// Build-time switches readable at runtime.
public enum BuildFlags {
    public static let bluetoothClassicKey = "FaceTagBluetoothClassic"

    /// True when the app was built with `FACETAG_BT_CLASSIC = YES`. On the Personal tier that
    /// declares the External Accessory keys (and drops the Wi-Fi ones), so the SDK streams the
    /// glasses camera over Bluetooth Classic. UNVERIFIED on our hardware.
    public static var bluetoothClassicEnabled: Bool {
        flag(fromInfoPlistValue: Bundle.main.object(forInfoDictionaryKey: bluetoothClassicKey) as? String)
    }

    public static func flag(fromInfoPlistValue value: String?) -> Bool {
        value?.uppercased() == "YES"
    }
}

/// Where the face pipeline's frames come from (Phase 0 / Gate 1 owner decision "option 2").
public enum FrameSourceKind: String, Sendable, CaseIterable, Equatable {
    /// The iPhone's own camera (`PhoneCamera.PhoneCameraFrameSource`). Default on the Personal tier.
    case phoneCamera
    /// The glasses camera (`DATFrameSource`), over Wi-Fi on Paid or Bluetooth Classic on a
    /// Personal Bluetooth Classic build. Default on both.
    case glassesCamera
    /// MockDeviceKit's simulated Ray-Ban Display camera (DEBUG builds only).
    case mockGlasses

    /// Paid → glasses camera (Wi-Fi). Personal + Bluetooth Classic build → glasses camera
    /// (Bluetooth Classic). Personal otherwise → iPhone camera.
    public static func defaultKind(for tier: SigningTier, bluetoothClassic: Bool = false) -> FrameSourceKind {
        switch tier {
        case .paid: .glassesCamera
        case .personal: bluetoothClassic ? .glassesCamera : .phoneCamera
        }
    }

    /// The default for the running build.
    public static var defaultForCurrentBuild: FrameSourceKind {
        defaultKind(for: .current, bluetoothClassic: BuildFlags.bluetoothClassicEnabled)
    }

    /// Whether frames come from a DAT camera capability (real or simulated glasses).
    public var usesDATCamera: Bool { self != .phoneCamera }

    public var displayName: String {
        switch self {
        case .phoneCamera: "iPhone camera"
        case .glassesCamera: "Glasses camera"
        case .mockGlasses: "Simulated glasses"
        }
    }
}
