import EnrollmentKit
import FacePipelineKit
import FaceTagCore
import Foundation
import Observation
import PhotosUI
import SwiftUI

/// Drives one enrollment on the Enroll tab: consent, then live capture or photo import,
/// then review and save. All the rules live in `EnrollmentFlow` (EnrollmentKit); this type
/// runs the camera and photo work and keeps the UI state.
///
/// Photos and frames are held in memory only while they are processed. Only embeddings and
/// the consent record are saved.
@MainActor
@Observable
final class EnrollmentViewModel {
    private(set) var flow = EnrollmentFlow()
    private(set) var liveProgress: LiveEnrollmentCapture.Progress?
    private(set) var photoProgress: (done: Int, total: Int)?
    private(set) var isWorking = false
    var errorMessage: String?
    /// Set when the captures look like someone already enrolled; the view asks what to do.
    var pendingDuplicate: DuplicateMatch?
    private(set) var savedName: String?

    private var captureTask: Task<Void, Never>?

    // MARK: - Consent

    var typedName: String {
        get { flow.typedName }
        set { flow.setTypedName(newValue) }
    }

    var displayName: String {
        get { flow.displayName }
        set { flow.setDisplayName(newValue) }
    }

    func confirmConsent() {
        do {
            try flow.confirmConsent()
            errorMessage = nil
        } catch {
            errorMessage = error.description
        }
    }

    // MARK: - Live capture

    func startLiveCapture(model: AppModel) {
        guard model.live.isRunning else {
            errorMessage = "Start the live session on the Live tab first, then come back."
            return
        }
        do {
            try flow.chooseSource(.live)
        } catch {
            errorMessage = error.description
            return
        }
        errorMessage = nil
        isWorking = true
        liveProgress = LiveEnrollmentCapture.Progress(accepted: 0, examined: 0, lastRejection: nil)
        let frames = model.live.enrollmentTap.subscribe()
        let capture = LiveEnrollmentCapture(pipeline: model.enrollmentPipeline)
        let report: @Sendable (LiveEnrollmentCapture.Progress) -> Void = { [weak self] progress in
            Task { @MainActor in self?.liveProgress = progress }
        }
        captureTask = Task { [weak self] in
            let outcome = await capture.run(frames: frames, progress: report)
            self?.finishLiveCapture(outcome, model: model)
        }
    }

    private func finishLiveCapture(_ outcome: LiveEnrollmentCapture.Outcome, model: AppModel) {
        isWorking = false
        captureTask = nil
        guard case .capturing = flow.step else { return }   // cancelled meanwhile
        for (index, capture) in outcome.captures.enumerated() {
            try? flow.add(EnrollmentCandidate(label: "Frame \(index + 1)", embedding: capture.embedding,
                                              captureQuality: capture.quality.captureQuality))
        }
        switch outcome {
        case .completed: break
        case .timedOut(let captures):
            try? flow.reject(EnrollmentRejection(label: "Live capture",
                                                 reason: "Stopped after \(Int(EnrollmentConstants.liveCaptureTimeout)) s with \(captures.count) usable frames. Last issue: \(liveProgress?.lastRejection ?? "none")."))
        case .sourceEnded:
            try? flow.reject(EnrollmentRejection(label: "Live capture", reason: "The camera stopped."))
        case .cancelled:
            return
        }
        try? flow.finishCapture()
        checkForDuplicate(model: model)
    }

    // MARK: - Photos

    /// Photos picked from the photo library. Their bytes are read into memory only.
    func importPhotos(_ items: [PhotosPickerItem], model: AppModel) {
        let picked = Array(items.prefix(EnrollmentConstants.maxPhotosPerImport))
        runPhotoImport(model: model, count: picked.count) {
            var loaded: [(String, Data)] = []
            for (index, item) in picked.enumerated() {
                if let data = try? await item.loadTransferable(type: Data.self) {
                    loaded.append(("Photo \(index + 1)", data))
                } else {
                    loaded.append(("Photo \(index + 1)", Data()))
                }
            }
            return loaded
        }
    }

    /// Image files picked in Files (e.g. AirDropped). Read into memory, never copied.
    func importFiles(_ urls: [URL], model: AppModel) {
        let picked = Array(urls.prefix(EnrollmentConstants.maxPhotosPerImport))
        runPhotoImport(model: model, count: picked.count) {
            picked.map { url in
                let accessing = url.startAccessingSecurityScopedResource()
                defer { if accessing { url.stopAccessingSecurityScopedResource() } }
                return (url.lastPathComponent, (try? Data(contentsOf: url)) ?? Data())
            }
        }
    }

    private func runPhotoImport(model: AppModel, count: Int,
                                load: @escaping @MainActor () async -> [(String, Data)]) {
        guard count > 0 else { return }
        do {
            try flow.chooseSource(.photos)
        } catch {
            errorMessage = error.description
            return
        }
        errorMessage = nil
        isWorking = true
        photoProgress = (0, count)
        let processor = PhotoEnrollmentProcessor(pipeline: model.enrollmentPipeline)
        captureTask = Task { [weak self] in
            let photos = await load()
            for (index, photo) in photos.enumerated() {
                if Task.isCancelled { break }
                let result = await processor.process(imageData: photo.1, label: photo.0, sequence: UInt64(index))
                guard let self else { return }
                switch result.outcome {
                case .accepted(let embedding, let quality):
                    try? self.flow.add(EnrollmentCandidate(label: result.label, embedding: embedding,
                                                           captureQuality: quality.captureQuality))
                case .rejected(let reason):
                    try? self.flow.reject(EnrollmentRejection(label: result.label, reason: reason))
                }
                self.photoProgress = (index + 1, photos.count)
            }
            guard let self, case .capturing = self.flow.step else { return }
            self.isWorking = false
            self.captureTask = nil
            try? self.flow.finishCapture()
            self.checkForDuplicate(model: model)
        }
    }

    // MARK: - Review

    private func checkForDuplicate(model: AppModel) {
        guard flow.canSave, let people = try? model.enrollmentStore.allPeople() else { return }
        pendingDuplicate = flow.duplicateCheck(against: people)
    }

    /// Saves a new person (when there's no duplicate warning, or the owner chose a new person).
    func save(model: AppModel) {
        do {
            let person = try flow.makePerson()
            try model.enrollmentStore.save(person)
            finishSave(person, model: model)
        } catch {
            errorMessage = (error as? CustomStringConvertible)?.description ?? error.localizedDescription
        }
    }

    /// Adds these captures to the person they look like.
    func addToExisting(_ match: DuplicateMatch, model: AppModel) {
        do {
            let person = try flow.merged(into: match.person)
            try model.enrollmentStore.save(person)
            finishSave(person, model: model)
        } catch {
            errorMessage = (error as? CustomStringConvertible)?.description ?? error.localizedDescription
        }
    }

    private func finishSave(_ person: EnrolledPerson, model: AppModel) {
        model.refreshTemplates()
        flow.markSaved(personID: person.id)
        savedName = person.identity.displayName
        pendingDuplicate = nil
        errorMessage = nil
    }

    func tryAgain() {
        captureTask?.cancel()
        captureTask = nil
        isWorking = false
        try? flow.restartCapture()
        liveProgress = nil
        photoProgress = nil
        pendingDuplicate = nil
    }

    func cancel() {
        captureTask?.cancel()
        captureTask = nil
        isWorking = false
        flow.cancel()
        pendingDuplicate = nil
    }

    func startOver() {
        cancel()
        flow = EnrollmentFlow()
        liveProgress = nil
        photoProgress = nil
        savedName = nil
        errorMessage = nil
    }
}
