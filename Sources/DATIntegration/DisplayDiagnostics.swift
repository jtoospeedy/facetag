// Display DSL builders live in files without `import SwiftUI` (Text/Button/Image collide).
import MWDATDisplay

/// Bring-up checks for the glasses display: the Debug screen's "Send test card", and the
/// first step of the Gate 3 hardware checklist.
extension DATSessionManager {
    /// The label of the test card's button. `MockDisplayKit.sendClick(identifier:)` uses it.
    public static let diagnosticButtonLabel = "OK"

    /// Sends a simple card (title, detail, one button) to the glasses. `onTap` runs when the
    /// wearer selects the button. Replaces whatever the display was showing.
    public func sendDiagnosticCard(title: String = "FaceTag",
                                   detail: String,
                                   onTap: (@Sendable () -> Void)? = nil) async throws {
        guard let display else { throw DATIntegrationError.displayNotRunning }
        try await display.send(
            FlexBox(direction: .column, spacing: 12) {
                Text(title, style: .heading)
                Text(detail, style: .body, color: .secondary)
                Button(label: Self.diagnosticButtonLabel, style: .primary, onClick: onTap)
            }
            .padding(24)
            .background(.card)
        )
    }

    /// Clears the glasses display without stopping it.
    public func clearDisplay() async throws {
        guard let display else { throw DATIntegrationError.displayNotRunning }
        try await display.clearDisplay()
    }
}
