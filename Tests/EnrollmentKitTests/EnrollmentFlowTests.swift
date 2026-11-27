import EnrollmentKit
import FaceTagCore
import Foundation
import LocalAuthentication
import Testing

/// A unit vector along `axis`, nudged by `noise` on the next axis (cosine ≈ 1 − noise²/2).
private func embedding(axis: Int, noise: Float = 0) -> FaceEmbedding {
    var v = [Float](repeating: 0, count: RecognitionConstants.embeddingDimension)
    v[axis] = 1
    v[(axis + 1) % v.count] = noise
    return FaceEmbedding(normalizing: v)!
}

private func candidate(_ label: String, axis: Int = 0, noise: Float = 0, quality: Float = 0.5) -> EnrollmentCandidate {
    EnrollmentCandidate(label: label, embedding: embedding(axis: axis, noise: noise), captureQuality: quality)
}

private func consented(_ name: String = "Riley Example", display: String? = nil) throws -> EnrollmentFlow {
    var flow = EnrollmentFlow()
    flow.setTypedName(name)
    if let display { flow.setDisplayName(display) }
    try flow.confirmConsent(at: Date(timeIntervalSince1970: 1_000))
    return flow
}

@Suite("Enrollment flow: consent first")
struct EnrollmentConsentTests {
    @Test func startsAtConsentAndNeedsATypedName() {
        var flow = EnrollmentFlow()
        #expect(flow.step == .consent)
        #expect(!flow.canConsent)
        flow.setTypedName("   ")
        #expect(!flow.canConsent)
        #expect(throws: EnrollmentFlowError.nameRequired) { try flow.confirmConsent() }
        #expect(flow.consentedAt == nil)
    }

    @Test func nothingCanHappenBeforeConsent() {
        var flow = EnrollmentFlow()
        flow.setTypedName("Riley")
        #expect(throws: EnrollmentFlowError.consentRequired) { try flow.chooseSource(.photos) }
        #expect(throws: EnrollmentFlowError.consentRequired) { try flow.add(candidate("Photo 1")) }
        #expect(throws: EnrollmentFlowError.consentRequired) { try flow.reject(EnrollmentRejection(label: "x", reason: "y")) }
        #expect(throws: EnrollmentFlowError.consentRequired) { try flow.restartCapture() }
        #expect(throws: EnrollmentFlowError.consentRequired) { _ = try flow.makePerson() }
        #expect(flow.candidates.isEmpty)
    }

    @Test func displayNameDefaultsToTypedNameAndCanBeShortenedBeforeConsent() throws {
        var flow = EnrollmentFlow()
        flow.setTypedName("Riley Example")
        #expect(flow.displayName == "Riley Example")
        flow.setDisplayName("Riley")
        flow.setTypedName("Riley Example ")          // editing the typed name keeps the shortening
        #expect(flow.displayName == "Riley")
        try flow.confirmConsent()
        #expect(flow.typedName == "Riley Example")   // trimmed
        flow.setDisplayName("Changed after consent")  // locked now
        flow.setTypedName("Someone else")
        #expect(flow.displayName == "Riley")
        #expect(flow.typedName == "Riley Example")
        #expect(flow.step == .chooseSource)
    }

    @Test func emptyDisplayNameFallsBackToTypedName() throws {
        let flow = try consented("Riley Example", display: "  ")
        #expect(flow.displayName == "Riley Example")
    }

    @Test func consentCanOnlyBeConfirmedOnce() throws {
        var flow = try consented()
        #expect(throws: EnrollmentFlowError.alreadyFinished) { try flow.confirmConsent() }
    }
}

@Suite("Enrollment flow: capture, review, save")
struct EnrollmentCaptureTests {
    @Test func needsAtLeastThreeCaptures() throws {
        var flow = try consented()
        try flow.chooseSource(.photos)
        try flow.add(candidate("Photo 1"))
        try flow.add(candidate("Photo 2"))
        try flow.finishCapture()
        #expect(flow.step == .review)
        #expect(!flow.canSave)
        #expect(throws: EnrollmentFlowError.notEnoughCaptures(have: 2, need: 3)) { _ = try flow.makePerson() }
    }

    @Test func keepsTheFiveBestByCaptureQualityInCaptureOrder() throws {
        var flow = try consented()
        try flow.chooseSource(.photos)
        let qualities: [Float] = [0.30, 0.90, 0.40, 0.80, 0.35, 0.70, 0.60]
        for (i, q) in qualities.enumerated() { try flow.add(candidate("Photo \(i + 1)", quality: q)) }
        try flow.finishCapture()
        #expect(flow.selected.map(\.label) == ["Photo 2", "Photo 3", "Photo 4", "Photo 6", "Photo 7"])
        #expect(flow.canSave)
    }

    @Test func threeToFiveAreAllKept() throws {
        var flow = try consented()
        try flow.chooseSource(.live)
        for i in 1...4 { try flow.add(candidate("Frame \(i)", quality: Float(i) / 10)) }
        try flow.finishCapture()
        #expect(flow.selected.count == 4)
    }

    @Test func savedPersonCarriesTheConsentRecordAndPassesStoreValidation() throws {
        var flow = try consented("Riley Example", display: "Riley")
        try flow.chooseSource(.photos)
        for i in 1...6 { try flow.add(candidate("Photo \(i)", noise: Float(i) / 100, quality: Float(i) / 10)) }
        try flow.finishCapture()
        let id = UUID()
        let now = Date(timeIntervalSince1970: 2_000)
        let person = try flow.makePerson(personID: id, now: now)
        #expect(person.id == id)
        #expect(person.identity.displayName == "Riley")
        #expect(person.embeddings.count == 5)
        #expect(person.enrolledAt == now)
        #expect(person.consent.personID == id)
        #expect(person.consent.typedName == "Riley Example")
        #expect(person.consent.consentedAt == Date(timeIntervalSince1970: 1_000))
        #expect(person.consent.statementVersion == ConsentStatement.version)
        #expect(person.consent.statementSHA256 == ConsentStatement.sha256Hex)
        #expect(person.consent.capturedFrameCount == 5)
        try EnrollmentStore.validate(person)
        flow.markSaved(personID: id)
        #expect(flow.step == .saved(personID: id))
    }

    @Test func cancelDropsEverything() throws {
        var flow = try consented()
        try flow.chooseSource(.live)
        try flow.add(candidate("Frame 1"))
        flow.cancel()
        #expect(flow.step == .cancelled)
        #expect(flow.candidates.isEmpty)
        #expect(throws: EnrollmentFlowError.alreadyFinished) { try flow.chooseSource(.photos) }
        #expect(throws: EnrollmentFlowError.notCapturing) { try flow.add(candidate("Frame 2")) }
    }

    @Test func tryAgainKeepsConsentAndClearsCaptures() throws {
        var flow = try consented()
        try flow.chooseSource(.live)
        try flow.add(candidate("Frame 1"))
        try flow.reject(EnrollmentRejection(label: "Live", reason: "timeout"))
        try flow.finishCapture()
        try flow.restartCapture()
        #expect(flow.step == .chooseSource)
        #expect(flow.candidates.isEmpty && flow.rejections.isEmpty)
        #expect(flow.consentedAt != nil)
        try flow.chooseSource(.photos)
        #expect(flow.step == .capturing(.photos))
    }

    @Test func captureCallsOutsideCapturingAreRefused() throws {
        var flow = try consented()
        #expect(throws: EnrollmentFlowError.notCapturing) { try flow.add(candidate("x")) }
        #expect(throws: EnrollmentFlowError.notCapturing) { try flow.finishCapture() }
    }
}

@Suite("Enrollment flow: duplicates")
struct EnrollmentDuplicateTests {
    private func person(_ name: String, axis: Int) -> EnrolledPerson {
        let id = UUID()
        return EnrolledPerson(identity: Identity(id: id, displayName: name),
                              embeddings: [embedding(axis: axis), embedding(axis: axis, noise: 0.1), embedding(axis: axis, noise: 0.2)],
                              consent: ConsentRecord(personID: id, typedName: name, consentedAt: Date(), capturedFrameCount: 3),
                              enrolledAt: Date(timeIntervalSince1970: 500))
    }

    private func reviewed(axis: Int) throws -> EnrollmentFlow {
        var flow = try consented()
        try flow.chooseSource(.photos)
        for i in 0..<3 { try flow.add(candidate("Photo \(i)", axis: axis, noise: Float(i) / 20)) }
        try flow.finishCapture()
        return flow
    }

    @Test func flagsTheMatchingPerson() throws {
        let sam = person("Sam", axis: 10)
        let jordan = person("Jordan", axis: 20)
        let flow = try reviewed(axis: 10)
        let match = try #require(flow.duplicateCheck(against: [jordan, sam]))
        #expect(match.person.id == sam.id)
        #expect(match.similarity > 0.95)
    }

    @Test func aNewFaceIsNotADuplicate() throws {
        let flow = try reviewed(axis: 30)
        #expect(flow.duplicateCheck(against: [person("Sam", axis: 10), person("Jordan", axis: 20)]) == nil)
        #expect(flow.duplicateCheck(against: []) == nil)
    }

    @Test func mergeKeepsIdentityPutsFreshCapturesFirstAndCapsAtFive() throws {
        let sam = person("Sam", axis: 10)
        let flow = try reviewed(axis: 10)
        let merged = try flow.merged(into: sam, now: Date())
        #expect(merged.id == sam.id)
        #expect(merged.identity == sam.identity)
        #expect(merged.enrolledAt == sam.enrolledAt)
        #expect(merged.embeddings.count == 5)
        #expect(Array(merged.embeddings.prefix(3)) == flow.selected.map(\.embedding))
        #expect(merged.consent.personID == sam.id)
        #expect(merged.consent.capturedFrameCount == 3)
        try EnrollmentStore.validate(merged)
    }
}

@Suite("Template cache")
struct TemplateCacheTests {
    @Test func refreshReloadsFromTheStore() throws {
        let store = EnrollmentStore(service: "com.jordanlee.facetag.tests.cache.\(UUID().uuidString)")
        defer { try? store.wipeAll() }
        let cache = TemplateCache()
        #expect(try cache.refresh(from: store) == 0)
        var flow = try consented("Ann")
        try flow.chooseSource(.photos)
        for i in 0..<3 { try flow.add(candidate("Photo \(i)", noise: Float(i) / 10)) }
        try flow.finishCapture()
        let person = try flow.makePerson()
        try store.save(person)
        #expect(try cache.refresh(from: store) == 1)
        #expect(cache.current.first?.identity.displayName == "Ann")
        #expect(cache.current.first?.embeddings.count == 3)
        try store.delete(personID: person.id)
        try cache.refresh(from: store)
        #expect(cache.current.isEmpty)
    }
}

@Suite("Owner authentication")
struct OwnerAuthenticationTests {
    private struct FakeContext: OwnerAuthenticationContext {
        var available = true
        var confirmed = true
        var errorCode: LAError.Code?

        func canEvaluate() -> (Bool, Error?) {
            (available, available ? nil : NSError(domain: "test", code: 1, userInfo: [NSLocalizedDescriptionKey: "no passcode"]))
        }

        func evaluate(reason: String) async throws -> Bool {
            if let errorCode { throw LAError(errorCode) }
            return confirmed
        }
    }

    @Test func succeeds() async throws {
        try await DeviceOwnerAuthenticator(context: { FakeContext() }).authenticate(reason: "test")
    }

    @Test func unavailableWithoutAPasscode() async {
        await #expect(throws: OwnerAuthenticationError.unavailable("no passcode")) {
            try await DeviceOwnerAuthenticator(context: { FakeContext(available: false) }).authenticate(reason: "test")
        }
    }

    @Test func cancelIsReportedAsCancelled() async {
        await #expect(throws: OwnerAuthenticationError.cancelled) {
            try await DeviceOwnerAuthenticator(context: { FakeContext(errorCode: .userCancel) }).authenticate(reason: "test")
        }
    }

    @Test func failureIsReported() async {
        await #expect {
            try await DeviceOwnerAuthenticator(context: { FakeContext(errorCode: .authenticationFailed) }).authenticate(reason: "test")
        } throws: { error in
            if case .failed = error as? OwnerAuthenticationError { return true }
            return false
        }
    }

    @Test func notConfirmedIsAFailure() async {
        await #expect {
            try await DeviceOwnerAuthenticator(context: { FakeContext(confirmed: false) }).authenticate(reason: "test")
        } throws: { error in
            error as? OwnerAuthenticationError == .failed("not confirmed")
        }
    }
}
