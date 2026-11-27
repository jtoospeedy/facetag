import Foundation

/// The phone screen settings dimmed keep-alive mode changes. UIKit in the app
/// (`UIScreen.main.brightness`, `UIApplication.shared.isIdleTimerDisabled`); a fake in tests.
@MainActor
public protocol ScreenControlling: AnyObject {
    /// 0…1.
    var brightness: Double { get set }
    var isIdleTimerDisabled: Bool { get set }
}

/// Dimmed keep-alive mode: the app must stay in the foreground (backgrounding kills the
/// glasses stream), so instead of locking the phone the wearer dims it. Entering saves the
/// brightness and idle-timer setting, drops to minimum brightness, keeps the phone awake and
/// pauses the phone preview. Exiting, explicitly or because the app is leaving the
/// foreground, restores exactly what was there.
@MainActor
public final class KeepAliveController {
    /// Brightness while dimmed.
    public static let dimmedBrightness = 0.0

    public private(set) var isDimmed = false
    private let screen: any ScreenControlling
    private var saved: (brightness: Double, idleTimerDisabled: Bool)?
    /// Called with `true` on entering (pause the preview) and `false` on exiting.
    private let setPreviewPaused: (Bool) -> Void

    public init(screen: any ScreenControlling, setPreviewPaused: @escaping (Bool) -> Void = { _ in }) {
        self.screen = screen
        self.setPreviewPaused = setPreviewPaused
    }

    public func enter() {
        guard !isDimmed else { return }
        saved = (screen.brightness, screen.isIdleTimerDisabled)
        screen.brightness = Self.dimmedBrightness
        screen.isIdleTimerDisabled = true
        setPreviewPaused(true)
        isDimmed = true
    }

    public func exit() {
        guard isDimmed else { return }
        if let saved {
            screen.brightness = saved.brightness
            screen.isIdleTimerDisabled = saved.idleTimerDisabled
        }
        saved = nil
        setPreviewPaused(false)
        isDimmed = false
    }

    /// The app is leaving the foreground: restore everything (brightness is system-wide).
    public func appWillResignActive() {
        exit()
    }
}
