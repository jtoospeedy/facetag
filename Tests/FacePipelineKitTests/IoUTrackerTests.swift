import CoreGraphics
import FacePipelineKit
import FaceTagCore
import Testing

private let t0 = MonotonicTime(nanoseconds: 10_000_000_000)

private func at(_ ms: Double) -> MonotonicTime { t0.adding(seconds: ms / 1000) }

private func face(x: CGFloat, y: CGFloat = 400, size: CGFloat = 100, quality: Float = 0.6,
                  sequence: UInt64 = 0, timeMs: Double = 0) -> FaceDetection {
    FaceDetection(box: FaceBox(x: x, y: y, width: size, height: size), landmarks: nil,
                  quality: FaceQuality(captureQuality: quality, faceWidthPx: Double(size), yawDegrees: 0,
                                       rollDegrees: 0, sharpness: 0),
                  frameSequence: sequence, frameTime: at(timeMs))
}

@Suite("IoUTracker association")
struct IoUTrackerAssociationTests {
    @Test func newFacesGetIncreasingIDs() {
        let tracker = IoUTracker()
        let tracks = tracker.update(with: [face(x: 100), face(x: 400)], at: at(0))
        #expect(Set(tracks.map(\.id)) == [1, 2])
        let more = tracker.update(with: [face(x: 100), face(x: 400), face(x: 250, y: 900)], at: at(66))
        #expect(Set(more.map(\.id)) == [1, 2, 3])
    }

    @Test func aMovingFaceKeepsItsID() {
        let tracker = IoUTracker()
        var id: UInt64?
        for i in 0..<10 {
            let tracks = tracker.update(with: [face(x: 100 + CGFloat(i) * 12)], at: at(Double(i) * 66))
            #expect(tracks.count == 1)
            if let id { #expect(tracks[0].id == id) } else { id = tracks[0].id }
        }
    }

    @Test func belowTheIoUThresholdStartsANewTrack() {
        let tracker = IoUTracker()
        let first = tracker.update(with: [face(x: 100)], at: at(0))
        // Moved 80 px on a 100 px box: IoU = 20·100 / (2·10000 − 2000) ≈ 0.11 < 0.3.
        let second = tracker.update(with: [face(x: 180)], at: at(66))
        #expect(second.count == 2)
        #expect(second.contains { $0.id == first[0].id })
        #expect(second.contains { $0.id != first[0].id })
    }

    @Test func crossingFacesKeepTheirIDsThanksToPrediction() {
        let tracker = IoUTracker()
        var idOfLeftMover: UInt64?
        var idOfRightMover: UInt64?
        for k in 0..<10 {
            let a = face(x: 100 + 40 * CGFloat(k))   // moving right
            let b = face(x: 400 - 40 * CGFloat(k))   // moving left
            let update = tracker.updateAssigning([a, b], at: at(Double(k) * 66))
            let idA = update.assignments.first { $0.detectionIndex == 0 }?.trackID
            let idB = update.assignments.first { $0.detectionIndex == 1 }?.trackID
            if k == 0 {
                idOfLeftMover = idA
                idOfRightMover = idB
            } else {
                #expect(idA == idOfLeftMover, "frame \(k)")
                #expect(idB == idOfRightMover, "frame \(k)")
            }
        }
    }

    @Test func tracksExpireAfterTheTimeout() {
        let tracker = IoUTracker()
        let id = tracker.update(with: [face(x: 100)], at: at(0))[0].id
        #expect(tracker.update(with: [], at: at(400)).map(\.id) == [id])
        #expect(tracker.update(with: [], at: at(501)).isEmpty)
        #expect(!tracker.contains(trackID: id))
    }

    @Test func atMostThreeTracksLargestFirst() {
        let tracker = IoUTracker()
        let update = tracker.updateAssigning([
            face(x: 0, size: 60), face(x: 100, size: 120), face(x: 300, size: 90), face(x: 500, size: 150),
        ], at: at(0))
        #expect(update.tracks.count == TrackerConstants.maxTracks)
        #expect(update.tracks.map(\.box.width) == [150, 120, 90])
        // The smallest face is not tracked and has no assignment.
        #expect(Set(update.assignments.map(\.detectionIndex)) == [1, 2, 3])
        #expect(update.assignments.map(\.trackID) == update.tracks.map(\.id))
    }
}

@Suite("IoUTracker prediction")
struct IoUTrackerPredictionTests {
    @Test func constantVelocityBetweenDetections() {
        let tracker = IoUTracker()
        tracker.update(with: [face(x: 100)], at: at(0))
        tracker.update(with: [face(x: 110)], at: at(100))   // 100 px/s to the right
        let predicted = tracker.tracks(at: at(150))
        #expect(predicted.count == 1)
        #expect(abs(predicted[0].box.rect.minX - 115) < 0.01)
    }

    @Test func predictionIsClampedToTheHorizon() {
        let tracker = IoUTracker()
        tracker.update(with: [face(x: 100)], at: at(0))
        tracker.update(with: [face(x: 110)], at: at(100))
        // 400 ms after the last detection, but extrapolation stops at 250 ms: 110 + 100·0.25.
        let predicted = tracker.tracks(at: at(500))
        #expect(abs(predicted[0].box.rect.minX - 135) < 0.01)
    }

    @Test func speedIsClamped() {
        let config = TrackerConfiguration(iouThreshold: 0.0001)
        let tracker = IoUTracker(configuration: config)
        tracker.update(with: [face(x: 100, size: 400)], at: at(0))
        tracker.update(with: [face(x: 400, size: 400)], at: at(10))   // 30 000 px/s
        let predicted = tracker.tracks(at: at(110))
        let moved = predicted[0].box.rect.minX - 400
        #expect(abs(moved - CGFloat(config.maxSpeedPxPerSecond) * 0.1) < 0.5)
    }
}

@Suite("IoUTracker embedding cache")
struct IoUTrackerCacheTests {
    private func trackedOnce(_ tracker: IoUTracker, quality: Float = 0.6) -> UInt64 {
        tracker.update(with: [face(x: 100, quality: quality)], at: at(0))[0].id
    }

    @Test func neverEmbeddedNeedsEmbedding() {
        let tracker = IoUTracker()
        #expect(tracker.needsEmbedding(trackID: trackedOnce(tracker), at: at(0)))
    }

    @Test func aStillFaceIsNotReEmbeddedUntilTheInterval() {
        let tracker = IoUTracker()
        let id = trackedOnce(tracker)
        tracker.recordEmbedding(trackID: id, at: at(0), center: CGPoint(x: 150, y: 450), quality: face(x: 100).quality)
        #expect(!tracker.needsEmbedding(trackID: id, at: at(100)))
        tracker.update(with: [face(x: 100)], at: at(499))
        #expect(!tracker.needsEmbedding(trackID: id, at: at(499)))
        #expect(tracker.needsEmbedding(trackID: id, at: at(500)))
    }

    @Test func movingMoreThan15PxTriggersReEmbedding() {
        let tracker = IoUTracker()
        let id = trackedOnce(tracker)
        tracker.recordEmbedding(trackID: id, at: at(0), center: CGPoint(x: 150, y: 450), quality: face(x: 100).quality)
        tracker.update(with: [face(x: 114)], at: at(66))   // moved 14 px
        #expect(!tracker.needsEmbedding(trackID: id, at: at(66)))
        tracker.update(with: [face(x: 117)], at: at(132))  // 17 px from the embedded centre
        #expect(tracker.needsEmbedding(trackID: id, at: at(132)))
    }

    @Test func betterQualityTriggersReEmbeddingButJitterDoesNot() {
        let tracker = IoUTracker()
        let id = trackedOnce(tracker, quality: 0.50)
        tracker.recordEmbedding(trackID: id, at: at(0), center: CGPoint(x: 150, y: 450),
                                quality: face(x: 100, quality: 0.50).quality)
        tracker.update(with: [face(x: 100, quality: 0.53)], at: at(66))
        #expect(!tracker.needsEmbedding(trackID: id, at: at(66)), "a 0.03 rise is jitter")
        tracker.update(with: [face(x: 100, quality: 0.56)], at: at(132))
        #expect(tracker.needsEmbedding(trackID: id, at: at(132)), "a 0.06 rise counts")
    }

    @Test func unknownTracksNeverNeedEmbedding() {
        #expect(!IoUTracker().needsEmbedding(trackID: 42, at: at(0)))
    }

    @Test func aMatchStaysOnTheTrackUntilReplaced() {
        let tracker = IoUTracker()
        let id = trackedOnce(tracker)
        let ann = Identity(displayName: "Ann")
        tracker.recordMatch(trackID: id, result: .known(ann, similarity: 0.8))
        let next = tracker.update(with: [face(x: 102)], at: at(66))
        #expect(next[0].match == .known(ann, similarity: 0.8))
        tracker.recordMatch(trackID: id, result: .unknown(bestSimilarity: 0.3))
        #expect(tracker.tracks(at: at(70))[0].match == .unknown(bestSimilarity: 0.3))
    }
}
