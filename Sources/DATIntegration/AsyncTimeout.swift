import Foundation

/// How long FaceTag waits for each DAT step before giving up.
public enum DATTimeouts {
    /// Glasses becoming available to the device selector.
    public static let activeDevice: Duration = .seconds(15)
    /// `DeviceSession.start()` reaching `.started`.
    public static let sessionStart: Duration = .seconds(20)
    /// `Display.start()` reaching `DisplayState.started`.
    public static let displayStart: Duration = .seconds(10)
    /// The session reaching `.stopped` after `stop()`.
    public static let sessionStop: Duration = .seconds(5)
    /// An in-stream photo arriving (the SDK itself gives up after 10 s).
    public static let photo: Duration = .seconds(12)
    /// How often device availability is re-checked while waiting.
    public static let pollInterval: Duration = .milliseconds(100)
}

/// Runs `body`, throwing `DATIntegrationError.timeout(step)` if it takes longer than `limit`.
/// `body` must respond to cancellation (an `AsyncStream` loop does).
func withTimeout<T: Sendable>(_ limit: Duration, step: String,
                              _ body: @escaping @Sendable () async throws -> T) async throws -> T {
    try await withThrowingTaskGroup(of: T.self) { group in
        group.addTask { try await body() }
        group.addTask {
            try await Task.sleep(for: limit)
            throw DATIntegrationError.timeout(step)
        }
        defer { group.cancelAll() }
        guard let first = try await group.next() else { throw DATIntegrationError.timeout(step) }
        return first
    }
}
