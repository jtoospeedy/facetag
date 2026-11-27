import CoreGraphics
import FaceTagCore
import Foundation
import LatencyKit
import OverlayKit
import Testing

private let size = CGSize(width: 600, height: 600)

private func item(_ id: UInt64, x: CGFloat, label: String? = nil) -> OverlayItem {
    OverlayItem(id: id, placement: .onDisplay(CGRect(x: x, y: 200, width: 100, height: 100)), label: label, labelFrameTime: nil)
}

private func model(_ items: [OverlayItem]) -> OverlayModel {
    OverlayModel(displaySize: size, items: items, boxFrameTime: overlayT0)
}

@Suite("Send pacing policy")
struct SendPacingPolicyTests {
    @Test func changesAreClassified() {
        let base = model([item(1, x: 100, label: "Ann 0.72")])
        #expect(base.change(from: nil) == .structural)
        #expect(base.change(from: base) == .none)
        #expect(model([item(1, x: 105, label: "Ann 0.72")]).change(from: base) == .moved(5))
        #expect(model([item(1, x: 100, label: "Ann 0.71")]).change(from: base) == .structural, "label text changed")
        #expect(model([item(2, x: 100, label: "Ann 0.72")]).change(from: base) == .structural, "a different face")
        #expect(model([item(1, x: 100, label: "Ann 0.72"), item(2, x: 400)]).change(from: base) == .structural, "a face appeared")
        let edge = model([OverlayItem(id: 1, placement: .offDisplay(.left, anchor: CGPoint(x: 24, y: 250)),
                                      label: "Ann 0.72", labelFrameTime: nil)])
        #expect(edge.change(from: base) == .structural, "crossed off the display")
    }

    @Test func subThresholdMovesAreSkippedAndLargerOnesSent() {
        let pacer = SendPacer(policy: .standard)
        let base = model([item(1, x: 100)])
        let threshold = OverlayConstants.minMoveDisplayPx
        #expect(pacer.decide(model([item(1, x: 100 + threshold - 1)]), lastSent: base, now: overlayT0) == .skip)
        #expect(pacer.decide(model([item(1, x: 100 + threshold)]), lastSent: base, now: overlayT0) == .send(priority: false))
        #expect(pacer.decide(base, lastSent: base, now: overlayT0) == .skip)
    }

    @Test func moveOnlyStatesWaitForThePacingGapButStructuralOnesDoNot() {
        var pacer = SendPacer(policy: SendPacingPolicy(minMoveDisplayPx: 8, pacingFactor: 1, maxPacingGap: 1, window: 5))
        let completed = overlayT0
        for _ in 0..<5 { pacer.recordSend(ms: 60, completedAt: completed) }
        #expect(pacer.recentP50Ms == 60)
        let base = model([item(1, x: 100)])
        let soon = completed.adding(seconds: 0.02)
        #expect(pacer.decide(model([item(1, x: 150)]), lastSent: base, now: soon) == .wait(until: completed.adding(seconds: 0.06)))
        #expect(pacer.decide(model([item(1, x: 150)]), lastSent: base, now: completed.adding(seconds: 0.07)) == .send(priority: false))
        #expect(pacer.decide(model([item(1, x: 100, label: "Ann 0.72")]), lastSent: base, now: soon) == .send(priority: true))
        #expect(pacer.decide(model([item(1, x: 100), item(2, x: 400)]), lastSent: base, now: soon) == .send(priority: true))
    }

    @Test func theGapIsCappedAndPacingCanBeOff() {
        var capped = SendPacer(policy: SendPacingPolicy(minMoveDisplayPx: 8, pacingFactor: 1, maxPacingGap: 0.05, window: 3))
        capped.recordSend(ms: 900, completedAt: overlayT0)
        #expect(capped.earliestMoveOnlySend == overlayT0.adding(seconds: 0.05))
        var off = SendPacer(policy: .gate3)
        off.recordSend(ms: 900, completedAt: overlayT0)
        #expect(off.earliestMoveOnlySend == nil)
        #expect(SendPacer(policy: .standard).earliestMoveOnlySend == nil, "no pacing before the first send")
    }

    @Test func theP50UsesOnlyTheRecentWindow() {
        var pacer = SendPacer(policy: SendPacingPolicy(minMoveDisplayPx: 8, pacingFactor: 1, maxPacingGap: 1, window: 3))
        for ms in [500.0, 500, 500, 40, 50, 60] { pacer.recordSend(ms: ms, completedAt: overlayT0) }
        #expect(pacer.recentP50Ms == 50)
    }
}

private func face(_ id: UInt64, x: CGFloat, label: String? = nil, labelAt: MonotonicTime? = nil) -> OverlayFace {
    OverlayFace(id: id, box: FaceBox(x: x, y: 300, width: 200, height: 200), label: label, labelFrameTime: labelAt)
}

@Suite("DisplayRenderer pacing", .serialized)
struct DisplayRendererPacingTests {
    @Test func jitterBelowTheThresholdIsNotSent() async {
        let sender = RecordingSender()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(sender)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        // FakeMapping halves stream px: 6 stream px = 3 display px, below the 8 px threshold.
        for dx in [6, -4, 2, 6] {
            renderer.submit(overlayState([face(1, x: 200 + CGFloat(dx))]))
            await renderer.waitUntilIdle()
        }
        #expect(sender.snapshot.roots.count == 1)
        #expect(renderer.counters().duplicatesSkipped == 4)
        renderer.submit(overlayState([face(1, x: 240)]))   // 20 display px
        await renderer.waitUntilIdle()
        #expect(sender.snapshot.roots.count == 2)
    }

    @Test func aLabelChangeIsNotDelayedByPacing() async {
        let sender = RecordingSender(delay: .milliseconds(40))
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil,
                                       pacing: SendPacingPolicy(minMoveDisplayPx: 8, pacingFactor: 3, maxPacingGap: 1, window: 5))
        renderer.attach(sender)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()   // p50 ≈ 40 ms → move-only gap ≈ 120 ms
        let start = ContinuousClock.now
        renderer.submit(overlayState([face(1, x: 200, label: "Ann 0.72", labelAt: overlayT0)]))
        await renderer.waitUntilIdle()
        let labelElapsed = ContinuousClock.now - start
        #expect(labelElapsed < .milliseconds(100), "priority send started without waiting: \(labelElapsed)")
        #expect(renderer.counters().pacedWaits == 0)

        let moveStart = ContinuousClock.now
        renderer.submit(overlayState([face(1, x: 300, label: "Ann 0.72", labelAt: overlayT0)]))
        await renderer.waitUntilIdle()
        let moveElapsed = ContinuousClock.now - moveStart
        #expect(renderer.counters().pacedWaits == 1)
        #expect(moveElapsed >= .milliseconds(100), "move-only send waited for the gap: \(moveElapsed)")
    }

    @Test func aNewerStateReplacesOneWaitingForTheGap() async {
        let sender = RecordingSender(delay: .milliseconds(30))
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil,
                                       pacing: SendPacingPolicy(minMoveDisplayPx: 8, pacingFactor: 4, maxPacingGap: 1, window: 5))
        renderer.attach(sender)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        renderer.submit(overlayState([face(1, x: 260)]))   // move-only → waits ~120 ms
        try? await Task.sleep(for: .milliseconds(30))
        renderer.submit(overlayState([face(1, x: 320)]))   // replaces it while waiting
        await renderer.waitUntilIdle()
        let c = renderer.counters()
        #expect(sender.snapshot.roots.count == 2, "the replaced state is never sent")
        #expect(c.supersededWhilePacing == 1)
        #expect(c.maxConcurrentSends == 1)
        let expected = OverlayModelBuilder.build(overlayState([face(1, x: 320)]), mapping: FakeMapping())
        #expect(renderer.lastSentModel?.looksSame(as: expected) == true)
    }

    @Test func pacingIsSwitchableAtRuntime() {
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        #expect(renderer.pacing == .standard)
        renderer.pacing = .gate3
        #expect(renderer.pacing == .gate3)
    }
}
