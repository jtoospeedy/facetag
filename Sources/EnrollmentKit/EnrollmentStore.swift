import FaceTagCore
import Foundation
import LocalAuthentication
import Security

/// One enrolled friend: their name, every enrollment embedding, and their consent record.
public struct EnrolledPerson: Codable, Sendable, Equatable, Identifiable {
    public let identity: Identity
    /// 3–5 L2-normalized embeddings (Phase 0 answer 20).
    public var embeddings: [FaceEmbedding]
    public let consent: ConsentRecord
    public let enrolledAt: Date

    public var id: UUID { identity.id }

    public init(identity: Identity, embeddings: [FaceEmbedding], consent: ConsentRecord, enrolledAt: Date) {
        self.identity = identity
        self.embeddings = embeddings
        self.consent = consent
        self.enrolledAt = enrolledAt
    }

    /// What the matcher needs.
    public var template: IdentityTemplate {
        IdentityTemplate(identity: identity, embeddings: embeddings)
    }
}

/// Storage for enrolled people. Nothing here ever holds a camera frame.
public protocol EnrollmentStoring: Sendable {
    func allPeople() throws -> [EnrolledPerson]
    func save(_ person: EnrolledPerson) throws
    /// Deletes the person and their consent record.
    func delete(personID: UUID) throws
    /// Deletes every person and the whole consent log.
    func wipeAll() throws
}

/// Why the enrollment store refused or failed an operation.
public enum EnrollmentStoreError: Error, Equatable, CustomStringConvertible {
    /// The person's display name is empty or only whitespace.
    case emptyName
    /// A person needs 3–5 embeddings (Phase 0 answers 20 and 24).
    case wrongEmbeddingCount(Int)
    /// Every embedding must be `RecognitionConstants.embeddingDimension` long.
    case wrongEmbeddingDimension(Int)
    /// Every embedding must be L2-normalized.
    case embeddingNotNormalized(norm: Float)
    /// The consent record must belong to this person and name the person who agreed.
    case invalidConsent(String)
    /// A Keychain call failed with this `OSStatus`.
    case keychain(operation: String, status: OSStatus)
    /// A stored item could not be decoded.
    case corruptItem(account: String)
    /// The person could not be encoded.
    case encodingFailed(String)

    public var description: String {
        switch self {
        case .emptyName: "The person's name is empty."
        case .wrongEmbeddingCount(let n):
            "A person needs \(EnrollmentStore.embeddingCountRange.lowerBound)–\(EnrollmentStore.embeddingCountRange.upperBound) face templates, got \(n)."
        case .wrongEmbeddingDimension(let d):
            "Face templates must have \(RecognitionConstants.embeddingDimension) values, got \(d)."
        case .embeddingNotNormalized(let norm): "Face template is not unit length (norm \(norm))."
        case .invalidConsent(let reason): "Consent record is invalid: \(reason)"
        case .keychain(let operation, let status):
            "Keychain \(operation) failed (\(status): \(SecCopyErrorMessageString(status, nil) as String? ?? "unknown"))."
        case .corruptItem(let account): "Stored enrollment \(account) could not be read."
        case .encodingFailed(let reason): "Could not encode the enrollment: \(reason)"
        }
    }
}

/// Keychain-backed enrollment store.
///
/// Each person is one generic-password item: service `service`, account = person UUID,
/// value = JSON of `EnrolledPerson` (identity, 3–5 embeddings, consent record, date).
/// Items are `kSecAttrAccessibleWhenUnlockedThisDeviceOnly` and never synchronizable, so
/// they never leave this iPhone, not even through iCloud Keychain or a backup restore to
/// another device (Phase 0 answer 26). No camera frame is ever stored.
public final class EnrollmentStore: EnrollmentStoring {
    /// Keychain service for enrollment items.
    public static let keychainService = "com.jordanlee.facetag.enrollment"
    /// `kSecAttrAccessibleWhenUnlockedThisDeviceOnly`: no backup migration, no iCloud.
    public static var keychainAccessibility: CFString { kSecAttrAccessibleWhenUnlockedThisDeviceOnly }
    /// Allowed number of embeddings per person.
    public static let embeddingCountRange = EnrollmentConstants.minimumFrames...EnrollmentConstants.framesToCapture
    /// How far an embedding's norm may drift from 1 (Float rounding through JSON).
    public static let normTolerance: Float = 1e-3

    public let service: String

    public init(service: String = EnrollmentStore.keychainService) {
        self.service = service
    }

    /// Everyone enrolled, sorted by name.
    public func allPeople() throws -> [EnrolledPerson] {
        var query = baseQuery()
        query[kSecMatchLimit] = kSecMatchLimitAll
        query[kSecReturnAttributes] = true
        query[kSecReturnData] = true
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess else { throw EnrollmentStoreError.keychain(operation: "read", status: status) }
        guard let items = result as? [[CFString: Any]] else { return [] }
        let decoder = JSONDecoder()
        let people = try items.map { item -> EnrolledPerson in
            let account = item[kSecAttrAccount] as? String ?? "?"
            guard let data = item[kSecValueData] as? Data,
                  let person = try? decoder.decode(EnrolledPerson.self, from: data) else {
                throw EnrollmentStoreError.corruptItem(account: account)
            }
            return person
        }
        return people.sorted {
            let order = $0.identity.displayName.localizedCaseInsensitiveCompare($1.identity.displayName)
            return order == .orderedSame ? $0.id.uuidString < $1.id.uuidString : order == .orderedAscending
        }
    }

    /// Adds the person, or replaces their stored item if they are already enrolled.
    public func save(_ person: EnrolledPerson) throws {
        try Self.validate(person)
        let data: Data
        do {
            data = try JSONEncoder().encode(person)
        } catch {
            throw EnrollmentStoreError.encodingFailed(error.localizedDescription)
        }
        let query = itemQuery(account: person.id.uuidString)
        let update: [CFString: Any] = [
            kSecValueData: data,
            kSecAttrAccessible: Self.keychainAccessibility,
        ]
        let status = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        switch status {
        case errSecSuccess:
            return
        case errSecItemNotFound:
            var add = query
            add.merge(update) { _, new in new }
            let addStatus = SecItemAdd(add as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                throw EnrollmentStoreError.keychain(operation: "add", status: addStatus)
            }
        default:
            throw EnrollmentStoreError.keychain(operation: "update", status: status)
        }
    }

    /// Deletes the person and their consent record. Deleting someone who isn't stored is
    /// not an error.
    public func delete(personID: UUID) throws {
        let status = SecItemDelete(itemQuery(account: personID.uuidString) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw EnrollmentStoreError.keychain(operation: "delete", status: status)
        }
    }

    /// Deletes every person and the whole consent log (every item under `service`).
    public func wipeAll() throws {
        var query = baseQuery()
        // Catch any item under this service, even one that somehow became synchronizable.
        query[kSecAttrSynchronizable] = kSecAttrSynchronizableAny
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw EnrollmentStoreError.keychain(operation: "wipe", status: status)
        }
    }

    /// Checks a person before it is written (Phase 0 answers 20, 24, 25).
    public static func validate(_ person: EnrolledPerson) throws(EnrollmentStoreError) {
        guard !person.identity.displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .emptyName
        }
        guard embeddingCountRange.contains(person.embeddings.count) else {
            throw .wrongEmbeddingCount(person.embeddings.count)
        }
        for embedding in person.embeddings {
            guard embedding.dimension == RecognitionConstants.embeddingDimension else {
                throw .wrongEmbeddingDimension(embedding.dimension)
            }
            let norm = embedding.vector.reduce(Float(0)) { $0 + $1 * $1 }.squareRoot()
            guard abs(norm - 1) <= normTolerance else { throw .embeddingNotNormalized(norm: norm) }
        }
        let consent = person.consent
        guard consent.personID == person.id else {
            throw .invalidConsent("it belongs to a different person")
        }
        guard !consent.typedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw .invalidConsent("no typed name")
        }
        guard !consent.statementVersion.isEmpty, !consent.statementSHA256.isEmpty else {
            throw .invalidConsent("no consent statement version or hash")
        }
    }

    // MARK: - Queries

    private func baseQuery() -> [CFString: Any] {
        [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecUseDataProtectionKeychain: true,
        ]
    }

    private func itemQuery(account: String) -> [CFString: Any] {
        var query = baseQuery()
        query[kSecAttrAccount] = account
        query[kSecAttrSynchronizable] = false
        return query
    }
}

/// Asks the owner for Face ID or passcode before deleting a person or wiping everything.
public protocol OwnerAuthenticating: Sendable {
    func authenticate(reason: String) async throws
}

/// Why the owner check failed.
public enum OwnerAuthenticationError: Error, Equatable, CustomStringConvertible {
    /// The phone has no passcode, or LocalAuthentication can't run.
    case unavailable(String)
    /// The owner cancelled the prompt.
    case cancelled
    /// Face ID / passcode did not succeed.
    case failed(String)

    public var description: String {
        switch self {
        case .unavailable(let reason): "Face ID or passcode is not available: \(reason)"
        case .cancelled: "Cancelled."
        case .failed(let reason): "Authentication failed: \(reason)"
        }
    }
}

/// The slice of `LAContext` the authenticator needs, so tests can substitute it.
public protocol OwnerAuthenticationContext: Sendable {
    func canEvaluate() -> (Bool, Error?)
    func evaluate(reason: String) async throws -> Bool
}

/// `LAContext` with `.deviceOwnerAuthentication` (Face ID, falling back to the passcode).
public struct SystemOwnerAuthenticationContext: OwnerAuthenticationContext {
    public init() {}

    public func canEvaluate() -> (Bool, Error?) {
        var error: NSError?
        let ok = LAContext().canEvaluatePolicy(.deviceOwnerAuthentication, error: &error)
        return (ok, error)
    }

    public func evaluate(reason: String) async throws -> Bool {
        try await LAContext().evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)
    }
}

/// LocalAuthentication-based owner check (`.deviceOwnerAuthentication`), required before
/// deleting a person or wiping everything (Phase 0 answer 26). Recognition never asks.
public final class DeviceOwnerAuthenticator: OwnerAuthenticating {
    private let makeContext: @Sendable () -> any OwnerAuthenticationContext

    public init(context: @escaping @Sendable () -> any OwnerAuthenticationContext = { SystemOwnerAuthenticationContext() }) {
        self.makeContext = context
    }

    public func authenticate(reason: String) async throws {
        let context = makeContext()
        let (available, availabilityError) = context.canEvaluate()
        guard available else {
            throw OwnerAuthenticationError.unavailable(availabilityError?.localizedDescription ?? "unknown")
        }
        do {
            guard try await context.evaluate(reason: reason) else {
                throw OwnerAuthenticationError.failed("not confirmed")
            }
        } catch let error as OwnerAuthenticationError {
            throw error
        } catch let error as LAError where [.userCancel, .appCancel, .systemCancel].contains(error.code) {
            throw OwnerAuthenticationError.cancelled
        } catch {
            throw OwnerAuthenticationError.failed(error.localizedDescription)
        }
    }
}
