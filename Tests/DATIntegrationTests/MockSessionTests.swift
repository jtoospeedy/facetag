import AVFoundation
import CoreVideo
import DATIntegration
import FaceTagCore
import Foundation
import Testing

/// End-to-end DAT tests against MockDeviceKit's simulated Meta Ray-Ban Display glasses.
/// Serialized: MockDeviceKit and the SDK are process-wide.
@Suite("DAT session with mock glasses", .serialized)
@MainActor
struct MockSessionTests {
    /// Polls `condition` on the main actor until it holds or `seconds` pass.
    func eventually(_ seconds: Double = 10, _ condition: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        return condition()
    }

    func withMockGlasses(feed: MockCameraFeed? = nil,
                         _ body: (MockGlassesController, DATSessionManager) async throws -> Void) async throws {
        _ = DATSessionManager.configureSDK()
        let mock = MockGlassesController()
        // Only the camera-frame test needs the (slow to encode) video; the rest never stream.
        try mock.pairDisplayGlasses(feed: feed ?? .phoneCamera(backFacing: true))
        #expect(await mock.waitUntilConnected(), "the simulated glasses never connected")
        let manager = DATSessionManager()
        do {
            try await body(mock, manager)
        } catch {
            await manager.stopSession()
            await mock.unpairAll()
            throw error
        }
        await manager.stopSession()
        await mock.unpairAll()
    }

    @Test func registrationIsMirrored() async throws {
        try await withMockGlasses { _, manager in
            manager.startObservingRegistration()
            #expect(await eventually { manager.registration == .registered }, "registration is \(manager.registration)")
        }
    }

    @Test func sessionDisplayAndMotionComeUp() async throws {
        try await withMockGlasses { mock, manager in
            try await manager.startSession(frameSourceKind: .mockGlasses)
            #expect(manager.sessionStatus == .started)
            #expect(manager.displayStatus == .running)
            #expect(manager.display != nil)
            #expect(manager.motionStatus == .ready, "motion: \(manager.motionStatus)")
            #expect(manager.cameraStatus == .ready, "camera: \(manager.cameraStatus)")
            #expect(manager.activeFrameSourceKind == .mockGlasses)
            #expect(mock.makeDisplayPreviewView() != nil)
        }
    }

    @Test func displaySendSucceedsOnTheMockDisplay() async throws {
        try await withMockGlasses { mock, manager in
            try await manager.startSession(frameSourceKind: .phoneCamera)
            let tapped = TapRecorder()
            try await manager.sendDiagnosticCard(detail: "Gate 3 bring-up", onTap: { tapped.record() })
            // The send itself is the check: it only succeeds once DisplayState is .started.
            // MockDisplayKit can't confirm content: sendClick(identifier:) returns true for any
            // identifier and doesn't run our onClick (Gate 3 finding), so the click is reported.
            #expect(mock.makeDisplayPreviewView() != nil, "no mock display preview")
            let clicked = mock.clickDisplay(identifier: DATSessionManager.diagnosticButtonLabel)
            let unknownClicked = mock.clickDisplay(identifier: "no-such-button")
            let callbackRan = await eventually(2) { tapped.count > 0 }
            print("MOCK-DISPLAY|clickAccepted=\(clicked)|unknownIdAccepted=\(unknownClicked)|onTapRan=\(callbackRan)")
            try await manager.clearDisplay()
        }
    }

    @Test func phoneCameraKindAttachesNoDATCamera() async throws {
        try await withMockGlasses { _, manager in
            try await manager.startSession(frameSourceKind: .phoneCamera)
            #expect(manager.sessionStatus == .started)
            #expect(manager.displayStatus == .running)
            #expect(!manager.frameSource.isAttached)
            if case .unavailable = manager.cameraStatus {} else {
                Issue.record("camera status \(manager.cameraStatus)")
            }
            await #expect(throws: DATIntegrationError.cameraNotAttached) { try await manager.frameSource.start() }
        }
    }

    @Test func replayedMotionArrivesAsGyroSamples() async throws {
        try await withMockGlasses { mock, manager in
            try await manager.startSession(frameSourceKind: .phoneCamera)
            guard manager.motionSource.isAttached else {
                Issue.record("Motion did not attach on the mock: \(manager.motionStatus)")
                return
            }
            let readings = (0..<60).map { i -> MockMotionReading in
                MockMotionReading(timestampNs: Int64(i) * 16_666_667,
                                  gyroscope: SIMD3(Float(i) * 0.01, -0.5, 0.25),
                                  origin: i % 10 == 9 ? .neuralBand : .glasses)
            }
            mock.replayMotion(readings)
            let samples = manager.motionSource.gyroSamples()
            try await manager.motionSource.start()
            let collected = await Collector.first(20, of: samples, within: .seconds(8))
            #expect(collected.count >= 10, "got \(collected.count) gyro samples")
            #expect(collected.allSatisfy { abs($0.angularVelocity.y + 0.5) < 1e-4 && abs($0.angularVelocity.z - 0.25) < 1e-4 })
            let status = manager.motionSource.status
            // Whether the mock keeps the per-sample source tag isn't documented; report it.
            print("MOCK-MOTION|received=\(status.received)|used=\(status.used)|neuralBandDropped=\(status.droppedNeuralBand)"
                  + "|unknownSource=\(status.unknownSource)|hz=\(status.measuredHz.map { String(format: "%.1f", $0) } ?? "-")")
            #expect(status.used >= UInt64(collected.count))
            #expect(await eventually(3) { manager.motionStatus == .running }, "motion: \(manager.motionStatus)")
            await manager.motionSource.stop()
        }
    }

    @Test func mockCameraDeliversBGRAFramesFromAVideoFeed() async throws {
        try await withMockGlasses(feed: .videoFile(try MockVideo.url())) { _, manager in
            try await manager.startSession(frameSourceKind: .mockGlasses)
            #expect(manager.frameSource.isAttached)
            let frames = manager.frameSource.frames()
            try await manager.frameSource.start()
            let received = await Collector.first(3, of: frames, within: .seconds(15))
            let status = manager.frameSource.status
            #expect(received.count >= 3,
                    "got \(received.count) frames; state \(status.state), sdk format \(status.sdkPixelFormat ?? "none")")
            for frame in received {
                #expect(CVPixelBufferGetPixelFormatType(frame.pixelBuffer) == kCVPixelFormatType_32BGRA)
                // Frames keep the size the SDK delivered (no hard-coded stream size downstream).
                #expect(frame.size == status.sdkFrameSize)
            }
            #expect(zip(received, received.dropFirst()).allSatisfy { $0.sequence < $1.sequence })
            print("MOCK-CAMERA|frames=\(received.count)|size=\(received.first.map { "\($0.width)x\($0.height)" } ?? "-")"
                  + "|sdkFormat=\(status.sdkPixelFormat ?? "-")|sdkSize=\(status.sdkFrameSize.map { "\(Int($0.width))x\(Int($0.height))" } ?? "-")|fps=\(status.delivery.measuredFPS.map { String(format: "%.1f", $0) } ?? "-")")
            await manager.frameSource.stop()
        }
    }

    @Test func stopSessionTearsEverythingDown() async throws {
        try await withMockGlasses { _, manager in
            try await manager.startSession(frameSourceKind: .mockGlasses)
            let frames = manager.frameSource.frames()
            await manager.stopSession()
            #expect(manager.sessionStatus == .stopped)
            #expect(manager.display == nil)
            #expect(manager.displayStatus == .off)
            #expect(manager.motionStatus == .off)
            #expect(manager.cameraStatus == .off)
            #expect(!manager.frameSource.isAttached)
            #expect(!manager.motionSource.isAttached)
            var iterator = frames.makeAsyncIterator()
            #expect(await iterator.next() == nil, "frame streams end with the session")
            // A new session can start afterwards.
            try await manager.startSession(frameSourceKind: .phoneCamera)
            #expect(manager.sessionStatus == .started)
        }
    }

    @Test func foldingTheGlassesEndsTheSession() async throws {
        try await withMockGlasses { mock, manager in
            try await manager.startSession(frameSourceKind: .phoneCamera)
            mock.fold()
            #expect(await eventually(10) { manager.sessionStatus == .stopped || manager.sessionStatus == .paused },
                    "status after fold: \(manager.sessionStatus)")
            print("MOCK-FOLD|status=\(manager.sessionStatus)|display=\(manager.displayStatus)|error=\(manager.lastError ?? "-")")
        }
    }

    @Test func startWithoutRegistrationFails() async throws {
        _ = DATSessionManager.configureSDK()
        let mock = MockGlassesController()
        defer { Task { await mock.unpairAll() } }
        // No mock glasses paired and MockDeviceKit disabled: the real SDK reports the
        // app's actual registration (none in the Simulator).
        await mock.unpairAll()
        let manager = DATSessionManager()
        if manager.refreshRegistration() == .registered {
            Issue.record("Simulator reports registered without MockDeviceKit; skipping")
            return
        }
        await #expect(throws: DATIntegrationError.notRegistered) {
            try await manager.startSession(frameSourceKind: .phoneCamera)
        }
        if case .failed = manager.sessionStatus {} else { Issue.record("status \(manager.sessionStatus)") }
    }
}

final class TapRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var taps = 0
    func record() { lock.withLock { taps += 1 } }
    var count: Int { lock.withLock { taps } }
}

enum Collector {
    /// Collects up to `count` elements, giving up after `limit`.
    static func first<T: Sendable>(_ count: Int, of stream: AsyncStream<T>, within limit: Duration) async -> [T] {
        await withTaskGroup(of: [T].self) { group in
            let box = Box<T>()
            group.addTask {
                for await element in stream {
                    box.append(element)
                    if box.count >= count { break }
                }
                return box.items
            }
            group.addTask {
                try? await Task.sleep(for: limit)
                return box.items
            }
            let result = await group.next() ?? []
            group.cancelAll()
            return result
        }
    }

    final class Box<T: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [T] = []
        func append(_ item: T) { lock.withLock { storage.append(item) } }
        var count: Int { lock.withLock { storage.count } }
        var items: [T] { lock.withLock { storage } }
    }
}

/// A short HEVC video generated on the fly (moving gradient), so the mock camera has a feed
/// without bundling media. Synthetic pixels only; no camera frames are stored.
enum MockVideo {
    enum VideoError: Error { case cannotWrite(String) }

    nonisolated(unsafe) private static var cached: URL?

    static func url() throws -> URL {
        if let cached, FileManager.default.fileExists(atPath: cached.path) { return cached }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("facetag-mock-feed.mp4")
        try? FileManager.default.removeItem(at: url)
        let width = 360, height = 640, frames = 30
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw VideoError.cannotWrite("HEVC encoding unavailable")
        }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        writer.add(input)
        guard writer.startWriting() else { throw VideoError.cannotWrite(writer.error?.localizedDescription ?? "start") }
        writer.startSession(atSourceTime: .zero)
        for i in 0..<frames {
            while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.005) }
            guard let pool = adaptor.pixelBufferPool else { throw VideoError.cannotWrite("no pool") }
            var buffer: CVPixelBuffer?
            CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
            guard let buffer else { throw VideoError.cannotWrite("no buffer") }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                let pixels = base.assumingMemoryBound(to: UInt8.self)
                for y in 0..<height {
                    let value = UInt8((y + i * 20) % 256)
                    memset(pixels + y * rowBytes, Int32(value), width * 4)
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 15))
        }
        input.markAsFinished()
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else {
            throw VideoError.cannotWrite(writer.error?.localizedDescription ?? "status \(writer.status.rawValue)")
        }
        cached = url
        return url
    }
}
