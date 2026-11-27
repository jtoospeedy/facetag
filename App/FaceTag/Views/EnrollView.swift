import EnrollmentKit
import FaceTagCore
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Enrollment: the person consents first, then 3–5 face templates come from live capture
/// or from photos. Only templates and the consent record are stored.
struct EnrollView: View {
    @Environment(AppModel.self) private var model
    @State private var vm = EnrollmentViewModel()
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var showingFileImporter = false

    var body: some View {
        NavigationStack {
            List {
                switch vm.flow.step {
                case .consent:
                    consentSection
                case .chooseSource:
                    consentedSummary
                    sourceSection
                case .capturing(let source):
                    consentedSummary
                    capturingSection(source)
                case .review:
                    consentedSummary
                    reviewSection
                case .saved:
                    savedSection
                case .cancelled:
                    Section {
                        Text("Cancelled. Nothing was saved.")
                        Button("Start over") { vm.startOver() }
                    }
                }
                if let error = vm.errorMessage {
                    Section { Text(error).font(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle("Enroll")
            .toolbar {
                if vm.flow.step != .consent, !isFinished {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", role: .cancel) { vm.cancel() }
                    }
                }
            }
            .fileImporter(isPresented: $showingFileImporter, allowedContentTypes: [.image],
                          allowsMultipleSelection: true) { result in
                if case .success(let urls) = result { vm.importFiles(urls, model: model) }
            }
            .onChange(of: pickerItems) { _, items in
                guard !items.isEmpty else { return }
                vm.importPhotos(items, model: model)
                pickerItems = []
            }
            .confirmationDialog(duplicateTitle, isPresented: duplicateBinding, titleVisibility: .visible) {
                if let match = vm.pendingDuplicate {
                    Button("Add to \(match.person.identity.displayName)") { vm.addToExisting(match, model: model) }
                    Button("Cancel enrollment", role: .cancel) { vm.cancel() }
                }
            } message: {
                Text("These captures match someone already enrolled. Add them to that person, or cancel.")
            }
        }
    }

    // MARK: - Steps

    private var consentSection: some View {
        @Bindable var vm = vm
        return Group {
            Section {
                Text("Hand the phone to the person being enrolled. They read this and type their own name.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            Section("Consent statement (v\(ConsentStatement.version))") {
                Text(ConsentStatement.text)
            }
            Section("Their name") {
                TextField("Typed by them", text: $vm.typedName)
                    .textContentType(.name)
                    .autocorrectionDisabled()
                TextField("Shown on the glasses (optional, e.g. first name)", text: $vm.displayName)
                    .autocorrectionDisabled()
            }
            Section {
                Button("I consent") { vm.confirmConsent() }
                    .disabled(!vm.flow.canConsent)
            }
        }
    }

    private var consentedSummary: some View {
        Section("Consent") {
            LabeledContent("Typed name", value: vm.flow.typedName)
            LabeledContent("On the glasses", value: vm.flow.displayName)
            if let date = vm.flow.consentedAt {
                LabeledContent("Consented", value: date.formatted(date: .abbreviated, time: .shortened))
            }
        }
    }

    private var sourceSection: some View {
        Section {
            Button("Capture live (\(EnrollmentConstants.framesToCapture) frames)") { vm.startLiveCapture(model: model) }
                .disabled(!model.live.isRunning)
            if !model.live.isRunning {
                Text("Live capture uses the running live session. Start it on the Live tab first.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
            PhotosPicker("Choose \(EnrollmentConstants.minimumFrames)–\(EnrollmentConstants.maxPhotosPerImport) photos",
                         selection: $pickerItems, maxSelectionCount: EnrollmentConstants.maxPhotosPerImport,
                         matching: .images)
            Button("Import photos from Files") { showingFileImporter = true }
        } header: {
            Text("Face templates from")
        } footer: {
            Text("Use clear photos of just this person, facing the camera. Photos are read in memory and never saved.")
        }
    }

    @ViewBuilder
    private func capturingSection(_ source: EnrollmentFlow.Source) -> some View {
        Section(source == .live ? "Capturing" : "Processing photos") {
            if source == .live, let progress = vm.liveProgress {
                ProgressView(value: Double(progress.accepted), total: Double(EnrollmentConstants.framesToCapture)) {
                    Text("\(progress.accepted) of \(EnrollmentConstants.framesToCapture) frames")
                }
                Text("Look at the camera and hold still for a few seconds.").font(.footnote)
                if let reason = progress.lastRejection {
                    Text(reason).font(.footnote).foregroundStyle(.secondary)
                }
            } else if let progress = vm.photoProgress {
                ProgressView(value: Double(progress.done), total: Double(max(progress.total, 1))) {
                    Text("\(progress.done) of \(progress.total) photos")
                }
            } else {
                ProgressView()
            }
        }
    }

    private var reviewSection: some View {
        let selected = Set(vm.flow.selected.map(\.id))
        return Group {
            Section("Usable (\(vm.flow.candidates.count))") {
                if vm.flow.candidates.isEmpty { Text("None.") }
                ForEach(vm.flow.candidates) { candidate in
                    HStack {
                        Image(systemName: selected.contains(candidate.id) ? "checkmark.circle.fill" : "circle")
                            .foregroundStyle(selected.contains(candidate.id) ? .green : .secondary)
                        Text(candidate.label)
                        Spacer()
                        Text(String(format: "quality %.2f", candidate.captureQuality))
                            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                }
            }
            if !vm.flow.rejections.isEmpty {
                Section("Not usable (\(vm.flow.rejections.count))") {
                    ForEach(vm.flow.rejections) { rejection in
                        VStack(alignment: .leading) {
                            Text(rejection.label)
                            Text(rejection.reason).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
                if vm.flow.canSave {
                    Button("Save \(vm.flow.displayName) (\(vm.flow.selected.count) templates)") {
                        if vm.pendingDuplicate == nil { vm.save(model: model) }
                    }
                } else {
                    Text("At least \(EnrollmentFlow.minTemplates) usable captures are needed.")
                        .foregroundStyle(.secondary)
                }
                Button("Try again") { vm.tryAgain() }
            }
        }
    }

    private var savedSection: some View {
        Section {
            Text("Saved \(vm.savedName ?? "them"). The live session recognises them from now on.")
            Button("Enroll someone else") { vm.startOver() }
        }
    }

    // MARK: - Helpers

    private var isFinished: Bool {
        switch vm.flow.step {
        case .saved, .cancelled: true
        default: false
        }
    }

    private var duplicateTitle: String {
        guard let match = vm.pendingDuplicate else { return "" }
        return String(format: "Looks like %@ (%.2f)", match.person.identity.displayName, match.similarity)
    }

    private var duplicateBinding: Binding<Bool> {
        Binding(get: { vm.pendingDuplicate != nil && vm.flow.step == .review },
                set: { if !$0 { vm.pendingDuplicate = nil } })
    }
}
