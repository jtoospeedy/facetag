import FaceTagCore
import Foundation
import MWDATCamera
import MWDATCore
import MWDATDisplay
import MWDATMotion

/// Failures FaceTag's own DAT code reports (SDK errors are mapped into these or into text).
public enum DATIntegrationError: Error, Equatable, Sendable, CustomStringConvertible, LocalizedError {
    /// FaceTag is not registered with the Meta AI app.
    case notRegistered
    /// No display-capable glasses became available in time.
    case noGlassesFound
    /// A step did not finish in time.
    case timeout(String)
    /// The SDK refused a session-level call. Carries FaceTag's user-facing text.
    case session(String)
    /// The session stopped before it reached `.started`.
    case sessionStoppedWhileStarting
    /// The glasses app needs an update (FaceTag opened the Meta AI update screen).
    case glassesAppUpdateRequired
    /// The glasses camera capability is not attached (Personal tier, or no session).
    case cameraNotAttached
    /// The motion capability is not attached.
    case motionNotAttached
    /// The in-stream photo could not be captured.
    case photoCaptureFailed(String)
    /// The display is not running.
    case displayNotRunning

    public var description: String {
        switch self {
        case .notRegistered: "FaceTag isn't registered with the Meta AI app yet. Register first."
        case .noGlassesFound: "No Meta Ray-Ban Display glasses found. Check they're on, worn, and connected in the Meta AI app."
        case .timeout(let step): "Timed out while \(step)."
        case .session(let text): text
        case .sessionStoppedWhileStarting: "The glasses session stopped while starting."
        case .glassesAppUpdateRequired: "The toolkit on the glasses needs an update. FaceTag opened the Meta AI app to install it."
        case .cameraNotAttached: "The glasses camera isn't attached to the session."
        case .motionNotAttached: "Glasses motion isn't attached to the session."
        case .photoCaptureFailed(let reason): "In-stream photo failed: \(reason)"
        case .displayNotRunning: "The glasses display isn't running."
        }
    }

    public var errorDescription: String? { description }
}

/// User-facing text for SDK errors: the SDK's own description, plus what to do about it.
public enum DATErrorText {
    public static func message(for error: DeviceSessionError) -> String {
        let hint: String? = switch error {
        case .noEligibleDevice: "No eligible glasses. Make sure the Ray-Ban Display glasses are on and connected in Meta AI."
        case .sessionAlreadyExists: "Another session is already running on the glasses."
        case .thermalCritical, .thermalEmergency: "The glasses are too hot. Let them cool down."
        case .batteryCritical: "The glasses battery is too low. Charge them."
        case .peakPowerShutdown: "The glasses hit their power limit. Try again shortly."
        case .datAppOnTheGlassesUpdateRequired: "The toolkit on the glasses needs an update (opening Meta AI)."
        case .notRegistered: "FaceTag isn't registered with Meta AI. Register again."
        case .insufficientSDKVersion: "This FaceTag build's SDK is too old for the glasses. Rebuild with a newer SDK."
        case .dwaOutOfStuRange: nil  // Non-blocking compatibility warning.
        default: nil
        }
        return compose(hint: hint, sdk: error.localizedDescription)
    }

    public static func message(for error: StreamError, tier: SigningTier = .current) -> String {
        let hint: String? = switch error {
        case .deviceNotConnected:
            tier == .personal
                ? "The glasses camera needs Wi-Fi, which a free Apple team can't sign (Paid tier only). FaceTag uses the iPhone camera instead."
                : "The phone isn't on the glasses' Wi-Fi. Allow Local Network access and join the glasses' network."
        case .permissionDenied: "Camera permission was denied in the Meta AI app."
        case .hingesClosed: "Open the glasses arms and put them on."
        case .thermalHot: "The glasses are too hot to stream. Let them cool down."
        case .batteryLow: "The glasses battery is too low to stream."
        case .peakPowerLimit: "The glasses hit their power limit. Try again shortly."
        case .timeout: "The glasses camera didn't respond in time."
        default: nil
        }
        return compose(hint: hint, sdk: error.localizedDescription)
    }

    public static func message(for error: DisplayError) -> String {
        let hint: String? = switch error {
        case .deviceDisconnected: "The glasses disconnected from the display session."
        default: nil
        }
        return compose(hint: hint, sdk: error.description)
    }

    public static func message(for error: MotionError) -> String {
        let hint: String? = switch error {
        case .sensorUnavailable: "Glasses motion isn't available (it's experimental; it may need enabling for the project in the Wearables Developer Center). Overlay falls back to tracker prediction."
        case .deviceDisconnected: "The glasses disconnected."
        case .capabilityClosed: nil
        @unknown default: nil
        }
        return compose(hint: hint, sdk: error.description)
    }

    static func compose(hint: String?, sdk: String) -> String {
        guard let hint else { return sdk }
        return sdk.isEmpty ? hint : "\(hint) (\(sdk))"
    }
}
