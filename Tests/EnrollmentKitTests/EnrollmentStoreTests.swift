import EnrollmentKit
import FaceTagCore
import Foundation
import Security
import Testing

/// Keychain tests. Each test uses its own throwaway service name, so the real enrollment
/// items (`EnrollmentStore.keychainService`) are never read or touched.
@Suite("EnrollmentStore (Keychain)", .serialized)
struct EnrollmentStoreTests {
    let service = "com.jordanlee.facetag.enrollment.tests.\(UUID().uuidString)"
    var store: EnrollmentStore { EnrollmentStore(service: service) }

    /// A unit vector of `RecognitionConstants.embeddingDimension` with a 1 at `hot`.
    static func embedding(_ hot: Int) -> FaceEmbedding {
        var raw = [Float](repeating: 0, count: RecognitionConstants.embeddingDimension)
        raw[hot % raw.count] = 1
        raw[(hot + 1) % raw.count] = 0.5
        return FaceEmbedding(normalizing: raw)!
    }

    static func person(_ name: String, embeddings count: Int = 5, seed: Int = 0,
                       consentFor otherID: UUID? = nil, typedName: String? = nil) -> EnrolledPerson {
        let identity = Identity(displayName: name)
        let consent = ConsentRecord(personID: otherID ?? identity.id, typedName: typedName ?? name,
                                    consentedAt: Date(timeIntervalSince1970: 1_800_000_000), capturedFrameCount: count)
        return EnrolledPerson(identity: identity, embeddings: (0..<count).map { embedding(seed + $0) },
                              consent: consent, enrolledAt: Date(timeIntervalSince1970: 1_800_000_100))
    }

    /// Runs `body` and always wipes this test's service afterwards.
    func withCleanStore(_ body: (EnrollmentStore) throws -> Void) throws {
        let store = self.store
        try store.wipeAll()
        defer { try? store.wipeAll() }
        try body(store)
    }

    @Test func emptyStoreHasNobody() throws {
        try withCleanStore { (store) throws in
            #expect(try store.allPeople().count == 0)
        }
    }

    @Test func roundTripsEveryField() throws {
        try withCleanStore { (store) throws in
            let maya = Self.person("Maya")
            try store.save(maya)
            let loaded = try store.allPeople()
            #expect(loaded == [maya])
            #expect(loaded.first?.consent == maya.consent)
            #expect(loaded.first?.template.embeddings.count == 5)
        }
    }

    @Test func listsPeopleSortedByName() throws {
        try withCleanStore { (store) throws in
            for name in ["sam", "Jordan", "ava"] { try store.save(Self.person(name)) }
            #expect(try store.allPeople().map(\.identity.displayName) == ["ava", "Jordan", "sam"])
        }
    }

    @Test func saveUpsertsInsteadOfDuplicating() throws {
        try withCleanStore { (store) throws in
            var maya = Self.person("Maya", embeddings: 3)
            try store.save(maya)
            maya.embeddings = (10..<15).map(Self.embedding)
            try store.save(maya)
            let loaded = try store.allPeople()
            #expect(loaded.count == 1)
            #expect(loaded.first?.embeddings == maya.embeddings)
        }
    }

    @Test func deleteRemovesOnlyThatPersonAndIsIdempotent() throws {
        try withCleanStore { (store) throws in
            let maya = Self.person("Maya"), leo = Self.person("Leo", seed: 50)
            try store.save(maya)
            try store.save(leo)
            try store.delete(personID: maya.id)
            #expect(try store.allPeople() == [leo])
            try store.delete(personID: maya.id)
            try store.delete(personID: UUID())
            #expect(try store.allPeople() == [leo])
        }
    }

    @Test func wipeAllLeavesZeroItemsIncludingConsent() throws {
        try withCleanStore { (store) throws in
            for (i, name) in ["A", "B", "C"].enumerated() { try store.save(Self.person(name, seed: i * 10)) }
            try store.wipeAll()
            #expect(try store.allPeople().count == 0)
            #expect(try rawItemCount(synchronizable: kSecAttrSynchronizableAny) == 0)
            try store.wipeAll()  // wiping an empty store is fine
        }
    }

    @Test func wipeAllDoesNotTouchOtherServices() throws {
        let other = EnrollmentStore(service: service + ".other")
        try other.wipeAll()
        defer { try? other.wipeAll() }
        try withCleanStore { (store) throws in
            try store.save(Self.person("Maya"))
            try other.save(Self.person("Leo"))
            try store.wipeAll()
            #expect(try other.allPeople().map(\.identity.displayName) == ["Leo"])
        }
    }

    @Test func itemsAreThisDeviceOnlyAndNeverSynchronizable() throws {
        try withCleanStore { (store) throws in
            try store.save(Self.person("Maya"))
            #expect(try rawItemCount(synchronizable: kCFBooleanTrue as Any) == 0)
            #expect(try rawItemCount(synchronizable: kCFBooleanFalse as Any) == 1)
            let attributes = try rawAttributes()
            #expect(attributes.count == 1)
            let accessible = attributes.first?[kSecAttrAccessible] as? String
            #expect(accessible == (kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String))
            let sync = attributes.first?[kSecAttrSynchronizable]
            #expect(sync == nil || (sync as? NSNumber)?.boolValue == false)
        }
    }

    // MARK: - Validation

    @Test(arguments: [0, 1, 2, 6])
    func rejectsWrongEmbeddingCount(count: Int) throws {
        try withCleanStore { (store) throws in
            #expect(throws: EnrollmentStoreError.wrongEmbeddingCount(count)) {
                try store.save(Self.person("Maya", embeddings: count))
            }
            #expect(try store.allPeople().count == 0)
        }
    }

    @Test func acceptsThreeToFiveEmbeddings() throws {
        try withCleanStore { (store) throws in
            for count in 3...5 { try store.save(Self.person("P\(count)", embeddings: count, seed: count * 10)) }
            #expect(try store.allPeople().count == 3)
        }
    }

    @Test func rejectsEmptyName() throws {
        try withCleanStore { (store) throws in
            #expect(throws: EnrollmentStoreError.emptyName) { try store.save(Self.person("   ")) }
        }
    }

    @Test func rejectsWrongDimension() throws {
        try withCleanStore { (store) throws in
            var maya = Self.person("Maya")
            maya.embeddings[2] = FaceEmbedding(normalizing: [1, 0, 0])!
            #expect(throws: EnrollmentStoreError.wrongEmbeddingDimension(3)) { try store.save(maya) }
        }
    }

    @Test func rejectsNonUnitEmbedding() throws {
        try withCleanStore { (store) throws in
            var maya = Self.person("Maya")
            let raw = [Float](repeating: 0.5, count: RecognitionConstants.embeddingDimension)
            maya.embeddings[0] = try JSONDecoder().decode(FaceEmbedding.self, from: JSONEncoder().encode(["vector": raw]))
            #expect(throws: EnrollmentStoreError.self) { try store.save(maya) }
            #expect(try store.allPeople().count == 0)
        }
    }

    @Test func rejectsConsentForSomeoneElse() throws {
        try withCleanStore { (store) throws in
            #expect(throws: EnrollmentStoreError.self) {
                try store.save(Self.person("Maya", consentFor: UUID()))
            }
        }
    }

    @Test func rejectsConsentWithoutTypedName() throws {
        try withCleanStore { (store) throws in
            #expect(throws: EnrollmentStoreError.self) {
                try store.save(Self.person("Maya", typedName: " "))
            }
        }
    }

    @Test func productionServiceNameIsUnchanged() {
        #expect(EnrollmentStore.keychainService == "com.jordanlee.facetag.enrollment")
        #expect(service != EnrollmentStore.keychainService)
    }

    // MARK: - Raw Keychain helpers

    func rawItemCount(synchronizable: Any) throws -> Int {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecAttrSynchronizable: synchronizable,
            kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnAttributes: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return 0 }
        #expect(status == errSecSuccess)
        return (result as? [[CFString: Any]])?.count ?? 0
    }

    func rawAttributes() throws -> [[CFString: Any]] {
        let query: [CFString: Any] = [
            kSecClass: kSecClassGenericPassword,
            kSecAttrService: service,
            kSecMatchLimit: kSecMatchLimitAll,
            kSecReturnAttributes: true,
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        #expect(status == errSecSuccess)
        return result as? [[CFString: Any]] ?? []
    }
}
