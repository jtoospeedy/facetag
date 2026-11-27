import CoreGraphics
import CoreImage
import DATIntegration
import EnrollmentKit
import FacePipelineKit
import FaceTagCore
import Foundation
import LatencyKit
import Observation
import OverlayKit
import PhoneCamera
import UIKit
import os

/// The live loop, wired: frame source → `FacePipeline.run` → `OverlayController` →
/// `DisplayRenderer` → glasses, plus the phone-side preview and HUD numbers.
///
/// Composition only. Every behaviour lives in a module. This type decides which source,
/// mapping and positioner go together for the selected `FrameSourceKind`.
/// Console and unified-log line, so live numbers also land in Instruments' Logging trace.
nonisolated func liveLog(_ line: String) {
    print(line)
    LiveSession.logger.info("\(line, privacy: .public)")
}

@MainActor
@Observable
final class LiveSession {
    nonisolated static let logger = Logger(subsystem: LatencyTracker.signpostSubsystem, category: "Live")

    enum State: Equatable {
        case idle
        case starting
        case running
        case stopping
        case failed(String)
    }

    private(set) var state: State = .idle
    private(set) var activeKind: FrameSourceKind?
    /// Size of the frames actually delivered (the SDK may downgrade).
    private(set) var frameSize: CGSize?
    /// Latest tracks, for the phone preview's boxes (about 10 Hz).
    private(set) var previewTracks: [TrackedFace] = []
    /// Latest frame as an image for the phone preview (about 5 Hz). Memory only, never written.
    private(set) var previewImage: CGImage?
    var previewEnabled = true

    /// Which display strategy draws the overlay. Switchable while running.
    /// Box frame by default (2026-11-26): with full-frame padding it lands where the bitmap
    /// does on the real glasses, and sends in about 50 ms against the bitmap's about 250 ms.
    var strategy: OverlayStrategyKind = .boxFrame {
        didSet {
            renderer?.strategyKind = strategy
            renderer?.pacing = effectivePacing
        }
    }

    /// Live matcher with a runtime-adjustable threshold (debug slider, Phase 0 answer 19).
    /// Starts from the saved override, or `RecognitionConstants.similarityThreshold`.
    let matcher = AdjustableThresholdMatcher(threshold: LiveSession.savedThreshold)

    /// The live threshold. Saved for the next launch; the committed constant is unchanged.
    var threshold: Float = LiveSession.savedThreshold {
        didSet {
            matcher.setThreshold(threshold)
            UserDefaults.standard.set(matcher.threshold, forKey: Self.thresholdKey)
        }
    }

    /// The last few match results, newest first, for the Debug score readout.
    private(set) var recentMatches: [String] = []

    nonisolated private static let thresholdKey = "com.jordanlee.facetag.debug.threshold"
    nonisolated private static var savedThreshold: Float {
        let stored = UserDefaults.standard.float(forKey: thresholdKey)
        return stored > 0 ? stored : RecognitionConstants.similarityThreshold
    }

    /// Drawn box size as a fraction of the face (bitmap overlay), and corners-only style.
    var boxScale: Double = Double(OverlayAppearance.shared.values.boxScale) {
        didSet { OverlayAppearance.shared.update { $0.boxScale = CGFloat(boxScale) }; renderer?.invalidate() }
    }
    var cornersOnly: Bool = OverlayAppearance.shared.values.cornersOnly {
        didSet { OverlayAppearance.shared.update { $0.cornersOnly = cornersOnly }; renderer?.invalidate() }
    }

    /// Whether the saved calibration includes a successful head-motion step (C).
    private(set) var headMotionCalibrated = false

    /// Head-motion (IMU) compensation for the glasses camera. Switchable live for A/B runs:
    /// until the Calibrate tab's step C is done, its axes and px/rad are guesses.
    /// DEBUG launch arg `-FaceTagIMU NO` starts with it off.
    var imuCompensation: Bool = UserDefaults.standard.object(forKey: "FaceTagIMU") == nil ? true : UserDefaults.standard.bool(forKey: "FaceTagIMU") {
        didSet {
            guard imuCompensation != oldValue else { return }
            Task { await reloadCalibration() }
        }
    }

    /// Send gating and pacing (Gate 4). `.gate3` restores the Gate 3 behaviour for A/B runs.
    var pacing: SendPacingPolicy = .standard {
        didSet { renderer?.pacing = effectivePacing }
    }

    /// Bitmap sends cost about 250 ms each whatever their size, so a pacing gap after each
    /// one only adds waiting: bitmap keeps the change gating but drops the gap.
    private var effectivePacing: SendPacingPolicy {
        guard strategy == .bitmap else { return pacing }
        var policy = pacing
        policy.pacingFactor = 0
        policy.maxPacingGap = 0
        return policy
    }

    /// Pipeline stage timings (detection, alignment, embedding, matching, display send).
    let latency = LatencyTracker()
    /// Felt latency: frame arrival → overlay send completed (box and label tiers).
    let feltLatency = LatencyTracker(category: "Felt")

    private let session: DATSessionManager
    private let templates: TemplateCache
    /// Live frames for enrollment capture, alongside the pipeline (newest wins).
    nonisolated let enrollmentTap = FrameTap()
    private let calibrationStore = FOVCalibrationStore()

    private var pipeline: FacePipeline?
    private var renderer: DisplayRenderer?
    private var controller: OverlayController?
    private var phoneCamera: PhoneCameraFrameSource?
    private var tasks: [Task<Void, Never>] = []
    #if DEBUG
    private var mockGlasses: MockGlassesController?
    #endif

    nonisolated private static let previewInterval: TimeInterval = 0.2
    nonisolated private static let trackPublishInterval: TimeInterval = 0.1
    private static let statsLogInterval: Duration = .seconds(2)

    init(session: DATSessionManager, templates: TemplateCache) {
        self.session = session
        self.templates = templates
    }

    var isRunning: Bool { state == .running }

    // MARK: - Start / stop

    func start(kind: FrameSourceKind) async {
        guard state == .idle || state.isFailed else { return }
        state = .starting
        activeKind = kind
        frameSize = nil
        do {
            #if DEBUG
            if kind == .mockGlasses {
                let mock = MockGlassesController()
                try mock.pairDisplayGlasses(feed: .phoneCamera(backFacing: true))
                _ = await mock.waitUntilConnected()
                mockGlasses = mock
            }
            #endif
            try await session.startSession(frameSourceKind: kind)

            let source: any FrameSource
            if kind == .phoneCamera {
                let camera = PhoneCameraFrameSource()
                phoneCamera = camera
                source = camera
            } else {
                source = session.frameSource
            }
            try await source.start()
            // The glasses IMU only helps when the camera moves with the head.
            if kind == .glassesCamera {
                try? await session.motionSource.start()
            }

            let pipeline = FacePipeline(detector: VisionFaceDetector(latency: latency),
                                        aligner: FivePointAligner(latency: latency),
                                        embedder: CoreMLFaceEmbedder(latency: latency),
                                        matcher: matcher,
                                        latency: latency)
            self.pipeline = pipeline
            let cache = templates
            runLoop(source: source, pipeline: pipeline, templates: { cache.current }, kind: kind)
            UIApplication.shared.isIdleTimerDisabled = true
            state = .running
            liveLog("FACETAG-LIVE|started|kind=\(kind)|templates=\(templates.current.count)|display=\(session.display != nil)")
        } catch {
            let message = (error as? CustomStringConvertible)?.description ?? error.localizedDescription
            liveLog("FACETAG-LIVE|startFailed|\(message)")
            await tearDown()
            state = .failed(message)
        }
    }

    func stop() async {
        guard state == .running || state == .starting else { return }
        state = .stopping
        await tearDown()
        state = .idle
        liveLog("FACETAG-LIVE|stopped")
    }

    private func tearDown() async {
        tasks.forEach { $0.cancel() }
        tasks.removeAll()
        controller?.stop()
        try? await renderer?.clear()
        renderer?.detach()
        controller = nil
        renderer = nil
        pipeline = nil
        await phoneCamera?.stop()
        phoneCamera = nil
        await session.frameSource.stop()
        await session.motionSource.stop()
        await session.stopSession()
        #if DEBUG
        await mockGlasses?.unpairAll()
        mockGlasses = nil
        #endif
        previewImage = nil
        previewTracks = []
        UIApplication.shared.isIdleTimerDisabled = false
        overlaySuspended = false
    }

    // MARK: - Wiring

    private func runLoop(source: any FrameSource, pipeline: FacePipeline,
                         templates: @escaping @Sendable () -> [IdentityTemplate], kind: FrameSourceKind) {
        // Tee the source: note the delivered size (to build the overlay for it), feed the
        // phone preview, and hand frames to the pipeline with at most one pending.
        let (frames, frameSink) = AsyncStream.makeStream(of: CameraFrame.self, bufferingPolicy: .bufferingNewest(1))
        let sourceFrames = source.frames()
        let tap = enrollmentTap
        let intake = Task.detached(priority: .userInitiated) { [weak self] in
            let ciContext = CIContext(options: [.cacheIntermediates: false])
            var lastSize: CGSize?
            var lastPreview = Date.distantPast
            for await frame in sourceFrames {
                if Task.isCancelled { break }
                if frame.size != lastSize {
                    lastSize = frame.size
                    await self?.configureOverlay(for: frame.size, kind: kind)
                }
                frameSink.yield(frame)
                tap.send(frame)
                self?.calibrationTap.noteFrame(frame)
                if Date().timeIntervalSince(lastPreview) >= Self.previewInterval,
                   await self?.previewEnabled == true {
                    lastPreview = Date()
                    let image = ciContext.createCGImage(CIImage(cvPixelBuffer: frame.pixelBuffer),
                                                        from: CGRect(origin: .zero, size: frame.size))
                    await self?.publishPreview(image)
                }
            }
            frameSink.finish()
            tap.finishAll()
        }

        let events = pipeline.run(frames: frames, templates: templates)
        let eventLoop = Task.detached(priority: .userInitiated) { [weak self] in
            var lastPublish = Date.distantPast
            for await event in events {
                if Task.isCancelled { break }
                let controller = await self?.controller
                switch event {
                case .tracksUpdated(let tracks, let frameTime):
                    controller?.tracksUpdated(tracks, frameTime: frameTime)
                    self?.calibrationTap.noteTracks(tracks, frameTime: frameTime)
                    if Date().timeIntervalSince(lastPublish) >= Self.trackPublishInterval {
                        lastPublish = Date()
                        await self?.publishTracks(tracks)
                    }
                case .matched(let trackID, let result, let frameTime):
                    controller?.matched(trackID: trackID, result: result, frameTime: frameTime)
                    await self?.recordMatch(result)
                }
            }
        }

        let statsLog = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.statsLogInterval)
                guard let self, self.state == .running else { continue }
                liveLog("FACETAG-STATS|" + self.diagnostics().map { "\($0.0)=\($0.1)" }.joined(separator: "|"))
            }
        }
        tasks = [intake, eventLoop, statsLog]
    }

    /// Builds (or rebuilds, after an SDK resolution change) the overlay stack for `size`.
    private func configureOverlay(for size: CGSize, kind: FrameSourceKind) async {
        frameSize = size
        controller?.stop()
        renderer?.detach()

        let mapping = calibrationStore.load().adapted(toStreamSize: size)
        // Head-motion correction needs a saved step C (gyro axes, sign, px/rad). With guessed
        // values it pushed the box sideways on the glasses (Gate 4), so it stays off until then.
        let headMotionCalibrated = mapping.measurements?.headMotionMeasuredAt != nil
        self.headMotionCalibrated = headMotionCalibrated
        let positioner = kind == .glassesCamera && imuCompensation && headMotionCalibrated
            ? OverlayPositioner(mapping: mapping) : nil
        let renderer = DisplayRenderer(strategy: strategy, mapping: mapping, positioner: positioner,
                                       latency: latency, feltLatency: feltLatency, pacing: effectivePacing)
        if let display = session.display, !overlaySuspended {
            renderer.attach(display)
        }
        let controller = OverlayController(renderer: renderer, positioner: positioner, streamSize: size)
        controller.start(motion: positioner != nil ? session.motionSource.gyroSamples() : nil)
        self.renderer = renderer
        self.controller = controller
        liveLog("FACETAG-LIVE|overlay|size=\(Int(size.width))x\(Int(size.height))|strategy=\(strategy)"
              + "|imu=\(positioner != nil)|calibrated=\(mapping.isCalibrated)|displayAttached=\(renderer.isAttached)")
    }

    private func publishPreview(_ image: CGImage?) {
        guard previewEnabled else { return }
        previewImage = image
    }

    private func recordMatch(_ result: MatchResult) {
        let line: String
        switch result {
        case .known(let identity, let similarity):
            line = String(format: "%@  %.3f", identity.displayName, similarity)
        case .unknown(let best):
            line = best.map { String(format: "?  best %.3f", $0) } ?? "?  (nobody enrolled)"
        }
        recentMatches = Array(([line] + recentMatches).prefix(12))
        liveLog("FACETAG-MATCH|\(line)|threshold=\(String(format: "%.2f", threshold))")
    }

    private func publishTracks(_ tracks: [TrackedFace]) {
        previewTracks = tracks
    }

    // MARK: - Diagnostics (HUD and console)

    /// Key/value pairs for the HUD and the periodic `FACETAG-STATS` console line.
    func diagnostics() -> [(String, String)] {
        var rows: [(String, String)] = []
        if let size = frameSize { rows.append(("frame", "\(Int(size.width))x\(Int(size.height))")) }
        if let camera = phoneCamera {
            let status = camera.status
            rows.append(("srcFPS", status.delivery.measuredFPS.map { String(format: "%.1f", $0) } ?? "-"))
            rows.append(("srcDropped", "\(status.delivery.dropped)"))
            rows.append(("lateDrops", "\(status.lateDrops)"))
        } else if activeKind != nil {
            let status = session.frameSource.status
            rows.append(("srcFPS", status.delivery.measuredFPS.map { String(format: "%.1f", $0) } ?? "-"))
            rows.append(("srcDropped", "\(status.delivery.dropped)"))
            let motion = session.motionSource.status
            rows.append(("gyroHz", motion.measuredHz.map { String(format: "%.0f", $0) } ?? "-"))
        }
        if let counters = pipeline?.liveCounters() {
            rows.append(("in", "\(counters.framesIn)"))
            rows.append(("dropped", "\(counters.framesDropped)"))
            rows.append(("detected", "\(counters.framesDetected)"))
            rows.append(("faces", "\(counters.facesDetected)"))
            rows.append(("embedded", "\(counters.facesEmbedded)"))
            rows.append(("cacheHits", "\(counters.cacheHits)"))
            rows.append(("notAlignable", "\(counters.notAlignable)"))
            rows.append(("rejected", "\(counters.qualityRejected)"))
            if !counters.rejectionsByRule.isEmpty {
                rows.append(("rejectedBy", counters.rejectionsByRule
                    .sorted { $0.value > $1.value }
                    .map { "\($0.key.rawValue):\($0.value)" }.joined(separator: ",")))
            }
            if let q = counters.lastRejectedQuality {
                rows.append(("lastRejected", String(format: "w=%.0f,cq=%.2f,yaw=%.0f,roll=%.0f,sharp=%.0f",
                                                    q.faceWidthPx, q.captureQuality, q.yawDegrees, q.rollDegrees, q.sharpness)))
            }
        }
        if let renderer {
            let counters = renderer.counters()
            rows.append(("sends", "\(counters.sendsCompleted)"))
            rows.append(("sendFail", "\(counters.sendsFailed)"))
            rows.append(("coalesced", "\(counters.statesCoalesced)"))
            rows.append(("lastSendMs", counters.lastSendMs.map { String(format: "%.0f", $0) } ?? "-"))
            if let bytes = counters.lastImagePNGBytes { rows.append(("pngBytes", "\(bytes)")) }
            if let error = counters.lastError { rows.append(("sendError", error)) }
        }
        for stage in [PipelineStage.displaySend] {
            let stats = latency.stats(for: stage)
            if let p50 = stats.p50Ms, let p95 = stats.p95Ms {
                rows.append(("\(stage.rawValue)", String(format: "%.0f/%.0fms", p50, p95)))
            }
        }
        for stage in [PipelineStage.endToEndBox, .endToEndLabel] {
            let stats = feltLatency.stats(for: stage)
            if let p50 = stats.p50Ms, let p95 = stats.p95Ms {
                rows.append(("felt.\(stage.rawValue)", String(format: "%.0f/%.0fms", p50, p95)))
            }
        }
        return rows
    }

    #if DEBUG
    /// The mock glasses' display preview, when running against mock glasses.
    func makeMockDisplayPreview() -> UIView? { mockGlasses?.makeDisplayPreviewView() }
    #endif

    // MARK: - Calibration hooks (state; the methods are in the extension at the end of this file)

    /// Frames and tracked faces for the Calibrate tab (memory only).
    nonisolated let calibrationTap = CalibrationTap()
    /// True while calibration owns the glasses display (the overlay renderer stays detached).
    @ObservationIgnored fileprivate var overlaySuspended = false
}

/// Fans live frames out to enrollment capture. Each subscriber gets its own stream that
/// keeps only the newest frame, so a slow capture never holds frames back.
final class FrameTap: Sendable {
    private let continuations = OSAllocatedUnfairLock<[UUID: AsyncStream<CameraFrame>.Continuation]>(initialState: [:])

    /// A stream of frames until it is cancelled or the live session stops.
    func subscribe() -> AsyncStream<CameraFrame> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: CameraFrame.self, bufferingPolicy: .bufferingNewest(1))
        continuation.onTermination = { [weak self] _ in
            _ = self?.continuations.withLock { $0.removeValue(forKey: id) }
        }
        continuations.withLock { $0[id] = continuation }
        return stream
    }

    var subscriberCount: Int { continuations.withLock { $0.count } }

    func send(_ frame: CameraFrame) {
        let targets = continuations.withLock { Array($0.values) }
        for continuation in targets { continuation.yield(frame) }
    }

    func finishAll() {
        let targets = continuations.withLock { all -> [AsyncStream<CameraFrame>.Continuation] in
            defer { all.removeAll() }
            return Array(all.values)
        }
        for continuation in targets { continuation.finish() }
    }
}

private extension LiveSession.State {
    var isFailed: Bool {
        if case .failed = self { return true }
        return false
    }
}

// MARK: - Calibration hooks

extension LiveSession {
    /// The glasses display, for calibration targets (nil until the Display capability runs).
    var calibrationDisplay: (any DisplaySending)? { session.display }

    var isOverlaySuspended: Bool { overlaySuspended }

    /// Hands the glasses display to calibration: detaches the overlay renderer, waits for any
    /// send in flight, and clears the display. The pipeline keeps running (calibration needs
    /// its detections); overlay states are dropped while detached.
    func suspendOverlay() async {
        guard !overlaySuspended else { return }
        overlaySuspended = true
        renderer?.detach()
        await renderer?.waitUntilIdle()
        try? await calibrationDisplay?.clearDisplay()
        liveLog("FACETAG-LIVE|overlaySuspended")
    }

    /// Gives the display back to the overlay, rebuilt from the saved calibration.
    func resumeOverlay() async {
        guard overlaySuspended else { return }
        overlaySuspended = false
        try? await calibrationDisplay?.clearDisplay()
        await reloadCalibration()
        liveLog("FACETAG-LIVE|overlayResumed")
    }

    /// Rebuilds the overlay from `FOVCalibrationStore`, so a new calibration applies without
    /// restarting the session.
    func reloadCalibration() async {
        guard state == .running, let size = frameSize, let kind = activeKind else { return }
        await configureOverlay(for: size, kind: kind)
    }
}
