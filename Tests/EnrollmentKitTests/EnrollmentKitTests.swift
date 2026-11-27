import EnrollmentKit
import FaceTagCore
import Foundation
import Testing

@Suite("Consent")
struct ConsentTests {
    @Test func statementHashIsStableHexSHA256() {
        let hash = ConsentStatement.sha256Hex
        #expect(hash.count == 64)
        #expect(hash.allSatisfy { "0123456789abcdef".contains($0) })
        #expect(hash == ConsentStatement.sha256Hex)
    }

    @Test func recordDefaultsToCurrentStatement() {
        let record = ConsentRecord(personID: UUID(), typedName: "Maya", consentedAt: Date(), capturedFrameCount: 5)
        #expect(record.statementVersion == ConsentStatement.version)
        #expect(record.statementSHA256 == ConsentStatement.sha256Hex)
    }

    @Test func personRoundTripsThroughJSON() throws {
        let identity = Identity(displayName: "Maya")
        let embedding = try #require(FaceEmbedding(normalizing: [1, 2, 3]))
        let consent = ConsentRecord(personID: identity.id, typedName: "Maya", consentedAt: Date(timeIntervalSince1970: 1_800_000_000), capturedFrameCount: 5)
        let person = EnrolledPerson(identity: identity, embeddings: [embedding], consent: consent, enrolledAt: Date(timeIntervalSince1970: 1_800_000_000))
        let decoded = try JSONDecoder().decode(EnrolledPerson.self, from: JSONEncoder().encode(person))
        #expect(decoded == person)
        #expect(decoded.template.embeddings.count == 1)
    }
}

@Suite("EnrollmentStore skeleton")
struct EnrollmentStoreSkeletonTests {
    @Test func usesThisDeviceOnlyKeychainClass() {
        #expect(EnrollmentStore.keychainAccessibility == kSecAttrAccessibleWhenUnlockedThisDeviceOnly)
        #expect(EnrollmentStore.keychainService == "com.jordanlee.facetag.enrollment")
    }
}
