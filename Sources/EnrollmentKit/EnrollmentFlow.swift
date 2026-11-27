import FaceTagCore
import Foundation

/// One face template offered for enrollment (a gated live frame or an accepted photo).
public struct EnrollmentCandidate: Sendable, Equatable, Identifiable {
    public let id: UUID
    /// "Frame 2", "Photo 4", for the review list.
    public let label: String
    public let embedding: FaceEmbedding
    /// Vision capture quality, used to keep the best when more than 5 pass.
    public let captureQuality: Float

    public init(id: UUID = UUID(), label: String, embedding: FaceEmbedding, captureQuality: Float) {
        self.id = id
        self.label = label
        self.embedding = embedding
        self.captureQuality = captureQuality
    }
}

/// A frame or photo that was not usable, with the reason shown to the person.
public struct EnrollmentRejection: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let label: String
    public let reason: String

    public init(id: UUID = UUID(), label: String, reason: String) {
        self.id = id
        self.label = label
        self.reason = reason
    }
}

/// The new captures look like someone already enrolled.
public struct DuplicateMatch: Sendable, Equatable {
    public let person: EnrolledPerson
    /// Mean, over the selected captures, of each capture's best cosine to `person`.
    public let similarity: Float
}

/// Why the enrollment flow refused a step.
public enum EnrollmentFlowError: Error, Equatable, CustomStringConvertible {
    case nameRequired
    case consentRequired
    case notCapturing
    case notEnoughCaptures(have: Int, need: Int)
    case alreadyFinished

    public var description: String {
        switch self {
        case .nameRequired: "Type the person's name first."
        case .consentRequired: "The person has to read the statement and tap “I consent” first."
        case .notCapturing: "Choose live capture or photos first."
        case .notEnoughCaptures(let have, let need): "Only \(have) usable \(have == 1 ? "capture" : "captures"); at least \(need) are needed."
        case .alreadyFinished: "This enrollment is already finished."
        }
    }
}

/// The enrollment state machine: consent → source → capture → review → saved.
///
/// Pure logic, no UI and no camera. **Consent always comes first**: no source can be
/// chosen and no candidate added until the person has typed their name and confirmed
/// `ConsentStatement`. Every saved person carries a `ConsentRecord` built from that step.
public struct EnrollmentFlow: Sendable, Equatable {
    public enum Source: String, Sendable, Equatable {
        case live
        case photos
    }

    public enum Step: Sendable, Equatable {
        /// Reading the statement and typing the name.
        case consent
        /// Consented; choosing live capture or photos.
        case chooseSource
        /// Collecting candidates.
        case capturing(Source)
        /// Capture finished; checking and saving.
        case review
        case saved(personID: UUID)
        case cancelled
    }

    public private(set) var step: Step = .consent
    /// The name the person types themselves (stored in the consent record).
    public private(set) var typedName = ""
    /// The name shown on the glasses. Defaults to the typed name; the owner may shorten it
    /// (e.g. to a first name) until consent is confirmed.
    public private(set) var displayName = ""
    public private(set) var displayNameEdited = false
    public private(set) var consentedAt: Date?
    public private(set) var candidates: [EnrollmentCandidate] = []
    public private(set) var rejections: [EnrollmentRejection] = []

    /// Keep at most this many templates (Phase 0 answer 20).
    public static let maxTemplates = EnrollmentConstants.framesToCapture
    /// Need at least this many (Phase 0 answer 20).
    public static let minTemplates = EnrollmentConstants.minimumFrames

    public init() {}

    // MARK: - Consent

    public mutating func setTypedName(_ name: String) {
        guard step == .consent else { return }
        typedName = name
        if !displayNameEdited { displayName = Self.trimmed(name) }
    }

    /// The owner's shorter name for the glasses (e.g. first name). Locked after consent.
    public mutating func setDisplayName(_ name: String) {
        guard step == .consent else { return }
        displayName = name
        displayNameEdited = !Self.trimmed(name).isEmpty && Self.trimmed(name) != Self.trimmed(typedName)
    }

    /// True when "I consent" may be tapped.
    public var canConsent: Bool {
        step == .consent && !Self.trimmed(typedName).isEmpty
    }

    /// The person tapped "I consent" after reading `ConsentStatement.text`.
    public mutating func confirmConsent(at date: Date = Date()) throws(EnrollmentFlowError) {
        guard step == .consent else { throw .alreadyFinished }
        guard canConsent else { throw .nameRequired }
        typedName = Self.trimmed(typedName)
        displayName = Self.trimmed(displayName).isEmpty ? typedName : Self.trimmed(displayName)
        consentedAt = date
        step = .chooseSource
    }

    // MARK: - Capture

    public mutating func chooseSource(_ source: Source) throws(EnrollmentFlowError) {
        guard consentedAt != nil else { throw .consentRequired }
        switch step {
        case .chooseSource, .capturing, .review:
            candidates = []
            rejections = []
            step = .capturing(source)
        case .consent: throw .consentRequired
        case .saved, .cancelled: throw .alreadyFinished
        }
    }

    public mutating func add(_ candidate: EnrollmentCandidate) throws(EnrollmentFlowError) {
        guard case .capturing = step else { throw consentedAt == nil ? .consentRequired : .notCapturing }
        candidates.append(candidate)
    }

    public mutating func reject(_ rejection: EnrollmentRejection) throws(EnrollmentFlowError) {
        guard case .capturing = step else { throw consentedAt == nil ? .consentRequired : .notCapturing }
        rejections.append(rejection)
    }

    /// Capture is over (target reached, timed out, or photos processed).
    public mutating func finishCapture() throws(EnrollmentFlowError) {
        guard case .capturing = step else { throw .notCapturing }
        step = .review
    }

    /// Back to choosing a source (e.g. to try photos after a failed live capture).
    public mutating func restartCapture() throws(EnrollmentFlowError) {
        guard consentedAt != nil else { throw .consentRequired }
        guard step != .cancelled, !isSaved else { throw .alreadyFinished }
        candidates = []
        rejections = []
        step = .chooseSource
    }

    public mutating func cancel() {
        guard !isSaved else { return }
        candidates = []
        rejections = []
        step = .cancelled
    }

    // MARK: - Review

    /// The candidates that would be saved: the best `maxTemplates` by capture quality, in
    /// capture order.
    public var selected: [EnrollmentCandidate] {
        guard candidates.count > Self.maxTemplates else { return candidates }
        let keep = Set(candidates.enumerated()
            .sorted { $0.element.captureQuality != $1.element.captureQuality
                ? $0.element.captureQuality > $1.element.captureQuality
                : $0.offset < $1.offset }
            .prefix(Self.maxTemplates)
            .map(\.element.id))
        return candidates.filter { keep.contains($0.id) }
    }

    public var canSave: Bool {
        step == .review && selected.count >= Self.minTemplates
    }

    /// The enrolled person most similar to the selected captures, if similar enough
    /// (`threshold`) to probably be the same person.
    public func duplicateCheck(against people: [EnrolledPerson],
                               threshold: Float = RecognitionConstants.similarityThreshold) -> DuplicateMatch? {
        let chosen = selected
        guard !chosen.isEmpty else { return nil }
        let scored = people.compactMap { person -> DuplicateMatch? in
            let bests = chosen.map { candidate in
                person.embeddings.compactMap { candidate.embedding.cosineSimilarity(with: $0) }.max() ?? -1
            }
            let mean = bests.reduce(0, +) / Float(bests.count)
            return mean >= threshold ? DuplicateMatch(person: person, similarity: mean) : nil
        }
        return scored.max { $0.similarity < $1.similarity }
    }

    /// The new person and their consent record.
    public func makePerson(personID: UUID = UUID(), now: Date = Date()) throws(EnrollmentFlowError) -> EnrolledPerson {
        try checkSavable()
        let chosen = selected
        let consent = ConsentRecord(personID: personID, typedName: typedName, consentedAt: consentedAt ?? now,
                                    capturedFrameCount: chosen.count)
        return EnrolledPerson(identity: Identity(id: personID, displayName: displayName),
                              embeddings: chosen.map(\.embedding), consent: consent, enrolledAt: now)
    }

    /// `existing` with these captures added: the new selected captures first, then the
    /// existing embeddings, up to `maxTemplates`. The consent record is replaced by this
    /// enrollment's (the person just consented again).
    public func merged(into existing: EnrolledPerson, now: Date = Date()) throws(EnrollmentFlowError) -> EnrolledPerson {
        try checkSavable()
        let fresh = selected.map(\.embedding)
        let embeddings = Array((fresh + existing.embeddings).prefix(Self.maxTemplates))
        let consent = ConsentRecord(personID: existing.id, typedName: typedName, consentedAt: consentedAt ?? now,
                                    capturedFrameCount: fresh.count)
        return EnrolledPerson(identity: existing.identity, embeddings: embeddings, consent: consent,
                              enrolledAt: existing.enrolledAt)
    }

    public mutating func markSaved(personID: UUID) {
        step = .saved(personID: personID)
        candidates = []
    }

    private func checkSavable() throws(EnrollmentFlowError) {
        guard consentedAt != nil else { throw .consentRequired }
        guard selected.count >= Self.minTemplates else {
            throw .notEnoughCaptures(have: selected.count, need: Self.minTemplates)
        }
    }

    private var isSaved: Bool {
        if case .saved = step { return true }
        return false
    }

    private static func trimmed(_ s: String) -> String {
        s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
