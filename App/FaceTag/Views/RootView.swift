import SwiftUI

struct RootView: View {
    @Environment(AppModel.self) private var model
    /// DEBUG launch arg `-FaceTagTab <live|enroll|people|calibrate|debug>` picks the first tab.
    @State private var tab = UserDefaults.standard.string(forKey: "FaceTagTab") ?? "live"

    var body: some View {
        TabView(selection: $tab) {
            LiveView()
                .tabItem { Label("Live", systemImage: "eyeglasses") }
                .tag("live")
            EnrollView()
                .tabItem { Label("Enroll", systemImage: "person.crop.circle.badge.plus") }
                .tag("enroll")
            PeopleView()
                .tabItem { Label("People", systemImage: "person.2") }
                .tag("people")
            CalibrateView()
                .tabItem { Label("Calibrate", systemImage: "scope") }
                .tag("calibrate")
            DebugView()
                .tabItem { Label("Debug", systemImage: "ladybug") }
                .tag("debug")
        }
        .fullScreenCover(isPresented: registrationBinding) {
            RegistrationView()
        }
    }

    private var registrationBinding: Binding<Bool> {
        Binding(
            get: { model.needsRegistration },
            set: { presented in if !presented { model.registrationDeferred = true } }
        )
    }
}

/// A plain note for screens whose features arrive at a later gate.
struct GateNote: View {
    let gate: Int
    let text: String

    var body: some View {
        Label {
            Text("Gate \(gate): \(text)")
        } icon: {
            Image(systemName: "hammer")
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}
