import CoreGraphics
import CoreVideo
import FaceTagCore
import Foundation
import os
import Testing
@testable import PhoneCamera

// MARK: - Helpers

enum TestBuffers {
    static func bgra(width: Int, height: Int, fill: UInt8 = 128) -> CVPixelBuffer {
        var buffer: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [CFString: Any]()]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &buffer)
        guard let buffer else { fatalError("CVPixelBufferCreate failed") }
        CVPixelBufferLockBaseAddress(buffer, [])
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            memset(base, Int32(fill), CVPixelBufferGetBytesPerRow(buffer) * height)
        }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        return buffer
    }
}

/// Stands in for AVFoundation: the test pushes buffers through the same callbacks.
final class FakeCaptureDriver: CameraCaptureDriving, @unchecked Sendable {
    private let lock = NSLock()
    private var onFrame: (@Sendable (CVPixelBuffer) -> Void)?
    private var onLateDrop: (@Sendable () -> Void)?
    private(set) var startCount = 0
    private(set) var stopCount = 0
    private(set) var lastConfiguration: PhoneCameraConfiguration?
    var startError: PhoneCameraError?

    func start(configuration: PhoneCameraConfiguration,
               onFrame: @escaping @Sendable (CVPixelBuffer) -> Void,
               onLateDrop: @escaping @Sendable () -> Void) async throws {
        try lock.withLock {
            if let startError { throw startError }
            startCount += 1
            lastConfiguration = configuration
            self.onFrame = onFrame
            self.onLateDrop = onLateDrop
        }
    }

    func stop() async {
        lock.withLock {
            stopCount += 1
            onFrame = nil
        }
    }

    func push(_ buffer: CVPixelBuffer) {
        let callback = lock.withLock { onFrame }
        callback?(buffer)
    }

    func reportLateDrop() {
        let callback = lock.withLock { onLateDrop }
        callback?()
    }
}

// MARK: - Format selection

@Suite("Capture format selection")
struct CaptureFormatSelectionTests {
    let config = PhoneCameraConfiguration.default  // 720×1280 portrait → 1280×720 native, 15 fps

    func candidate(_ index: Int, _ w: Int, _ h: Int, fps: ClosedRange<Double> = 1...60) -> CaptureFormatCandidate {
        CaptureFormatCandidate(index: index, width: w, height: h, minFrameRate: fps.lowerBound, maxFrameRate: fps.upperBound)
    }

    @Test func prefersExactSize() {
        let formats = [candidate(0, 1920, 1080), candidate(1, 1280, 720), candidate(2, 640, 480)]
        #expect(CaptureFormatSelector.select(from: formats, for: config)?.index == 1)
    }

    @Test func exactTieGoesToLowerIndex() {
        let formats = [candidate(3, 1280, 720), candidate(1, 1280, 720)]
        #expect(CaptureFormatSelector.select(from: formats, for: config)?.index == 1)
    }

    @Test func otherwiseSmallestLargerFormat() {
        let formats = [candidate(0, 3840, 2160), candidate(1, 1920, 1080), candidate(2, 640, 480)]
        #expect(CaptureFormatSelector.select(from: formats, for: config)?.index == 1)
    }

    @Test func otherwiseLargestSmallerFormat() {
        let formats = [candidate(0, 640, 480), candidate(1, 960, 540), candidate(2, 352, 288)]
        #expect(CaptureFormatSelector.select(from: formats, for: config)?.index == 1)
    }

    @Test func skipsFormatsThatCannotDoTheFrameRate() {
        let formats = [candidate(0, 1280, 720, fps: 30...60), candidate(1, 1920, 1080, fps: 1...30)]
        #expect(CaptureFormatSelector.select(from: formats, for: config)?.index == 1)
    }

    @Test func nilWhenNothingSupportsTheFrameRate() {
        let formats = [candidate(0, 1280, 720, fps: 30...60)]
        #expect(CaptureFormatSelector.select(from: formats, for: config) == nil)
    }

    @Test func defaultsMatchTheGlassesStream() {
        #expect(config.position == .back)
        #expect(config.targetPortraitSize == CGSize(width: StreamConstants.width, height: StreamConstants.height))
        #expect(config.targetLandscapeSize == CGSize(width: 1280, height: 720))
        #expect(config.frameRate == Double(StreamConstants.frameRate))
    }
}

// MARK: - Frame source discipline

@Suite("Phone camera frame source", .serialized)
struct PhoneCameraFrameSourceTests {
    @Test func startPassesConfigurationAndIsIdempotent() async throws {
        let driver = FakeCaptureDriver()
        let source = PhoneCameraFrameSource(configuration: PhoneCameraConfiguration(position: .front), driver: driver)
        try await source.start()
        try await source.start()
        #expect(driver.startCount == 1)
        #expect(driver.lastConfiguration?.position == .front)
        #expect(source.status.isRunning)
        await source.stop()
        #expect(!source.status.isRunning)
        #expect(driver.stopCount == 1)
    }

    @Test func startErrorsPropagate() async {
        let driver = FakeCaptureDriver()
        driver.startError = .permissionDenied
        let source = PhoneCameraFrameSource(driver: driver)
        await #expect(throws: PhoneCameraError.permissionDenied) { try await source.start() }
        #expect(!source.status.isRunning)
    }

    @Test func neverMoreThanOnePendingFrameAndNewestWins() async throws {
        let driver = FakeCaptureDriver()
        let source = PhoneCameraFrameSource(driver: driver)
        let frames = source.frames()
        try await source.start()
        // Five frames arrive while nobody is consuming.
        for fill in UInt8(10)...UInt8(14) {
            driver.push(TestBuffers.bgra(width: 720, height: 1280, fill: fill))
        }
        var iterator = frames.makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first.sequence == 5, "the consumer must get the newest frame")
        #expect(source.status.delivery.dropped == 4)
        // Nothing else was pending.
        await source.stop()
        #expect(await iterator.next() == nil, "stop() ends the stream")
    }

    @Test func framesCarrySequenceAndMonotonicArrival() async throws {
        let driver = FakeCaptureDriver()
        let source = PhoneCameraFrameSource(driver: driver)
        let frames = source.frames()
        try await source.start()
        var received: [CameraFrame] = []
        var iterator = frames.makeAsyncIterator()
        for _ in 0..<3 {
            driver.push(TestBuffers.bgra(width: 720, height: 1280))
            if let frame = await iterator.next() { received.append(frame) }
        }
        #expect(received.map(\.sequence) == [1, 2, 3])
        #expect(zip(received, received.dropFirst()).allSatisfy { $0.arrivalTime <= $1.arrivalTime })
        #expect(received.allSatisfy { $0.size == CGSize(width: 720, height: 1280) })
        await source.stop()
    }

    @Test func otherSizesAreScaledToTheTarget() async throws {
        let driver = FakeCaptureDriver()
        let source = PhoneCameraFrameSource(driver: driver)
        let frames = source.frames()
        try await source.start()
        driver.push(TestBuffers.bgra(width: 1080, height: 1920))
        var iterator = frames.makeAsyncIterator()
        let frame = try #require(await iterator.next())
        #expect(frame.size == CGSize(width: 720, height: 1280))
        #expect(CVPixelBufferGetPixelFormatType(frame.pixelBuffer) == kCVPixelFormatType_32BGRA)
        #expect(source.status.scaledFrames == 1)
        await source.stop()
    }

    @Test func lateDropsAreCounted() async throws {
        let driver = FakeCaptureDriver()
        let source = PhoneCameraFrameSource(driver: driver)
        try await source.start()
        driver.reportLateDrop()
        driver.reportLateDrop()
        #expect(source.status.lateDrops == 2)
        await source.stop()
    }
}

// MARK: - FrameDelivery (shared with DATFrameSource)

@Suite("Frame delivery")
struct FrameDeliveryTests {
    @Test func everySubscriberGetsTheNewestFrame() async {
        let delivery = FrameDelivery()
        let a = delivery.frames()
        let b = delivery.frames()
        #expect(delivery.subscriberCount == 2)
        delivery.deliver(TestBuffers.bgra(width: 8, height: 8))
        delivery.deliver(TestBuffers.bgra(width: 8, height: 8))
        var ia = a.makeAsyncIterator(), ib = b.makeAsyncIterator()
        #expect(await ia.next()?.sequence == 2)
        #expect(await ib.next()?.sequence == 2)
        #expect(delivery.stats.dropped == 2)
        delivery.finishAll()
        #expect(await ia.next() == nil)
        #expect(delivery.subscriberCount == 0)
    }

    @Test func measuresFrameRateFromArrivalTimes() {
        let delivery = FrameDelivery()
        let start = MonotonicTime(nanoseconds: 1_000_000_000)
        for i in 0..<30 {
            delivery.deliver(TestBuffers.bgra(width: 8, height: 8),
                             arrivalTime: start.adding(seconds: Double(i) / 15))
        }
        let fps = delivery.stats.measuredFPS ?? 0
        #expect(abs(fps - 15) < 0.5)
        #expect(delivery.stats.lastFrameSize == CGSize(width: 8, height: 8))
    }

    @Test func resetRestartsTheSequence() {
        let delivery = FrameDelivery()
        delivery.deliver(TestBuffers.bgra(width: 8, height: 8))
        delivery.reset()
        #expect(delivery.deliver(TestBuffers.bgra(width: 8, height: 8)).sequence == 1)
    }
}

@Suite("Phone camera permission")
struct PhoneCameraPermissionTests {
    @Test func reportsAStatusWithoutPrompting() {
        // Reading the status never shows the system prompt (the Simulator has no camera anyway).
        let status = PhoneCameraPermission.current
        #expect([.notDetermined, .authorized, .denied, .restricted].contains(status))
    }
}
