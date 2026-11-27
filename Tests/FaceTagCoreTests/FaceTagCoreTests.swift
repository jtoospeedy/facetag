import CoreGraphics
import FaceTagCore
import Foundation
import Testing

@Suite("FaceBox")
struct FaceBoxTests {
    @Test func identicalBoxesHaveIoUOne() {
        let box = FaceBox(x: 10, y: 10, width: 100, height: 100)
        #expect(box.iou(with: box) == 1)
    }

    @Test func disjointBoxesHaveIoUZero() {
        let a = FaceBox(x: 0, y: 0, width: 10, height: 10)
        let b = FaceBox(x: 20, y: 20, width: 10, height: 10)
        #expect(a.iou(with: b) == 0)
    }

    @Test func halfOverlapIoU() {
        // Overlap 50×100 = 5000; union 10000 + 10000 - 5000 = 15000.
        let a = FaceBox(x: 0, y: 0, width: 100, height: 100)
        let b = FaceBox(x: 50, y: 0, width: 100, height: 100)
        #expect(abs(a.iou(with: b) - 1.0 / 3.0) < 1e-9)
    }

    @Test func centerDistance() {
        let a = FaceBox(x: 0, y: 0, width: 10, height: 10)
        #expect(a.centerDistance(to: a.offsetBy(dx: 3, dy: 4)) == 5)
    }
}

@Suite("FaceEmbedding")
struct FaceEmbeddingTests {
    @Test func normalizesToUnitLength() throws {
        let e = try #require(FaceEmbedding(normalizing: [3, 4]))
        #expect(abs(e.vector[0] - 0.6) < 1e-6)
        #expect(abs(e.vector[1] - 0.8) < 1e-6)
        let norm = e.vector.reduce(0) { $0 + $1 * $1 }.squareRoot()
        #expect(abs(norm - 1) < 1e-6)
    }

    @Test func rejectsZeroAndEmpty() {
        #expect(FaceEmbedding(normalizing: []) == nil)
        #expect(FaceEmbedding(normalizing: [0, 0, 0]) == nil)
    }

    @Test func cosineSimilarity() throws {
        let a = try #require(FaceEmbedding(normalizing: [1, 0]))
        let b = try #require(FaceEmbedding(normalizing: [0, 1]))
        let c = try #require(FaceEmbedding(normalizing: [2, 0]))
        #expect(a.cosineSimilarity(with: b) == 0)
        #expect(a.cosineSimilarity(with: c) == 1)
        let d = try #require(FaceEmbedding(normalizing: [1, 0, 0]))
        #expect(a.cosineSimilarity(with: d) == nil)
    }
}

@Suite("MatchResult")
struct MatchResultTests {
    @Test func knownLabelShowsNameAndConfidence() {
        let maya = Identity(displayName: "Maya")
        #expect(MatchResult.known(maya, similarity: 0.7234).glassesLabel == "Maya 0.72")
    }

    @Test func unknownLabelIsQuestionMark() {
        #expect(MatchResult.unknown(bestSimilarity: 0.41).glassesLabel == "?")
        #expect(MatchResult.unknown(bestSimilarity: nil).identity == nil)
    }
}

@Suite("Quality gates")
struct QualityGateTests {
    private func quality(capture: Float = 0.8, width: Double = 120, yaw: Double = 0, roll: Double = 0, sharpness: Double = 100) -> FaceQuality {
        FaceQuality(captureQuality: capture, faceWidthPx: width, yawDegrees: yaw, rollDegrees: roll, sharpness: sharpness)
    }

    @Test func goodFacePassesBothGates() {
        #expect(quality().passes(.enrollment))
        #expect(quality().passes(.recognition))
    }

    @Test func smallFacePassesRecognitionButNotEnrollment() {
        let small = quality(width: 60)
        #expect(small.passes(.recognition))
        #expect(!small.passes(.enrollment))
    }

    @Test func turnedOrTiltedFaceFails() {
        #expect(!quality(yaw: 30).passes(.recognition))
        #expect(!quality(roll: -40).passes(.recognition))
        // Moderate tilt is fine for recognition (alignment removes it), not for enrollment.
        #expect(quality(roll: -25).passes(.recognition))
        #expect(!quality(roll: -25).passes(.enrollment))
    }

    @Test func phase0Thresholds() {
        #expect(QualityGate.enrollment.minCaptureQuality == 0.5)
        #expect(QualityGate.enrollment.minFaceWidthPx == 96)
        // Recognition was 0.3 / 48 px at Phase 0; Gate 4 loosened it for the Bluetooth
        // Classic stream on recognition-range evidence (RecognitionRangeTests, DECISIONS.md).
        #expect(QualityGate.recognition.minCaptureQuality == 0.2)
        #expect(QualityGate.recognition.minFaceWidthPx == 32)
        #expect(QualityGate.enrollment.maxAbsYawDegrees == 25)
        #expect(QualityGate.enrollment.maxAbsRollDegrees == 20)
    }
}

@Suite("Phase 0 constants")
struct ConstantsTests {
    @Test func recognition() {
        #expect(RecognitionConstants.similarityThreshold == 0.6)
        #expect(RecognitionConstants.minimumMargin == 0.08)
        #expect(RecognitionConstants.embeddingDimension == 512)
    }

    @Test func tracker() {
        #expect(TrackerConstants.iouAssociationThreshold == 0.3)
        #expect(TrackerConstants.trackTimeout == 0.5)
        #expect(TrackerConstants.maxTracks == 3)
        #expect(TrackerConstants.reembedMovementPx == 15)
        #expect(TrackerConstants.reembedInterval == 0.5)
    }

    @Test func streamAndMotion() {
        #expect(StreamConstants.width == 720)
        #expect(StreamConstants.height == 1280)
        #expect(StreamConstants.frameRate == 15)
        #expect(MotionConstants.gyroSamplingHz == 60)
        #expect(PerformanceTargets.maxPendingFrames == 1)
    }
}

@Suite("MonotonicTime")
struct MonotonicTimeTests {
    @Test func arithmetic() {
        let t0 = MonotonicTime(nanoseconds: 1_000_000_000)
        let t1 = t0.adding(seconds: 0.25)
        #expect(t1.milliseconds(since: t0) == 250)
        #expect(t0.milliseconds(since: t1) == -250)
        #expect(t0 < t1)
    }

    @Test func nowIsMonotonic() {
        let a = MonotonicTime.now()
        let b = MonotonicTime.now()
        #expect(b >= a)
    }
}

@Suite("LatestValueSlot")
struct LatestValueSlotTests {
    @Test func keepsOnlyTheNewestPendingValue() async {
        let slot = LatestValueSlot<Int>()
        #expect(slot.put(1) == false)
        #expect(slot.put(2) == true)
        #expect(slot.put(3) == true)
        #expect(slot.droppedCount == 2)
        #expect(slot.hasPending)
        let value = await slot.next()
        #expect(value == 3)
        #expect(!slot.hasPending)
        #expect(slot.deliveredCount == 1)
    }

    @Test func handsValueDirectlyToWaitingConsumer() async {
        let slot = LatestValueSlot<Int>()
        async let received = slot.next()
        // Give the consumer a moment to start waiting.
        try? await Task.sleep(for: .milliseconds(20))
        slot.put(42)
        #expect(await received == 42)
        #expect(slot.droppedCount == 0)
    }

    @Test func finishWakesConsumerWithNil() async {
        let slot = LatestValueSlot<Int>()
        async let received = slot.next()
        try? await Task.sleep(for: .milliseconds(20))
        slot.finish()
        #expect(await received == nil)
        #expect(slot.put(1) == false)
        #expect(!slot.hasPending)
    }

    @Test func neverHoldsMoreThanOnePendingFrame() async {
        let slot = LatestValueSlot<Int>()
        for i in 0..<100 { slot.put(i) }
        #expect(slot.droppedCount == 99)
        #expect(await slot.next() == 99)
    }
}

@Suite("NotImplementedYet")
struct NotImplementedYetTests {
    @Test func describesGate() {
        let error = NotImplementedYet("Thing", gate: 3)
        #expect(error.description.contains("Gate 3"))
    }
}
