import CoreGraphics
import CoreVideo
import FacePipelineKit
import FaceTagCore
import Foundation
import LatencyKit
import os
import Testing

// MARK: - Fakes with controllable delays

/// Records when each piece of work started and ended (real phone clock).
private final class WorkLog: Sendable {
    struct Entry: Sendable {
        let tag: UInt64
        let start: MonotonicTime
        let end: MonotonicTime
    }

    private let entries = OSAllocatedUnfairLock<[Entry]>(initialState: [])

    func record(tag: UInt64, start: MonotonicTime) {
        let entry = Entry(tag: tag, start: start, end: .now())
        entries.withLock { $0.append(entry) }
    }

    var all: [Entry] { entries.withLock { $0 } }
}

/// One face per frame; the box comes from `box(sequence)`.
private final class FakeDetector: FaceDetecting {
    let delay: Duration
    let box: @Sendable (UInt64) -> FaceBox?
    let quality: Float
    let log = WorkLog()

    init(delay: Duration, quality: Float = 0.7, box: @escaping @Sendable (UInt64) -> FaceBox?) {
        self.delay = delay
        self.quality = quality
        self.box = box
    }

    func detect(in frame: CameraFrame) async throws -> [FaceDetection] {
        let start = MonotonicTime.now()
        if delay > .zero { try await Task.sleep(for: delay) }
        defer { log.record(tag: frame.sequence, start: start) }
        guard let box = box(frame.sequence) else { return [] }
        let landmarks = FaceLandmarks5(leftEye: CGPoint(x: box.rect.minX + 30, y: box.rect.minY + 40),
                                       rightEye: CGPoint(x: box.rect.minX + 70, y: box.rect.minY + 40),
                                       nose: CGPoint(x: box.center.x, y: box.center.y),
                                       mouthLeft: CGPoint(x: box.rect.minX + 35, y: box.rect.minY + 75),
                                       mouthRight: CGPoint(x: box.rect.minX + 65, y: box.rect.minY + 75))
        let q = FaceQuality(captureQuality: quality, faceWidthPx: Double(box.width), yawDegrees: 0, rollDegrees: 0,
                            sharpness: FaceQuality.sharpnessNotMeasured)
        return [FaceDetection(box: box, landmarks: landmarks, quality: q,
                              frameSequence: frame.sequence, frameTime: frame.arrivalTime)]
    }
}

/// Returns a 112×112 crop whose measured sharpness is `sharpness`.
private final class FakeAligner: FaceAligning {
    let sharpness: Double

    init(sharpness: Double = 500) {
        self.sharpness = sharpness
    }

    func align(_ detection: FaceDetection, in frame: CameraFrame) throws -> AlignedFace {
        var aligned = detection
        aligned.quality?.sharpness = sharpness
        return AlignedFace(pixelBuffer: try makeBuffer(width: 112, height: 112), detection: aligned)
    }
}

/// Embeds to a fixed unit vector after `delay`, logging each call.
private final class FakeEmbedder: FaceEmbedder {
    let delay: Duration
    let log = WorkLog()

    init(delay: Duration) {
        self.delay = delay
    }

    func embed(_ face: AlignedFace) async throws -> FaceEmbedding {
        let start = MonotonicTime.now()
        if delay > .zero { try await Task.sleep(for: delay) }
        log.record(tag: face.detection.frameSequence, start: start)
        return annEmbedding
    }
}

private let annEmbedding = FaceEmbedding(normalizing: (0..<RecognitionConstants.embeddingDimension).map { Float($0 % 7) + 1 })!
private let ann = Identity(displayName: "Ann")
private let annTemplates = [IdentityTemplate(identity: ann, embeddings: [annEmbedding])]

private func makeBuffer(width: Int, height: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw CocoaError(.featureUnsupported) }
    return buffer
}

private func frame(_ sequence: UInt64, at time: MonotonicTime) throws -> CameraFrame {
    CameraFrame(pixelBuffer: try makeBuffer(width: 16, height: 16), arrivalTime: time, sequence: sequence)
}

private func pipeline(detector: FakeDetector, aligner: FakeAligner = FakeAligner(), embedder: FakeEmbedder,
                      minInterval: TimeInterval = 0) -> FacePipeline {
    FacePipeline(detector: detector, aligner: aligner, embedder: embedder, matcher: CosineMatcher(),
                 latency: LatencyTracker(),
                 liveConfiguration: LivePipelineConfiguration(minDetectionInterval: minInterval))
}

private func collect(_ events: AsyncStream<PipelineEvent>) async -> [PipelineEvent] {
    var all: [PipelineEvent] = []
    for await event in events { all.append(event) }
    return all
}

private let stillBox = FaceBox(x: 300, y: 500, width: 120, height: 120)

// MARK: - Tests

@Suite("Live pipeline (FacePipeline.run)", .serialized)
struct LivePipelineTests {
    @Test func aFastProducerDropsStaleFramesAndNeverQueues() async throws {
        let detector = FakeDetector(delay: .milliseconds(20)) { _ in stillBox }
        let embedder = FakeEmbedder(delay: .zero)
        let p = pipeline(detector: detector, embedder: embedder)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let producer = Task {
            for i in 1...100 {
                input.yield(try frame(UInt64(i), at: .now()))
                try await Task.sleep(for: .milliseconds(2))
            }
            input.finish()
        }
        let events = await collect(p.run(frames: frames, templates: { annTemplates }))
        try await producer.value

        let c = p.liveCounters()
        #expect(c.framesIn == 100)
        #expect(c.framesDropped > 0, "detection is 10× slower than the producer")
        // Every frame was either detected or replaced: there was never a queue.
        #expect(UInt64(c.framesDetected) + c.framesDropped == UInt64(c.framesIn))
        let seen = detector.log.all.map(\.tag)
        #expect(seen == seen.sorted(), "frames are taken oldest to newest, never reordered")
        #expect(seen.last == 100, "the newest frame is always processed")
        #expect(events.contains { if case .tracksUpdated = $0 { true } else { false } })
    }

    @Test func detectionOfTheNextFrameOverlapsEmbeddingOfThePrevious() async throws {
        // A face that moves 40 px per frame, so every frame needs a new embedding.
        let detector = FakeDetector(delay: .milliseconds(30)) { s in FaceBox(x: 100 + CGFloat(s % 2) * 40, y: 500, width: 120, height: 120) }
        let embedder = FakeEmbedder(delay: .milliseconds(80))
        let p = pipeline(detector: detector, embedder: embedder)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let producer = Task {
            for i in 1...8 {
                input.yield(try frame(UInt64(i), at: .now()))
                try await Task.sleep(for: .milliseconds(40))
            }
            try await Task.sleep(for: .milliseconds(200))
            input.finish()
        }
        _ = await collect(p.run(frames: frames, templates: { annTemplates }))
        try await producer.value

        let detections = detector.log.all, embeddings = embedder.log.all
        #expect(!embeddings.isEmpty)
        let overlapping = embeddings.contains { e in
            detections.contains { d in d.tag > e.tag && d.start < e.end && e.start < d.end }
        }
        #expect(overlapping, "a later frame's detection should run while an earlier crop is embedding")
    }

    @Test func tierOneAlwaysPrecedesTierTwoForTheSameFrame() async throws {
        let detector = FakeDetector(delay: .milliseconds(5)) { s in FaceBox(x: 100 + CGFloat(s) * 20, y: 500, width: 120, height: 120) }
        let embedder = FakeEmbedder(delay: .milliseconds(10))
        let p = pipeline(detector: detector, embedder: embedder)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let producer = Task {
            for i in 1...20 {
                input.yield(try frame(UInt64(i), at: .now()))
                try await Task.sleep(for: .milliseconds(15))
            }
            try await Task.sleep(for: .milliseconds(100))
            input.finish()
        }
        let events = await collect(p.run(frames: frames, templates: { annTemplates }))
        try await producer.value

        var boxFrames = Set<MonotonicTime>()
        var matches = 0
        for event in events {
            switch event {
            case .tracksUpdated(_, let frameTime):
                boxFrames.insert(frameTime)
            case .matched(_, let result, let frameTime):
                matches += 1
                #expect(boxFrames.contains(frameTime), "label arrived before its frame's boxes")
                #expect(result.identity == ann)
            }
        }
        #expect(matches > 0)
    }

    @Test func theCacheStopsReEmbeddingAStillFaceUntil500ms() async throws {
        let detector = FakeDetector(delay: .zero) { _ in stillBox }
        let embedder = FakeEmbedder(delay: .zero)
        let p = pipeline(detector: detector, embedder: embedder)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let start = MonotonicTime(nanoseconds: 1_000_000_000_000)
        let events = p.run(frames: frames, templates: { annTemplates })

        // Frames carry synthetic arrival times 33 ms apart (0…792 ms); each is sent only
        // after the previous one's boxes came back and any embedding has settled.
        var sent = 0
        input.yield(try frame(0, at: start))
        sent += 1
        for await event in events {
            guard case .tracksUpdated = event else { continue }
            try await Task.sleep(for: .milliseconds(15))
            if sent == 25 { input.finish(); continue }
            input.yield(try frame(UInt64(sent), at: start.adding(seconds: Double(sent) * 0.033)))
            sent += 1
        }

        let c = p.liveCounters()
        #expect(c.framesDetected == 25)
        // Embedded at 0 ms, then not again until the first frame at least 500 ms later (528 ms).
        #expect(c.facesEmbedded == 2)
        #expect(c.cacheHits == 23)
    }

    @Test func cancellingTheConsumerStopsBothTasks() async throws {
        let detector = FakeDetector(delay: .milliseconds(5)) { s in FaceBox(x: 100 + CGFloat(s % 3) * 30, y: 500, width: 120, height: 120) }
        let embedder = FakeEmbedder(delay: .milliseconds(5))
        let p = pipeline(detector: detector, embedder: embedder)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let producer = Task {
            var i: UInt64 = 0
            while !Task.isCancelled {
                i += 1
                input.yield(try frame(i, at: .now()))
                try? await Task.sleep(for: .milliseconds(5))
            }
        }
        let events = p.run(frames: frames, templates: { annTemplates })
        let consumer = Task {
            var n = 0
            for await _ in events { n += 1 }
            return n
        }
        try await Task.sleep(for: .milliseconds(200))
        consumer.cancel()
        let received = await consumer.value
        #expect(received > 0)

        try await Task.sleep(for: .milliseconds(100))
        let detectedAfterCancel = detector.log.all.count
        let embeddedAfterCancel = embedder.log.all.count
        try await Task.sleep(for: .milliseconds(300))
        #expect(detector.log.all.count == detectedAfterCancel, "detection kept running after cancellation")
        #expect(embedder.log.all.count == embeddedAfterCancel, "embedding kept running after cancellation")
        producer.cancel()
    }

    @Test func aQualityRejectedFaceIsNeverNamed() async throws {
        // Capture quality 0.1 is below the recognition gate's 0.3.
        let detector = FakeDetector(delay: .milliseconds(2), quality: 0.1) { _ in stillBox }
        let embedder = FakeEmbedder(delay: .zero)
        let p = pipeline(detector: detector, embedder: embedder)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let producer = Task {
            for i in 1...10 {
                input.yield(try frame(UInt64(i), at: .now()))
                try await Task.sleep(for: .milliseconds(10))
            }
            input.finish()
        }
        let events = await collect(p.run(frames: frames, templates: { annTemplates }))
        try await producer.value

        #expect(!events.contains { if case .matched = $0 { true } else { false } })
        #expect(embedder.log.all.isEmpty)
        #expect(p.liveCounters().qualityRejected > 0)
    }

    @Test func aBlurryAlignedFaceIsNeverNamed() async throws {
        let detector = FakeDetector(delay: .milliseconds(2)) { _ in stillBox }
        let embedder = FakeEmbedder(delay: .zero)
        let p = pipeline(detector: detector, aligner: FakeAligner(sharpness: 1), embedder: embedder)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let producer = Task {
            for i in 1...5 {
                input.yield(try frame(UInt64(i), at: .now()))
                try await Task.sleep(for: .milliseconds(10))
            }
            input.finish()
        }
        let events = await collect(p.run(frames: frames, templates: { annTemplates }))
        try await producer.value
        #expect(!events.contains { if case .matched = $0 { true } else { false } })
    }

    @Test func theStreamFinishesWhenFramesEnd() async throws {
        let detector = FakeDetector(delay: .zero) { _ in nil }
        let p = pipeline(detector: detector, embedder: FakeEmbedder(delay: .zero))
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        input.yield(try frame(1, at: .now()))
        input.finish()
        let events = await collect(p.run(frames: frames, templates: { [] }))
        #expect(events.count == 1)
        if case .tracksUpdated(let tracks, _) = events.first { #expect(tracks.isEmpty) } else { Issue.record("expected tracksUpdated") }
    }

    @Test func detectionIsCappedNearTheTargetRate() async throws {
        let detector = FakeDetector(delay: .zero) { _ in stillBox }
        let p = pipeline(detector: detector, embedder: FakeEmbedder(delay: .zero), minInterval: 1.0 / 15)
        let (frames, input) = AsyncStream<CameraFrame>.makeStream()
        let began = MonotonicTime.now()
        let producer = Task {
            for i in 1...60 {   // about 600 ms of 100 fps input
                input.yield(try frame(UInt64(i), at: .now()))
                try await Task.sleep(for: .milliseconds(10))
            }
            input.finish()
        }
        _ = await collect(p.run(frames: frames, templates: { annTemplates }))
        try await producer.value
        let elapsed = MonotonicTime.now().seconds(since: began)
        let detected = p.liveCounters().framesDetected
        // At most one detection per 1/15 s, plus the final pending frame.
        let ceiling = Int((elapsed * 15).rounded(.up)) + 1
        #expect(detected <= ceiling, "detected \(detected) frames in \(elapsed) s (ceiling \(ceiling))")
        #expect(detected >= 5, "detected \(detected) frames")
    }
}
