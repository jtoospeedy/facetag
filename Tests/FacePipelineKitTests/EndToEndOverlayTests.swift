import CoreGraphics
import FacePipelineKit
import FaceTagCore
import Foundation
import LatencyKit
import MWDATDisplay
import os
import OverlayKit
import Testing

/// Gate 4 end-to-end integration pass, real Vision + Core ML:
/// replayed fixture frames → `FacePipeline.run` → `OverlayController` → `DisplayRenderer` →
/// a recording display.
///
/// The replay has three people with blank gaps between them, so tracks expire between
/// people. Two people are enrolled (templates from close-ups, as in Gate 2); the third
/// is not, and must show "?". Checks:
///
/// - Frame-drop discipline: at most one frame waiting (plus one being detected) at any
///   sample; `in == detected + dropped` at the end; drops counted at 30 fps.
/// - Detection runs in the 10–15 fps band.
/// - Each enrolled person's own "Name 0.xx" label reaches the display tree while they're in
///   view. The unenrolled person gets "?" and never a name.
@Suite("End to end: replay → pipeline → overlay → display (private fixtures)",
       .serialized,
       .enabled(if: PrivateFixtures.people.count >= 3, "needs three people in Tests/Fixtures/Private"),
       .enabled(if: VisionTestEnvironment.landmarksAreReliable,
                "Vision landmarks are broken on the iOS Simulator; run on a device or My Mac (Designed for iPad)"))
struct EndToEndOverlayTests {
    /// Stream px → display px: aspect-fit 720×1280 into 600×600, centred.
    struct AspectFit: DisplayCoordinateMapping {
        var displaySize: CGSize { CGSize(width: 600, height: 600) }
        private var scale: CGFloat { 600.0 / 1280.0 }
        private var offsetX: CGFloat { (600 - 720 * scale) / 2 }
        func displayRect(forStreamRect rect: CGRect) -> CGRect {
            CGRect(x: rect.minX * scale + offsetX, y: rect.minY * scale, width: rect.width * scale, height: rect.height * scale)
        }
        func displayShift(forRotation radians: SIMD3<Float>) -> CGVector { .zero }
        var motionClockOffsetMs: Double { 0 }
    }

    /// Records every sent tree with the time it completed.
    final class RecordingDisplay: DisplaySending {
        let sends = OSAllocatedUnfairLock<[(time: MonotonicTime, texts: [String])]>(initialState: [])
        func sendRoot(_ root: FlexBox) async throws {
            try await Task.sleep(for: .milliseconds(20))   // a quick BLE send
            let texts = Self.texts(in: root)
            sends.withLock { $0.append((.now(), texts)) }
        }
        func clearDisplay() async throws {
            sends.withLock { $0.append((.now(), [])) }
        }
        static func texts(in box: FlexBox) -> [String] {
            box.children.flatMap { child -> [String] in
                if let text = child as? MWDATDisplay.Text { return [text.content] }
                if let nested = child as? FlexBox { return texts(in: nested) }
                return []
            }
        }
    }

    struct Segment {
        let person: String?          // nil: blank frames
        let frame: CameraFrame?
        let seconds: Double
    }

    /// A held-out photo of `person` whose largest face passes the recognition gate at
    /// 720×1280 (and, if enrolled, is named correctly by `processFrame`).
    static func heldOutFrame(of person: String, heldOut: [PrivateFixtures.Photo], enrolled: Set<String>,
                             pipeline: FacePipeline, templates: [IdentityTemplate]) async throws -> CameraFrame? {
        for photo in heldOut where photo.person == person {
            let frame = try PrivateFixtures.frame(for: photo)
            guard let face = try await pipeline.processFrame(frame, templates: templates).first,
                  face.embedding != nil else { continue }
            if !enrolled.contains(person) || face.match.identity?.displayName == person { return frame }
        }
        return nil
    }

    static func blankFrame() throws -> CameraFrame {
        let buffer = try SyntheticImages.makeBGRABuffer(width: 720, height: 1280)
        try SyntheticImages.draw(into: buffer) { context in
            context.setFillColor(gray: 0, alpha: 1)
            context.fill(CGRect(x: 0, y: 0, width: 720, height: 1280))
        }
        return CameraFrame(pixelBuffer: buffer, arrivalTime: .now(), sequence: 0)
    }

    @Test(arguments: [15.0, 30.0])
    func replayReachesTheDisplayWithTheRightLabels(fps: Double) async throws {
        let run = try await RangeRun.shared.result()
        let all = run.templates
        let people = PrivateFixtures.people
        let unknownPerson = try #require(people.last)
        let templates = all.filter { $0.identity.displayName != unknownPerson }
        let enrolled = Set(templates.map(\.identity.displayName))
        #expect(enrolled.count >= 2)

        let check = FacePipeline(detector: VisionFaceDetector(), aligner: FivePointAligner(),
                                 embedder: CoreMLFaceEmbedder(), matcher: CosineMatcher(), latency: .init())
        var segments: [Segment] = []
        let blank = try Self.blankFrame()
        for person in Array(enrolled).sorted() + [unknownPerson] {
            let frame = try #require(try await Self.heldOutFrame(of: person, heldOut: run.heldOut, enrolled: enrolled,
                                                                 pipeline: check, templates: templates),
                                     "\(person): no usable held-out photo")
            if !segments.isEmpty { segments.append(Segment(person: nil, frame: blank, seconds: 1.0)) }
            segments.append(Segment(person: person, frame: frame, seconds: 2.0))
        }

        let latency = LatencyTracker()
        let pipeline = FacePipeline(detector: VisionFaceDetector(latency: latency), aligner: FivePointAligner(latency: latency),
                                    embedder: CoreMLFaceEmbedder(latency: latency), matcher: CosineMatcher(), latency: latency)
        let display = RecordingDisplay()
        let renderer = DisplayRenderer(strategy: .iconLabel, mapping: AspectFit(), latency: latency)
        renderer.attach(display)
        let controller = OverlayController(renderer: renderer, streamSize: CGSize(width: 720, height: 1280))

        let (frames, input) = AsyncStream.makeStream(of: CameraFrame.self)
        let events = pipeline.run(frames: frames, templates: { templates })
        let consumer = Task {
            for await event in events {
                switch event {
                case .tracksUpdated(let tracks, let t): controller.tracksUpdated(tracks, frameTime: t)
                case .matched(let id, let result, let t): controller.matched(trackID: id, result: result, frameTime: t)
                }
            }
        }

        // Produce at `fps`, recording when each segment starts, and sampling the backlog.
        var windows: [(person: String?, start: MonotonicTime, end: MonotonicTime)] = []
        var maxBacklog = 0
        var sequence: UInt64 = 0
        let started = MonotonicTime.now()
        for segment in segments {
            let start = MonotonicTime.now()
            let count = Int(segment.seconds * fps)
            for _ in 0..<count {
                sequence += 1
                if let frame = segment.frame {
                    input.yield(CameraFrame(pixelBuffer: frame.pixelBuffer, arrivalTime: .now(), sequence: sequence))
                }
                try await Task.sleep(for: .seconds(1 / fps))
                let c = pipeline.liveCounters()
                maxBacklog = max(maxBacklog, c.framesIn - c.framesDetected - Int(c.framesDropped))
            }
            windows.append((segment.person, start, .now()))
        }
        let elapsed = MonotonicTime.now().seconds(since: started)
        input.finish()
        await consumer.value
        await renderer.waitUntilIdle()

        let c = pipeline.liveCounters()
        let detectionFPS = Double(c.framesDetected) / elapsed
        print(String(format: "E2E|fps=%.0f|in=%d|detected=%d|dropped=%llu|maxBacklog=%d|detectionFPS=%.1f|sends=%d|embedded=%d|cacheHits=%d",
                     fps, c.framesIn, c.framesDetected, c.framesDropped, maxBacklog, detectionFPS,
                     renderer.counters().sendsCompleted, c.facesEmbedded, c.cacheHits))

        // Frame-drop discipline.
        #expect(maxBacklog <= 2, "one frame waiting + one in detection at most; saw \(maxBacklog)")
        #expect(c.framesIn == c.framesDetected + Int(c.framesDropped))
        if fps > 15 { #expect(c.framesDropped > 0, "at 30 fps the detector must drop frames") }
        #expect(detectionFPS >= 10 && detectionFPS <= 15.5, "detection at \(detectionFPS) fps")

        // Labels per window: what the display showed during it, meaning the tree on screen
        // when the window began plus every send that completed inside it. A new face's box and
        // label go out within the first frames, and a still face then sends nothing more
        // (change gating), so "sends inside the window" alone would miss them.
        let sends = display.sends.withLock { $0 }.sorted { $0.time < $1.time }
        for window in windows {
            let onScreenAtStart = sends.last { $0.time <= window.start }?.texts ?? []
            let texts = onScreenAtStart + sends.filter { $0.time > window.start && $0.time <= window.end }.flatMap { $0.texts }
            let names = texts.filter { $0 != RecognitionConstants.unknownLabel }
            print("E2E-WINDOW|fps=\(Int(fps))|\(window.person ?? "blank")|labels=\(Set(texts).sorted())")
            switch window.person {
            case nil:
                break
            case let person? where enrolled.contains(person):
                #expect(names.contains { $0.range(of: "^\(person) 0\\.\\d\\d$", options: .regularExpression) != nil },
                        "\(person)'s label never reached the display: \(Set(texts))")
                #expect(names.allSatisfy { $0.hasPrefix(person + " ") }, "\(person) window showed \(Set(names))")
            case let person?:
                #expect(texts.contains(RecognitionConstants.unknownLabel), "\(person) (not enrolled) should show ?")
                #expect(names.isEmpty, "\(person) (not enrolled) was named \(Set(names))")
            }
        }
    }
}
