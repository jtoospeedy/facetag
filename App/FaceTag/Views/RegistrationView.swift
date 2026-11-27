import SwiftUI

/// Registers FaceTag with the Meta AI app (required before any glasses session).
struct RegistrationView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("FaceTag needs to be registered with the Meta AI app before it can use your glasses' camera and display.")
                    LabeledContent("Status", value: model.session.registration.rawValue.capitalized)
                    if let error = model.session.lastError {
                        Text(error).foregroundStyle(.red)
                    }
                    if let error = model.sdkConfigurationError {
                        Text("SDK configuration failed: \(error)").foregroundStyle(.red)
                    }
                }

                Section("Before you register") {
                    Text("1. Put the glasses on.")
                    Text("2. Meta AI app → Settings → App Info → tap the App version 5 times.")
                    Text("3. Turn on Developer Mode, tap Enable, then install the toolkit on the glasses.")
                    Text("Only one Developer Mode app can be registered at a time; FaceTag replaces any other.")
                        .font(.footnote).foregroundStyle(.secondary)
                }

                Section {
                    Button("Register with Meta AI") {
                        Task { await model.session.startRegistration() }
                    }
                    .disabled(model.session.registration == .registering)
                    Button("Not now", role: .cancel) {
                        model.registrationDeferred = true
                        dismiss()
                    }
                }
            }
            .navigationTitle("Connect glasses")
        }
    }
}
