import CoreGraphics
import FaceTagCore
import Foundation
import MWDATCore
import MWDATDisplay
import MWDATMockDevice
import OverlayKit
import Testing

/// Polls `condition` until it holds or `timeout` passes.
@MainActor
private func waitUntil(_ timeout: Duration, _ condition: @MainActor () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(50))
    }
    return condition()
}

/// End-to-end smoke test against MockDeviceKit's simulated Meta Ray-Ban Display:
/// session → addDisplay → DisplayRenderer sends both strategies → no error.
/// The host app has already called `Wearables.configure()` at launch.
@Suite("Mock Ray-Ban Display smoke test", .serialized)
@MainActor
struct MockDisplaySmokeTests {
    @Test func bothStrategiesSendToTheMockDisplay() async throws {
        let kit = MockDeviceKit.shared
        kit.enable()
        let glasses = try kit.pairGlasses(model: .metaRayBanDisplay)
        glasses.powerOn()
        glasses.unfold()
        glasses.don()

        let wearables = Wearables.shared
        let selector = AutoDeviceSelector(wearables: wearables, filter: { $0.supportsDisplay() })
        #expect(await waitUntil(.seconds(5)) { selector.activeDevice != nil }, "mock glasses never became the active device")

        let session = try wearables.createSession(deviceSelector: selector)
        try session.start()
        #expect(await waitUntil(.seconds(5)) { session.state == .started }, "session state: \(session.state)")

        let display = try session.addDisplay()
        display.start()
        #expect(await waitUntil(.seconds(5)) { display.state == .started }, "display state: \(display.state)")

        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(display)
        let state = overlayState([OverlayFace(id: 1, box: FaceBox(x: 200, y: 300, width: 300, height: 300), label: "Ann 0.72")])
        renderer.submit(state)
        await renderer.waitUntilIdle()
        renderer.strategyKind = .bitmap
        renderer.submit(state)
        await renderer.waitUntilIdle()
        try await renderer.clear()

        let c = renderer.counters()
        #expect(c.sendsCompleted == 2, "counters: \(c)")
        #expect(c.sendsFailed == 0, "last error: \(c.lastError ?? "none")")
        print("MOCK-DISPLAY|sends=\(c.sendsCompleted)|lastSendMs=\(c.lastSendMs ?? -1)|pngBytes=\(c.lastImagePNGBytes ?? -1)")

        renderer.detach()
        display.stop()
        session.stop()
        await kit.disable()
    }
}
