import DATIntegration
import OverlayKit
import SwiftUI

@main
struct FaceTagApp: App {
    @State private var model: AppModel

    init() {
        #if DEBUG
        // Line-buffer stdout so FACETAG-* lines reach `devicectl … --console` as they happen,
        // not only when the buffer fills (a killed run would otherwise lose them).
        setvbuf(stdout, nil, _IOLBF, 0)
        #endif
        // Must run before anything else touches the DAT SDK.
        let configurationError = DATSessionManager.configureSDK()
        _model = State(initialValue: AppModel(sdkConfigurationError: configurationError))
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .onOpenURL { url in
                    // Only Meta AI callbacks (with `metaWearablesAction`) go to the SDK.
                    guard DATConfiguration.isWearablesCallback(url) else { return }
                    Task { await model.session.handleOpenURL(url) }
                }
                .task {
                    model.session.startObservingRegistration()
                    #if DEBUG
                    // Hands-free runs from the Mac (`devicectl … launch -- -FaceTagAutoStart <kind>`),
                    // so a live session can start and log FACETAG-STATS without anyone tapping.
                    if UserDefaults.standard.string(forKey: "FaceTagPacing") == "off" {
                        model.live.pacing = .gate3
                    }
                    if let raw = UserDefaults.standard.string(forKey: "FaceTagStrategy"),
                       let strategy = OverlayStrategyKind(rawValue: raw) {
                        model.live.strategy = strategy
                    }
                    if let raw = UserDefaults.standard.string(forKey: "FaceTagAutoStart"),
                       let kind = FrameSourceKind(rawValue: raw) {
                        print("FACETAG-LIVE|autoStart|kind=\(kind)")
                        await model.live.start(kind: kind)
                        if let raw = UserDefaults.standard.string(forKey: "FaceTagProbe"),
                           let probe = OverlayStrategyKind(rawValue: raw) {
                            try? await Task.sleep(for: .seconds(2))
                            await model.live.runLayoutProbe(probe)
                        }
                    }
                    #endif
                }
        }
    }
}
