import CoreGraphics
import DATIntegration
import FaceTagCore
import Foundation
import Observation
import OverlayKit
import os

/// Taps the live loop for calibration. It holds the newest frame (memory only, and only while
/// the Calibrate tab is active) and fans every detection cycle's faces out to subscribers.
/// It never writes anything.
final class CalibrationTap: Sendable {
    private struct State: Sendable {
        var active = false
        var latestFrame: CameraFrame?
        var streamSize: CGSize?
        var subscribers: [UUID: AsyncStream<CalibrationTrackSample>.Continuation] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    /// While false, no frame is retained.
    var isActive: Bool {
        get { state.withLock { $0.active } }
        set {
            state.withLock {
                $0.active = newValue
                if !newValue { $0.latestFrame = nil }
            }
        }
    }

    /// Called for every frame the live loop receives.
    func noteFrame(_ frame: CameraFrame) {
        state.withLock {
            $0.streamSize = frame.size
            if $0.active { $0.latestFrame = frame }
        }
    }

    /// Called for every tier-1 event. Only faces detected in that frame count (tracks
    /// carried over from earlier frames are left out).
    func noteTracks(_ tracks: [TrackedFace], frameTime: MonotonicTime) {
        let (subscribers, size) = state.withLock { (Array($0.subscribers.values), $0.streamSize) }
        guard !subscribers.isEmpty, let size else { return }
        let centers = tracks.filter { $0.lastDetectionTime == frameTime }.map(\.box.center)
        let sample = CalibrationTrackSample(time: frameTime, faceCenters: centers, streamSize: size)
        for subscriber in subscribers { subscriber.yield(sample) }
    }

    func latestFrame() -> CameraFrame? { state.withLock { $0.latestFrame } }

    /// Detection cycles from now on, until the stream is cancelled.
    func trackSamples() -> AsyncStream<CalibrationTrackSample> {
        let id = UUID()
        let (stream, continuation) = AsyncStream.makeStream(of: CalibrationTrackSample.self,
                                                            bufferingPolicy: .bufferingNewest(256))
        continuation.onTermination = { [weak self] _ in
            self?.state.withLock { _ = $0.subscribers.removeValue(forKey: id) }
        }
        state.withLock { $0.subscribers[id] = continuation }
        return stream
    }
}

/// The Calibrate tab's controller. `CalibrationFlow` (DATIntegration) is the state machine;
/// this performs each step's side effects: photo capture, crosshair sends, sample collection,
/// saving to `FOVCalibrationStore`, and asking the live overlay to reload. Every event is
/// logged as a `FACETAG-CALIB|…` line (console and unified log).
@MainActor
@Observable
final class CalibrationSession {
    private(set) var flow: CalibrationFlow
    /// A step's I/O is running (photo transfer, capture window, recording).
    private(set) var busy = false
    /// 0…1 while recording head motion.
    private(set) var headMotionProgress: Double = 0
    private(set) var lastError: String?

    private let live: LiveSession
    private let session: DATSessionManager
    private let store: FOVCalibrationStore

    init(live: LiveSession, session: DATSessionManager, store: FOVCalibrationStore = FOVCalibrationStore()) {
        self.live = live
        self.session = session
        self.store = store
        self.flow = CalibrationFlow(calibration: store.load())
    }

    var context: CalibrationContext {
        CalibrationContext(frameSourceKind: live.activeKind,
                           liveRunning: live.state == .running,
                           displayReady: live.calibrationDisplay != nil && session.displayStatus == .running,
                           motionRunning: session.motionStatus == .running,
                           streamSize: live.frameSize)
    }

    func availability(_ step: CalibrationStep) -> StepAvailability {
        flow.availability(of: step, in: context)
    }

    // MARK: Tab lifecycle

    func activate() {
        live.calibrationTap.isActive = true
        if flow.phase == .idle { flow.didSave(store.load()) }
    }

    func deactivate() async {
        live.calibrationTap.isActive = false
        if flow.phase == .displayMapping || isCapturing { await cancelDisplayMapping() }
    }

    /// The live session stopped: end any step (the overlay is rebuilt on the next start).
    func liveStopped() {
        guard flow.phase != .idle else { return }
        flow.abort("The live session stopped, so the step was cancelled.")
        log("abort|liveStopped")
    }

    var isCapturing: Bool {
        if case .capturingPoint = flow.phase { return true }
        return false
    }

    // MARK: Step A: camera crop

    func measureCameraCrop() async {
        lastError = nil
        do {
            try flow.beginCameraCrop(in: context)
        } catch {
            lastError = error.description
            return
        }
        guard let frame = live.calibrationTap.latestFrame() else {
            flow.failCameraCrop("No glasses frame yet. Wait a second and try again.")
            return
        }
        busy = true
        defer { busy = false }
        log("crop|start|stream=\(Int(frame.size.width))x\(Int(frame.size.height))")
        do {
            let photo = try await session.captureInStreamPhoto()
            let estimate = try await Task.detached(priority: .userInitiated) {
                try StreamPhotoRegistration.estimate(streamFrame: frame.pixelBuffer, photoData: photo)
            }.value
            let calibration = flow.finishCameraCrop(estimate, streamSize: frame.size, at: Date())
            try save(calibration)
            await live.reloadCalibration()
            log(String(format: "crop|saved|hCoverage=%.3f|vCoverage=%.3f|sx=%.4f|sy=%.4f|ox=%.1f|oy=%.1f|nonAffine=%.4f",
                       estimate.horizontalCoverage, estimate.verticalCoverage,
                       estimate.streamToPhoto.scaleX, estimate.streamToPhoto.scaleY,
                       estimate.streamToPhoto.offsetX, estimate.streamToPhoto.offsetY, estimate.nonAffineResidual))
        } catch {
            let message = Self.describe(error)
            flow.failCameraCrop("Camera crop failed: \(message)")
            log("crop|failed|\(message)")
        }
    }

    // MARK: Step B: display mapping

    func beginDisplayMapping() async {
        lastError = nil
        do {
            let point = try flow.beginDisplayMapping(in: context)
            await live.suspendOverlay()
            log("display|start")
            await showTarget(point, index: 0)
        } catch {
            lastError = error.description
        }
    }

    func capturePoint() async {
        guard let index = try? flow.beginCapture() else { return }
        busy = true
        let samples = await Self.collect(live.calibrationTap.trackSamples(), for: PointCaptureEvaluator.window)
        busy = false
        switch flow.finishCapture(samples) {
        case .next(let next, let point, let capture):
            log(Self.captureLine(index: index, capture: capture))
            await showTarget(point, index: next)
        case .complete(let capture, let fit):
            log(Self.captureLine(index: index, capture: capture))
            switch fit {
            case .success(let fit):
                log(String(format: "display|fit|rms=%.2f|max=%.2f|scale=%.4fx%.4f|offset=%.1f,%.1f|residuals=%@|acceptable=%@",
                           fit.rmsErrorPx, fit.maxErrorPx, fit.mapping.scaleX, fit.mapping.scaleY,
                           fit.mapping.offsetX, fit.mapping.offsetY,
                           fit.residualsPx.map { String(format: "%.1f", $0) }.joined(separator: ","),
                           DisplayMappingAcceptance.isAcceptable(fit) ? "yes" : "no"))
            case .failure(let error):
                log("display|fitFailed|\(error.description)")
            }
        case .rejected(let failure):
            log("display|captureRejected|index=\(index)|\(failure.description)")
        }
    }

    func showPoint(_ index: Int) async {
        guard let point = try? flow.showTarget(index) else { return }
        await showTarget(point, index: index)
    }

    func redoPoint(_ index: Int) async {
        guard let point = try? flow.redoPoint(index) else { return }
        log("display|redo|index=\(index)")
        await showTarget(point, index: index)
    }

    func saveDisplayMapping(force: Bool = false) async {
        lastError = nil
        do {
            let calibration = try flow.acceptDisplayMapping(at: Date(), force: force)
            try save(calibration)
            log(String(format: "display|saved|scale=%.4fx%.4f|offset=%.1f,%.1f|stream=%dx%d",
                       calibration.streamToDisplay.scaleX, calibration.streamToDisplay.scaleY,
                       calibration.streamToDisplay.offsetX, calibration.streamToDisplay.offsetY,
                       Int(calibration.referenceStreamSize.width), Int(calibration.referenceStreamSize.height)))
            await live.resumeOverlay()
        } catch {
            lastError = Self.describe(error)
        }
    }

    func cancelDisplayMapping() async {
        flow.cancelDisplayMapping()
        log("display|cancelled")
        await live.resumeOverlay()
    }

    private func showTarget(_ point: CGPoint, index: Int) async {
        guard let display = live.calibrationDisplay else {
            flow.abort("The glasses display isn't available.")
            return
        }
        do {
            // Bitmap crosshair: positions baked into pixels (padding-based placement was
            // unreliable on the real glasses at Gate 4).
            try await display.sendRoot(CalibrationTarget.bitmapRoot(centeredAt: point, displaySize: DisplayGeometry.size))
            log("display|target|index=\(index)|x=\(Int(point.x))|y=\(Int(point.y))")
        } catch {
            lastError = "Couldn't show the crosshair: \(Self.describe(error))"
            log("display|targetFailed|\(Self.describe(error))")
        }
    }

    // MARK: Step C: head motion

    func recordHeadMotion() async {
        lastError = nil
        do {
            try flow.beginHeadMotion(in: context)
        } catch {
            lastError = error.description
            return
        }
        busy = true
        headMotionProgress = 0
        log("motion|start|duration=\(HeadMotionCalibration.duration)")
        let duration = HeadMotionCalibration.duration
        let gyroStream = session.motionSource.gyroSamples()
        let trackStream = live.calibrationTap.trackSamples()
        async let gyro = Self.collect(gyroStream, for: duration)
        async let tracks = Self.collect(trackStream, for: duration)
        let ticks = Int(duration / 0.25)
        for tick in 1...ticks {
            try? await Task.sleep(for: .seconds(0.25))
            headMotionProgress = Double(tick) / Double(ticks)
        }
        let (gyroSamples, trackSamples) = await (gyro, tracks)
        busy = false
        switch flow.finishHeadMotion(gyro: gyroSamples, tracks: trackSamples) {
        case .success(let result):
            let axes = result.axisFit.axes
            log(String(format: "motion|fit|hAxis=%d|hSign=%.0f|vAxis=%d|vSign=%.0f|pxPerRad=%.0f,%.0f|r2=%.3f,%.3f|offsetMs=%.0f|corr=%@|faces=%d|windows=%d|gyro=%d",
                       axes.horizontalAxis, axes.horizontalSign, axes.verticalAxis, axes.verticalSign,
                       result.axisFit.displayPixelsPerRadian.dx, result.axisFit.displayPixelsPerRadian.dy,
                       result.axisFit.rSquaredHorizontal, result.axisFit.rSquaredVertical, result.motionClockOffsetMs,
                       result.clockOffset.map { String(format: "%.2f", $0.correlation) } ?? "none",
                       result.faceSamples, result.windows, gyroSamples.count))
        case .failure(let failure):
            log("motion|failed|\(failure.description)|gyro=\(gyroSamples.count)|tracks=\(trackSamples.count)")
        }
    }

    func saveHeadMotion() async {
        lastError = nil
        do {
            let calibration = try flow.acceptHeadMotion(at: Date())
            try save(calibration)
            await live.reloadCalibration()
            log("motion|saved")
        } catch {
            lastError = Self.describe(error)
        }
    }

    // MARK: Reset

    func reset() async {
        store.reset()
        flow.reset()
        await live.reloadCalibration()
        log("reset")
    }

    // MARK: Helpers

    private func save(_ calibration: FOVCalibration) throws {
        try store.save(calibration)
        flow.didSave(calibration)
    }

    private func log(_ event: String) {
        liveLog("FACETAG-CALIB|" + event)
    }

    private static func captureLine(index: Int, capture: PointCaptureEvaluator.Capture) -> String {
        String(format: "display|captured|index=%d|stream=%.1f,%.1f|jitter=%.1f|samples=%d|size=%dx%d",
               index, capture.center.x, capture.center.y, capture.jitterPx, capture.samples,
               Int(capture.streamSize.width), Int(capture.streamSize.height))
    }

    static func describe(_ error: any Error) -> String {
        (error as? CustomStringConvertible)?.description ?? error.localizedDescription
    }

    /// Everything `stream` yields for `seconds`, then stops listening.
    nonisolated static func collect<Element: Sendable>(_ stream: AsyncStream<Element>,
                                                       for seconds: TimeInterval) async -> [Element] {
        let task = Task {
            var items: [Element] = []
            for await item in stream { items.append(item) }
            return items
        }
        try? await Task.sleep(for: .seconds(seconds))
        task.cancel()
        return await task.value
    }
}
