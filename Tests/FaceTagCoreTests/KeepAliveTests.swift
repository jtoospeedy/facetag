import FaceTagCore
import Testing

@MainActor
final class FakeScreen: ScreenControlling {
    var brightness: Double = 0.7
    var isIdleTimerDisabled = false
}

@Suite("Dimmed keep-alive mode")
@MainActor
struct KeepAliveTests {
    @Test func enterDimsKeepsAwakeAndPausesThePreview() {
        let screen = FakeScreen()
        var paused: [Bool] = []
        let keepAlive = KeepAliveController(screen: screen) { paused.append($0) }
        keepAlive.enter()
        #expect(keepAlive.isDimmed)
        #expect(screen.brightness == KeepAliveController.dimmedBrightness)
        #expect(screen.isIdleTimerDisabled)
        #expect(paused == [true])
    }

    @Test func exitRestoresWhatWasThere() {
        let screen = FakeScreen()
        screen.brightness = 0.42
        screen.isIdleTimerDisabled = true   // the live session already keeps the phone awake
        var paused: [Bool] = []
        let keepAlive = KeepAliveController(screen: screen) { paused.append($0) }
        keepAlive.enter()
        keepAlive.exit()
        #expect(!keepAlive.isDimmed)
        #expect(screen.brightness == 0.42)
        #expect(screen.isIdleTimerDisabled, "restored to the previous value, not forced off")
        #expect(paused == [true, false])
    }

    @Test func backgroundingRestoresAndRepeatedCallsAreHarmless() {
        let screen = FakeScreen()
        let keepAlive = KeepAliveController(screen: screen)
        keepAlive.exit()                       // not dimmed: no-op
        #expect(screen.brightness == 0.7)
        keepAlive.enter()
        screen.brightness = 0.3                // changed while dimmed (e.g. Control Center)
        keepAlive.enter()                      // second enter keeps the original saved value
        keepAlive.appWillResignActive()
        #expect(screen.brightness == 0.7)
        #expect(!screen.isIdleTimerDisabled)
        #expect(!keepAlive.isDimmed)
    }
}
