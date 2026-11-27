import FaceTagCore
import SwiftUI
import UIKit

/// `ScreenControlling` for the real phone: the foreground window scene's screen
/// (`UIScreen.main` is deprecated) and the app's idle timer.
@MainActor
final class UIKitScreen: ScreenControlling {
    private var screen: UIScreen? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.screen
            ?? UIApplication.shared.connectedScenes.compactMap { ($0 as? UIWindowScene)?.screen }.first
    }

    var brightness: Double {
        get { Double(screen?.brightness ?? 0.5) }
        set { screen?.brightness = CGFloat(newValue) }
    }

    var isIdleTimerDisabled: Bool {
        get { UIApplication.shared.isIdleTimerDisabled }
        set { UIApplication.shared.isIdleTimerDisabled = newValue }
    }
}

/// Dimmed keep-alive mode: a black screen at minimum brightness while the live session
/// keeps running (backgrounding the app would kill the glasses stream). A faint status line
/// shows the stream rate and faces in view. Tap or swipe to exit. Leaving the foreground
/// restores brightness and exits.
struct KeepAliveView: View {
    let live: LiveSession
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var controller: KeepAliveController?

    /// Low-contrast grey: readable up close, nearly invisible otherwise.
    private static let statusColor = Color(white: 0.2)

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                Text(statusLine)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(Self.statusColor)
                    .padding(.bottom, 28)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { dismiss() }
        .gesture(DragGesture(minimumDistance: 30).onEnded { _ in dismiss() })
        .statusBarHidden(true)
        .persistentSystemOverlays(.hidden)
        .onAppear(perform: enter)
        .onDisappear { controller?.exit() }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active {
                controller?.appWillResignActive()
                dismiss()
            }
        }
    }

    private var statusLine: String {
        let fps = live.diagnostics().first { $0.0 == "srcFPS" }?.1 ?? "-"
        let faces = live.previewTracks.count
        return "\(fps) fps · \(faces) face\(faces == 1 ? "" : "s") · tap to wake"
    }

    private func enter() {
        let wasPreviewEnabled = live.previewEnabled
        let keepAlive = KeepAliveController(screen: UIKitScreen()) { [live] paused in
            live.previewEnabled = paused ? false : wasPreviewEnabled
        }
        keepAlive.enter()
        controller = keepAlive
    }
}
