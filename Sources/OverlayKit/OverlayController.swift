import CoreGraphics
import FaceTagCore
import Foundation
import os

/// Glue between the live pipeline's two-tier events and the renderer, plus the
/// IMU-driven re-renders between detections. Camera-agnostic: it sees only tracks,
/// matches and gyro samples.
///
/// The app maps `FacePipelineKit.PipelineEvent`s onto it:
/// `.tracksUpdated(tracks, frameTime)` → `tracksUpdated(_:frameTime:)` (tier 1, boxes
/// right away), and `.matched(trackID, result, frameTime)` → `matched(...)` (tier 2, a
/// re-send with the label). Between detections, gyro samples move the boxes
/// (`OverlayPositioner`). The renderer coalesces, so calling often is cheap.
///
/// Box positions between detections are the last *detected* box plus the IMU shift; the
/// tracker's constant-velocity prediction is used for association only, so head motion
/// is not counted twice (DECISIONS.md, 2026-11-25).
public final class OverlayController: Sendable {
    public let renderer: DisplayRenderer
    public let positioner: OverlayPositioner?
    public let streamSize: CGSize

    private struct Label: Sendable {
        let text: String
        let frameTime: MonotonicTime
    }

    private struct State: Sendable {
        var tracks: [TrackedFace] = []
        var frameTime: MonotonicTime?
        var labels: [UInt64: Label] = [:]
        var lastIMURender: MonotonicTime?
        var lastIMUShift: CGVector = .zero
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    /// Per-track box smoothing (one-euro), applied to tier-1 updates before mapping.
    public let smoother: BoxSmoother
    private let tasks = OSAllocatedUnfairLock<[Task<Void, Never>]>(initialState: [])

    public init(renderer: DisplayRenderer,
                positioner: OverlayPositioner? = nil,
                streamSize: CGSize = CGSize(width: StreamConstants.width, height: StreamConstants.height),
                smoother: BoxSmoother = BoxSmoother()) {
        self.renderer = renderer
        self.smoother = smoother
        self.positioner = positioner ?? renderer.positioner
        self.streamSize = streamSize
    }

    deinit {
        tasks.withLock { $0 }.forEach { $0.cancel() }
    }

    /// Tier 1: the tracks after a detection. Labels of tracks that are gone are dropped;
    /// a track that already has a match from the tracker keeps showing it.
    public func tracksUpdated(_ tracks: [TrackedFace], frameTime: MonotonicTime) {
        let tracks = smoother.smooth(tracks, at: frameTime)
        state.withLock { s in
            s.tracks = tracks
            s.frameTime = frameTime
            let live = Set(tracks.map(\.id))
            s.labels = s.labels.filter { live.contains($0.key) }
            s.lastIMUShift = .zero
        }
        renderNow()
    }

    /// Tier 2: a track's match. Ignored if the track has gone.
    public func matched(trackID: UInt64, result: MatchResult, frameTime: MonotonicTime) {
        let known = state.withLock { s -> Bool in
            guard s.tracks.contains(where: { $0.id == trackID }) else { return false }
            s.labels[trackID] = Label(text: result.glassesLabel, frameTime: frameTime)
            return true
        }
        if known { renderNow() }
    }

    /// The overlay state right now (stream pixels; the renderer maps and IMU-shifts it).
    public func currentState() -> OverlayState {
        state.withLock { s in
            let faces = s.tracks.map { track -> OverlayFace in
                if let label = s.labels[track.id] {
                    return OverlayFace(id: track.id, box: track.box, label: label.text, labelFrameTime: label.frameTime)
                }
                return OverlayFace(id: track.id, box: track.box, label: track.match?.glassesLabel,
                                   labelFrameTime: track.match == nil ? nil : track.lastDetectionTime)
            }
            return OverlayState(faces: faces, streamSize: streamSize, timestamp: s.frameTime ?? .now())
        }
    }

    /// Starts IMU compensation from `samples` (re-renders when the shift changes by at
    /// least `imuRerenderThresholdPx`, at most `maxIMURenderHz`), and a watchdog that
    /// clears the faces when no detection has arrived for `staleOverlayAfter`.
    public func start(motion samples: AsyncStream<GyroSample>?) {
        var started: [Task<Void, Never>] = []
        if let samples, let positioner {
            started.append(Task { [weak self] in
                for await sample in samples {
                    if Task.isCancelled { break }
                    positioner.ingest(sample)
                    self?.imuTick(now: sample.arrivalTime)
                }
            })
        }
        started.append(Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(100))
                self?.expireIfStale(now: .now())
            }
        })
        let newTasks = started
        tasks.withLock { $0.append(contentsOf: newTasks) }
    }

    /// Stops the motion and watchdog tasks and clears the overlay state (not the display;
    /// call `renderer.clear()` for that).
    public func stop() {
        tasks.withLock { t in
            t.forEach { $0.cancel() }
            t.removeAll()
        }
        state.withLock { $0 = State() }
    }

    // MARK: - Internals

    private func renderNow() {
        renderer.submit(currentState())
    }

    func imuTick(now: MonotonicTime) {
        guard let positioner else { return }
        let due = state.withLock { s -> Bool in
            guard let frameTime = s.frameTime, !s.tracks.isEmpty else { return false }
            if let last = s.lastIMURender, now.seconds(since: last) < 1 / OverlayConstants.maxIMURenderHz { return false }
            let shift = positioner.shift(since: frameTime, now: now)
            let moved = max(abs(shift.dx - s.lastIMUShift.dx), abs(shift.dy - s.lastIMUShift.dy))
            guard moved >= OverlayConstants.imuRerenderThresholdPx else { return false }
            s.lastIMURender = now
            s.lastIMUShift = shift
            return true
        }
        if due { renderNow() }
    }

    func expireIfStale(now: MonotonicTime) {
        let expired = state.withLock { s -> Bool in
            guard let frameTime = s.frameTime, !s.tracks.isEmpty,
                  now.seconds(since: frameTime) > OverlayConstants.staleOverlayAfter else { return false }
            s.tracks = []
            s.labels = [:]
            return true
        }
        if expired { renderNow() }
    }
}
