import CoreGraphics
import CoreVideo
import FacePipelineKit
import FaceTagCore
import Foundation
import LatencyKit
import Testing

/// One 150 px face per frame, with a fixed capture quality.
private final class StillFaceDetector: FaceDetecting {
    let captureQuality: Float
    init(captureQuality: Float) { self.captureQuality = captureQuality }

    func detect(in frame: CameraFrame) async throws -> [FaceDetection] {
        let box = FaceBox(x: 285, y: 500, width: 150, height: 150)
        let landmarks = FaceLandmarks5(leftEye: CGPoint(x: 330, y: 550), rightEye: CGPoint(x: 390, y: 550),
                                       nose: CGPoint(x: 360, y: 580), mouthLeft: CGPoint(x: 335, y: 610),
                                       mouthRight: CGPoint(x: 385, y: 610))
        let quality = FaceQuality(captureQuality: captureQuality, faceWidthPx: 150, yawDegrees: 0, rollDegrees: 0,
                                  sharpness: FaceQuality.sharpnessNotMeasured)
        return [FaceDetection(box: box, landmarks: landmarks, quality: quality,
                              frameSequence: frame.sequence, frameTime: frame.arrivalTime)]
    }
}

private final class SharpAligner: FaceAligning {
    func align(_ detection: FaceDetection, in frame: CameraFrame) throws -> AlignedFace {
        var aligned = detection
        aligned.quality?.sharpness = 500
        return AlignedFace(pixelBuffer: try buffer(112, 112), detection: aligned)
    }
}

private final class FixedEmbedder: FaceEmbedder {
    func embed(_ face: AlignedFace) async throws -> FaceEmbedding {
        var v = [Float](repeating: 0, count: RecognitionConstants.embeddingDimension)
        v[Int(face.detection.frameSequence) % v.count] = 1
        return FaceEmbedding(normalizing: v)!
    }
}

private func buffer(_ width: Int, _ height: Int) throws -> CVPixelBuffer {
    var buffer: CVPixelBuffer?
    let status = CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
    guard status == kCVReturnSuccess, let buffer else { throw CocoaError(.featureUnsupported) }
    return buffer
}

private func pipeline(captureQuality: Float) -> FacePipeline {
    FacePipeline(detector: StillFaceDetector(captureQuality: captureQuality), aligner: SharpAligner(),
                 embedder: FixedEmbedder(), matcher: CosineMatcher(), latency: LatencyTracker())
}

/// `count` frames, 100 ms apart on the frame clock, then the stream ends (or stays open).
private func frames(_ count: Int, finish: Bool = true) throws -> AsyncStream<CameraFrame> {
    let (stream, continuation) = AsyncStream.makeStream(of: CameraFrame.self)
    for i in 0..<count {
        continuation.yield(CameraFrame(pixelBuffer: try buffer(16, 16),
                                       arrivalTime: MonotonicTime(nanoseconds: UInt64(i) * 100_000_000),
                                       sequence: UInt64(i)))
    }
    if finish { continuation.finish() }
    return stream
}

private final class ProgressLog: Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var entries: [LiveEnrollmentCapture.Progress] = []
    func add(_ p: LiveEnrollmentCapture.Progress) { lock.withLock { entries.append(p) } }
    var all: [LiveEnrollmentCapture.Progress] { lock.withLock { entries } }
}

@Suite("Live enrollment capture")
struct LiveEnrollmentCaptureTests {
    @Test func takesFiveFramesAtLeast300msApartThenStops() async throws {
        let capture = LiveEnrollmentCapture(pipeline: pipeline(captureQuality: 0.8), timeout: 10)
        let outcome = await capture.run(frames: try frames(40))
        guard case .completed(let captures) = outcome else {
            Issue.record("expected completed, got \(outcome)")
            return
        }
        #expect(captures.map(\.frameSequence) == [0, 3, 6, 9, 12])
        for (a, b) in zip(captures, captures.dropFirst()) {
            #expect(b.frameTime.seconds(since: a.frameTime) >= EnrollmentConstants.liveCaptureSpacing - 1e-9)
        }
    }

    @Test func framesFailingTheEnrollmentGateAreNotTaken() async throws {
        let log = ProgressLog()
        let capture = LiveEnrollmentCapture(pipeline: pipeline(captureQuality: 0.4), timeout: 10)
        let outcome = await capture.run(frames: try frames(6)) { log.add($0) }
        guard case .sourceEnded(let captures) = outcome else {
            Issue.record("expected sourceEnded, got \(outcome)")
            return
        }
        #expect(captures.isEmpty)
        #expect(log.all.count == 6)
        #expect(log.all.last?.lastRejection?.contains("image quality") == true)
    }

    @Test func timesOutWhenFramesStopArriving() async throws {
        let capture = LiveEnrollmentCapture(pipeline: pipeline(captureQuality: 0.8), timeout: 0.3)
        let outcome = await capture.run(frames: try frames(2, finish: false))
        guard case .timedOut(let captures) = outcome else {
            Issue.record("expected timedOut, got \(outcome)")
            return
        }
        #expect(captures.count == 1)   // frames 0 and 1 are only 100 ms apart
    }

    @Test func cancellingReturnsWhatWasCaptured() async throws {
        let capture = LiveEnrollmentCapture(pipeline: pipeline(captureQuality: 0.8), timeout: 30)
        let stream = try frames(1, finish: false)
        let task = Task { await capture.run(frames: stream) }
        try await Task.sleep(for: .milliseconds(200))
        task.cancel()
        let outcome = await task.value
        guard case .cancelled(let captures) = outcome else {
            Issue.record("expected cancelled, got \(outcome)")
            return
        }
        #expect(captures.count == 1)
    }
}
