import FaceTagCore
import Foundation
import os

/// The enrolled templates the live pipeline matches against, shared thread-safely.
///
/// The live loop reads `current` for every match; enroll, delete and wipe call `refresh`,
/// so changes apply to a running session without restarting it.
public final class TemplateCache: Sendable {
    private let state = OSAllocatedUnfairLock<[IdentityTemplate]>(initialState: [])

    public init(_ templates: [IdentityTemplate] = []) {
        state.withLock { $0 = templates }
    }

    public var current: [IdentityTemplate] { state.withLock { $0 } }

    public func replace(with templates: [IdentityTemplate]) {
        state.withLock { $0 = templates }
    }

    /// Reloads from the store. Returns the number of people now enrolled.
    @discardableResult
    public func refresh(from store: some EnrollmentStoring) throws -> Int {
        let templates = try store.allPeople().map(\.template)
        replace(with: templates)
        return templates.count
    }
}
