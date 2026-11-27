import CryptoKit
import Foundation

/// The statement a friend reads on the phone before enrolling (Phase 0 answer 25).
/// Changing the text requires bumping `version`; every consent record stores the
/// version and the SHA-256 of the exact text that was shown.
public enum ConsentStatement {
    public static let version = "1"

    public static let text = """
    FaceTag is a personal prototype for Meta Ray-Ban Display glasses. If you agree, it \
    will capture a few frames of your face from the glasses camera, turn them into \
    numeric face templates, and store only those templates and your name on this \
    iPhone. No photos are saved. Nothing is uploaded or shared. When the wearer looks \
    at you, your name may appear on their in-lens display. You can ask to be deleted \
    at any time, and the wearer can wipe all data instantly.
    """

    /// Lowercase hex SHA-256 of `text` (UTF-8).
    public static var sha256Hex: String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

/// Proof that a person agreed to be enrolled. Stored in the Keychain with their templates.
public struct ConsentRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let personID: UUID
    /// The name the person typed on the consent screen.
    public let typedName: String
    public let consentedAt: Date
    public let statementVersion: String
    public let statementSHA256: String
    /// Quality-gated frames captured during the enrollment this consent covers.
    public let capturedFrameCount: Int

    public init(id: UUID = UUID(),
                personID: UUID,
                typedName: String,
                consentedAt: Date,
                statementVersion: String = ConsentStatement.version,
                statementSHA256: String = ConsentStatement.sha256Hex,
                capturedFrameCount: Int) {
        self.id = id
        self.personID = personID
        self.typedName = typedName
        self.consentedAt = consentedAt
        self.statementVersion = statementVersion
        self.statementSHA256 = statementSHA256
        self.capturedFrameCount = capturedFrameCount
    }
}
