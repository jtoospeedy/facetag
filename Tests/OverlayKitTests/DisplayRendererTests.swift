import CoreGraphics
import FaceTagCore
import Foundation
import LatencyKit
import MWDATDisplay
import os
import OverlayKit
import Testing

/// Records every send; each takes `delay`. Tracks how many were ever in flight at once.
final class RecordingSender: DisplaySending {
    struct Log: Sendable {
        var roots: [FlexBox] = []
        var clears = 0
        var inFlight = 0
        var maxInFlight = 0
    }

    let delay: Duration
    let failClears: Bool
    let log = OSAllocatedUnfairLock(initialState: Log())

    init(delay: Duration = .zero, failClears: Bool = false) {
        self.delay = delay
        self.failClears = failClears
    }

    func sendRoot(_ root: FlexBox) async throws {
        log.withLock {
            $0.inFlight += 1
            $0.maxInFlight = max($0.maxInFlight, $0.inFlight)
        }
        if delay > .zero { try await Task.sleep(for: delay) }
        log.withLock {
            $0.inFlight -= 1
            $0.roots.append(root)
        }
    }

    func clearDisplay() async throws {
        if failClears { throw CocoaError(.featureUnsupported) }
        log.withLock { $0.clears += 1 }
    }

    var snapshot: Log { log.withLock { $0 } }
}

private func face(_ id: UInt64, x: CGFloat, label: String? = nil, labelAt: MonotonicTime? = nil) -> OverlayFace {
    OverlayFace(id: id, box: FaceBox(x: x, y: 300, width: 200, height: 200), label: label, labelFrameTime: labelAt)
}

/// The first strategy-B element (a box holding an Icon), anywhere in the tree.
func markerElement(_ root: FlexBox) -> FlexBox? {
    if root.children.contains(where: { $0 is Icon }) { return root }
    for child in root.children {
        if let box = child as? FlexBox, let found = markerElement(box) { return found }
    }
    return nil
}

/// The `leading` padding of the single on-display element in a strategy-B root.
private func elementLeading(_ root: FlexBox) -> CGFloat? {
    markerElement(root)?.padding?.leading
}

@Suite("DisplayRenderer", .serialized)
struct DisplayRendererTests {
    @Test func neverMoreThanOneSendInFlightAndTheNewestStateWins() async {
        let sender = RecordingSender(delay: .milliseconds(30))
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: LatencyTracker())
        renderer.attach(sender)
        for i in 0..<50 {
            renderer.submit(overlayState([face(1, x: CGFloat(i) * 8)], at: overlayT0.adding(seconds: Double(i) * 0.01)))
            try? await Task.sleep(for: .milliseconds(2))
        }
        await renderer.waitUntilIdle()

        let log = sender.snapshot
        let c = renderer.counters()
        #expect(log.maxInFlight == 1)
        #expect(c.maxConcurrentSends == 1)
        #expect(log.roots.count < 50, "slow sends should coalesce")
        #expect(c.statesCoalesced > 0)
        #expect(c.statesSubmitted == 50)
        // The last state shown is within the send-gating threshold of the last submitted
        // (newest wins; a final sub-threshold move isn't worth a send).
        let expected = OverlayModelBuilder.build(overlayState([face(1, x: 49 * 8)]), mapping: FakeMapping())
        #expect(renderer.lastSentModel?.looksSame(as: expected, tolerance: OverlayConstants.minMoveDisplayPx) == true)
        let lastLeading = log.roots.last.flatMap(elementLeading)
        let expectedLeading = (try? IconLabelOverlayStrategy().makeRoot(for: expected).root).flatMap(elementLeading)
        if let lastLeading, let expectedLeading {
            #expect(abs(lastLeading - expectedLeading) < OverlayConstants.minMoveDisplayPx)
        } else {
            Issue.record("expected strategy-B elements")
        }
    }

    @Test func twoTierBoxThenLabel() async {
        let sender = RecordingSender()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(sender)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        renderer.submit(overlayState([face(1, x: 200, label: "Ann 0.72", labelAt: overlayT0)]))
        await renderer.waitUntilIdle()
        let roots = sender.snapshot.roots
        #expect(roots.count == 2)
        func texts(_ root: FlexBox) -> [String] {
            markerElement(root)?.children.compactMap { ($0 as? MWDATDisplay.Text)?.content } ?? []
        }
        #expect(texts(roots[0]).isEmpty, "tier 1: box only")
        #expect(texts(roots[1]) == ["Ann 0.72"], "tier 2: label")
    }

    @Test func anIdenticalPictureIsNotResent() async {
        let sender = RecordingSender()
        let renderer = DisplayRenderer(strategy: .bitmap, mapping: FakeMapping(), latency: nil)
        renderer.attach(sender)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        renderer.submit(overlayState([face(1, x: 201)]))   // 0.5 display px: same picture
        await renderer.waitUntilIdle()
        #expect(sender.snapshot.roots.count == 1)
        #expect(renderer.counters().duplicatesSkipped == 1)
    }

    @Test func switchingStrategyForcesAResend() async {
        let sender = RecordingSender()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(sender)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        renderer.strategyKind = .bitmap
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        let roots = sender.snapshot.roots
        #expect(roots.count == 2)
        #expect(roots.last?.children.first is MWDATDisplay.Image)
        #expect(renderer.counters().lastImagePNGBytes != nil)
    }

    @Test func anEmptyStateClearsOnce() async {
        let sender = RecordingSender()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(sender)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        renderer.submit(overlayState([]))
        await renderer.waitUntilIdle()
        renderer.submit(overlayState([]))
        await renderer.waitUntilIdle()
        #expect(sender.snapshot.clears == 1)
        #expect(renderer.lastSentModel == nil)
    }

    @Test func clearWaitsAndReportsFailure() async throws {
        let ok = RecordingSender()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(ok)
        renderer.submit(overlayState([face(1, x: 200)]))
        try await renderer.clear()
        #expect(ok.snapshot.clears == 1)

        let failing = RecordingSender(failClears: true)
        let other = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        other.attach(failing)
        await #expect(throws: DisplayRendererError.self) { try await other.clear() }
    }

    @Test func detachedStatesAreDropped() async {
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.submit(overlayState([face(1, x: 200)]))
        await renderer.waitUntilIdle()
        #expect(renderer.counters().droppedWhileDetached == 1)
        #expect(!renderer.isAttached)
    }

    @Test func sendsAreTimedAndFeltLatencyIsRecordedOncePerFrameAndLabel() async {
        let latency = LatencyTracker(), felt = LatencyTracker(category: "Felt")
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: latency, feltLatency: felt)
        renderer.attach(RecordingSender(delay: .milliseconds(5)))
        let frame = MonotonicTime.now()
        renderer.submit(overlayState([face(1, x: 200)], at: frame))
        await renderer.waitUntilIdle()
        renderer.submit(overlayState([face(1, x: 200, label: "Ann 0.72", labelAt: frame)], at: frame))
        await renderer.waitUntilIdle()
        // Same label, box moved: no second label measurement.
        renderer.submit(overlayState([face(1, x: 260, label: "Ann 0.72", labelAt: frame)], at: frame))
        await renderer.waitUntilIdle()

        #expect(latency.stats(for: .displaySend).totalCount == 3)
        #expect(felt.stats(for: .endToEndBox).totalCount == 1)
        #expect(felt.stats(for: .endToEndLabel).totalCount == 1)
        #expect((felt.stats(for: .endToEndBox).lastMs ?? -1) >= 5)
    }

    @Test func imuShiftIsAppliedAtSendTime() async {
        let mapping = FakeMapping()
        let positioner = OverlayPositioner(mapping: mapping)
        let frame = MonotonicTime.now().adding(seconds: -0.2)
        // 1 rad/s about y for the last 200 ms → about 200 px to the right.
        var t = frame
        while t < .now() {
            positioner.ingest(GyroSample(arrivalTime: t, deviceTimestampNs: 0, angularVelocity: SIMD3(0, 1, 0)))
            t = t.adding(seconds: 1.0 / 60)
        }
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: mapping, positioner: positioner, latency: nil)
        renderer.attach(RecordingSender())
        renderer.submit(overlayState([face(1, x: 200)], at: frame))
        await renderer.waitUntilIdle()
        guard case .onDisplay(let rect)? = renderer.lastSentModel?.items.first?.placement else {
            Issue.record("expected an on-display face")
            return
        }
        // Unshifted x is 100 (200 · 0.5); the IMU moved it by roughly +190…210.
        #expect(rect.minX > 270 && rect.minX < 320, "x = \(rect.minX)")
    }
}

@Suite("OverlayController", .serialized)
struct OverlayControllerTests {
    private func track(_ id: UInt64, x: CGFloat, match: MatchResult? = nil) -> TrackedFace {
        TrackedFace(id: id, box: FaceBox(x: x, y: 300, width: 200, height: 200), lastDetectionTime: overlayT0,
                    quality: nil, match: match)
    }

    @Test func tierOneThenTierTwoReachTheDisplay() async {
        let sender = RecordingSender()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(sender)
        let controller = OverlayController(renderer: renderer)
        controller.tracksUpdated([track(1, x: 200)], frameTime: overlayT0)
        await renderer.waitUntilIdle()
        #expect(renderer.lastSentModel?.items.first?.label == nil)
        controller.matched(trackID: 1, result: .known(Identity(displayName: "Ann"), similarity: 0.72), frameTime: overlayT0)
        await renderer.waitUntilIdle()
        #expect(renderer.lastSentModel?.items.first?.label == "Ann 0.72")
        #expect(sender.snapshot.roots.count == 2)
    }

    @Test func labelsOfVanishedTracksAreDroppedAndUnknownTracksIgnored() async {
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(RecordingSender())
        let controller = OverlayController(renderer: renderer)
        controller.tracksUpdated([track(1, x: 200)], frameTime: overlayT0)
        controller.matched(trackID: 1, result: .unknown(bestSimilarity: 0.2), frameTime: overlayT0)
        controller.matched(trackID: 99, result: .known(Identity(displayName: "Ghost"), similarity: 0.9), frameTime: overlayT0)
        #expect(controller.currentState().faces.map(\.label) == ["?"])
        controller.tracksUpdated([track(2, x: 400)], frameTime: overlayT0.adding(seconds: 0.1))
        #expect(controller.currentState().faces.map(\.id) == [2])
        #expect(controller.currentState().faces.map(\.label) == [nil])
        await renderer.waitUntilIdle()
    }

    @Test func aTrackersStoredMatchIsShownWithoutANewMatchedEvent() {
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        let controller = OverlayController(renderer: renderer)
        controller.tracksUpdated([track(1, x: 200, match: .known(Identity(displayName: "Ann"), similarity: 0.81))], frameTime: overlayT0)
        #expect(controller.currentState().faces.map(\.label) == ["Ann 0.81"])
    }

    @Test func gyroSamplesTriggerReRendersBetweenDetections() async {
        let sender = RecordingSender()
        let mapping = FakeMapping()
        let positioner = OverlayPositioner(mapping: mapping)
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: mapping, positioner: positioner, latency: nil)
        renderer.attach(sender)
        let controller = OverlayController(renderer: renderer)
        let (samples, input) = AsyncStream<GyroSample>.makeStream()
        controller.start(motion: samples)
        let frame = MonotonicTime.now()
        controller.tracksUpdated([track(1, x: 200)], frameTime: frame)
        await renderer.waitUntilIdle()
        let before = sender.snapshot.roots.count
        // 300 ms of head turn at 1 rad/s, delivered in real time at 60 Hz.
        for i in 1...18 {
            try? await Task.sleep(for: .milliseconds(16))
            input.yield(GyroSample(arrivalTime: frame.adding(seconds: Double(i) / 60), deviceTimestampNs: 0,
                                   angularVelocity: SIMD3(0, 1, 0)))
        }
        try? await Task.sleep(for: .milliseconds(50))
        await renderer.waitUntilIdle()
        controller.stop()
        input.finish()
        #expect(sender.snapshot.roots.count > before + 2, "IMU motion should re-render between detections")
    }

    @Test func staleFacesAreClearedWhenDetectionStops() async {
        let sender = RecordingSender()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: FakeMapping(), latency: nil)
        renderer.attach(sender)
        let controller = OverlayController(renderer: renderer)
        controller.start(motion: nil)
        controller.tracksUpdated([track(1, x: 200)], frameTime: .now())
        try? await Task.sleep(for: .seconds(OverlayConstants.staleOverlayAfter + 0.3))
        await renderer.waitUntilIdle()
        controller.stop()
        #expect(sender.snapshot.clears == 1)
        #expect(controller.currentState().faces.isEmpty)
    }
}
