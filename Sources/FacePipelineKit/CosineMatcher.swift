import FaceTagCore

/// Why a match could not be computed.
public enum IdentityMatchingError: Error, Equatable, CustomStringConvertible {
    /// A template embedding has a different length from the query embedding.
    case dimensionMismatch(expected: Int, actual: Int, identity: Identity)

    public var description: String {
        switch self {
        case .dimensionMismatch(let expected, let actual, let identity):
            "Embedding dimension mismatch for \(identity.displayName): expected \(expected), got \(actual)."
        }
    }
}

/// Cosine matcher (Phase 0 answers 19 and 20).
///
/// - Each person scores the **best** cosine similarity across all of their enrollment
///   embeddings.
/// - A face matches the top person only if that score is at least `threshold` **and**
///   beats the best *other* person by at least `minimumMargin`.
/// - Otherwise the face is unknown ("?"), still carrying the top score for the debug HUD.
///
/// `threshold` and `minimumMargin` are `var`s so the debug-only slider can tune them at
/// runtime; the shipped defaults come from `RecognitionConstants`.
public struct CosineMatcher: IdentityMatching {
    public var threshold: Float
    public var minimumMargin: Float

    public init(threshold: Float = RecognitionConstants.similarityThreshold,
                minimumMargin: Float = RecognitionConstants.minimumMargin) {
        self.threshold = threshold
        self.minimumMargin = minimumMargin
    }

    public func match(_ embedding: FaceEmbedding, against templates: [IdentityTemplate]) throws -> MatchResult {
        let scores = try bestScorePerIdentity(embedding, templates)
        guard let top = scores.max(by: { $0.score < $1.score }) else {
            return .unknown(bestSimilarity: nil)
        }
        let runnerUp = scores.lazy.filter { $0.identity.id != top.identity.id }.map(\.score).max()
        let clearsThreshold = top.score >= threshold
        let clearsMargin = runnerUp.map { top.score - $0 >= minimumMargin } ?? true
        return clearsThreshold && clearsMargin
            ? .known(top.identity, similarity: top.score)
            : .unknown(bestSimilarity: top.score)
    }

    /// One entry per distinct identity (templates sharing an identity ID are merged),
    /// scored as the max cosine over all of that identity's embeddings. Identities with no
    /// embeddings are skipped.
    func bestScorePerIdentity(_ embedding: FaceEmbedding,
                              _ templates: [IdentityTemplate]) throws -> [(identity: Identity, score: Float)] {
        var order: [Identity] = []
        var best: [Identity.ID: Float] = [:]
        for template in templates {
            for candidate in template.embeddings {
                guard let score = embedding.cosineSimilarity(with: candidate) else {
                    throw IdentityMatchingError.dimensionMismatch(
                        expected: embedding.dimension, actual: candidate.dimension, identity: template.identity)
                }
                if let current = best[template.identity.id] {
                    best[template.identity.id] = max(current, score)
                } else {
                    best[template.identity.id] = score
                    order.append(template.identity)
                }
            }
        }
        return order.compactMap { identity in best[identity.id].map { (identity, $0) } }
    }
}
