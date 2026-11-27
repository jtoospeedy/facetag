import FaceTagCore
import LatencyKit
import Testing

@Suite("RollingPercentiles")
struct RollingPercentilesTests {
    @Test func emptyWindowHasNoPercentiles() {
        let window = RollingPercentiles(capacity: 10)
        #expect(window.p50 == nil)
        #expect(window.p95 == nil)
    }

    @Test func nearestRankOnOneToHundred() {
        var window = RollingPercentiles(capacity: 100)
        for v in (1...100).shuffled() { window.add(Double(v)) }
        #expect(window.p50 == 50)
        #expect(window.p95 == 95)
        #expect(window.percentile(100) == 100)
        #expect(window.percentile(0) == 1)
    }

    @Test func evictsOldestSamples() {
        var window = RollingPercentiles(capacity: 3)
        for v in [100.0, 200, 1, 2, 3] { window.add(v) }
        #expect(window.count == 3)
        #expect(window.totalCount == 5)
        #expect(window.percentile(100) == 3)
        #expect(window.last == 3)
    }

    @Test func ignoresNonFiniteValues() {
        var window = RollingPercentiles(capacity: 3)
        window.add(.nan)
        window.add(.infinity)
        #expect(window.isEmpty)
    }
}

@Suite("LatencyTracker")
struct LatencyTrackerTests {
    @Test func recordsIntoTheRightStage() {
        let tracker = LatencyTracker(windowSize: 10)
        tracker.record(.detection, milliseconds: 12)
        tracker.record(.detection, milliseconds: 8)
        tracker.record(.embedding, milliseconds: 3)
        let detection = tracker.stats(for: .detection)
        #expect(detection.windowCount == 2)
        #expect(detection.p50Ms == 8)
        #expect(detection.p95Ms == 12)
        #expect(tracker.stats(for: .embedding).lastMs == 3)
        #expect(tracker.stats(for: .matching).windowCount == 0)
    }

    @Test func intervalMeasuresElapsedTime() async throws {
        let tracker = LatencyTracker(windowSize: 10)
        let interval = tracker.begin(.displaySend)
        try await Task.sleep(for: .milliseconds(30))
        let ms = tracker.end(interval)
        #expect(ms >= 25)
        #expect(tracker.stats(for: .displaySend).windowCount == 1)
    }

    @Test func intervalCanStartAtFrameArrival() {
        let tracker = LatencyTracker(windowSize: 10)
        let arrival = MonotonicTime.now().adding(seconds: -0.1)
        let ms = tracker.end(tracker.begin(.endToEndBox, at: arrival))
        #expect(ms >= 99)
    }

    @Test func measureSyncAndAsync() async {
        let tracker = LatencyTracker(windowSize: 10)
        let value = tracker.measure(.matching) { 7 }
        #expect(value == 7)
        let asyncValue = await tracker.measure(.alignment) { () async -> Int in 9 }
        #expect(asyncValue == 9)
        #expect(tracker.stats(for: .matching).windowCount == 1)
        #expect(tracker.stats(for: .alignment).windowCount == 1)
    }

    @Test func snapshotCoversEveryStageInOrder() {
        let tracker = LatencyTracker()
        #expect(tracker.snapshot().map(\.stage) == PipelineStage.allCases)
    }

    @Test func resetClearsWindows() {
        let tracker = LatencyTracker(windowSize: 10)
        tracker.record(.detection, milliseconds: 5)
        tracker.reset()
        #expect(tracker.stats(for: .detection).windowCount == 0)
    }
}
