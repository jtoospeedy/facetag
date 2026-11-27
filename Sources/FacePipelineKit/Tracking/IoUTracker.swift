import CoreGraphics
import Foundation
import FaceTagCore
import os

/// Tunables for `IoUTracker`. Defaults come from `TrackerConstants` (Phase 0 answer 23).
public struct TrackerConfiguration: Sendable, Equatable {
    /// Minimum IoU between a track's predicted box and a detection to associate them.
    public var iouThreshold: Double
    /// A track not seen for this long is dropped.
    public var timeout: TimeInterval
    /// Most tracks kept at once, largest first.
    public var maxTracks: Int
    /// Re-embed once the box centre has moved more than this (stream px) since the last embedding.
    public var reembedMovementPx: Double
    /// Re-embed once this long has passed since the last embedding.
    public var reembedInterval: TimeInterval
    /// Capture-quality gain that counts as "improved" for re-embedding.
    public var reembedQualityGain: Float
    /// Longest constant-velocity extrapolation past the last detection.
    public var predictionHorizon: TimeInterval
    /// Speed clamp for prediction (stream px/s).
    public var maxSpeedPxPerSecond: Double

    public init(iouThreshold: Double = TrackerConstants.iouAssociationThreshold,
                timeout: TimeInterval = TrackerConstants.trackTimeout,
                maxTracks: Int = TrackerConstants.maxTracks,
                reembedMovementPx: Double = TrackerConstants.reembedMovementPx,
                reembedInterval: TimeInterval = TrackerConstants.reembedInterval,
                reembedQualityGain: Float = TrackerConstants.reembedQualityGain,
                predictionHorizon: TimeInterval = TrackerConstants.predictionHorizon,
                maxSpeedPxPerSecond: Double = TrackerConstants.maxPredictedSpeedPxPerSecond) {
        self.iouThreshold = iouThreshold
        self.timeout = timeout
        self.maxTracks = maxTracks
        self.reembedMovementPx = reembedMovementPx
        self.reembedInterval = reembedInterval
        self.reembedQualityGain = reembedQualityGain
        self.predictionHorizon = predictionHorizon
        self.maxSpeedPxPerSecond = maxSpeedPxPerSecond
    }
}

/// Which detection (index into the array passed to `update`) went to which track.
public struct TrackAssignment: Sendable, Equatable {
    public let detectionIndex: Int
    public let trackID: UInt64
}

/// One tracker step: the live tracks (largest first) and the assignments for every
/// detection that ended up in a kept track (largest track first).
public struct TrackerUpdate: Sendable, Equatable {
    public let tracks: [TrackedFace]
    public let assignments: [TrackAssignment]
}

/// IoU box tracker: keeps track IDs stable between detections, predicts boxes between
/// detections, and owns the embedding-cache rule.
///
/// Association is greedy on IoU (highest pairs first) between each track's box predicted
/// to the detection time and each detection, keeping pairs with IoU ≥ `iouThreshold`.
/// With at most 3 faces, greedy and optimal assignment agree in practice, and greedy has no
/// ties to break arbitrarily. Thread-safe.
public final class IoUTracker: Sendable {
    public let configuration: TrackerConfiguration

    private struct EmbedRecord: Sendable {
        var time: MonotonicTime
        var center: CGPoint
        var quality: FaceQuality?
    }

    private struct Track: Sendable {
        let id: UInt64
        var box: FaceBox
        var lastDetectionTime: MonotonicTime
        /// Box-centre velocity in stream px/s from the last two detections.
        var velocity: CGVector
        var quality: FaceQuality?
        var match: MatchResult?
        var embedded: EmbedRecord?

        func predictedBox(at time: MonotonicTime, horizon: TimeInterval) -> FaceBox {
            let dt = min(max(0, time.seconds(since: lastDetectionTime)), horizon)
            return box.offsetBy(dx: velocity.dx * dt, dy: velocity.dy * dt)
        }

        func face(box: FaceBox) -> TrackedFace {
            TrackedFace(id: id, box: box, lastDetectionTime: lastDetectionTime, quality: quality, match: match)
        }
    }

    private struct State: Sendable {
        var tracks: [Track] = []
        var nextID: UInt64 = 1
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init(configuration: TrackerConfiguration = TrackerConfiguration()) {
        self.configuration = configuration
    }

    /// Associates this frame's detections with existing tracks and returns the live
    /// tracks, largest first, with their detected boxes.
    @discardableResult
    public func update(with detections: [FaceDetection], at time: MonotonicTime) -> [TrackedFace] {
        updateAssigning(detections, at: time).tracks
    }

    /// Like `update(with:at:)`, also reporting which detection went to which track.
    public func updateAssigning(_ detections: [FaceDetection], at time: MonotonicTime) -> TrackerUpdate {
        let config = configuration
        return state.withLock { s in
            s.tracks.removeAll { time.seconds(since: $0.lastDetectionTime) > config.timeout }

            // Every (track, detection) pair over the threshold, best first.
            var pairs: [(iou: Double, track: Int, detection: Int)] = []
            for (t, track) in s.tracks.enumerated() {
                let predicted = track.predictedBox(at: time, horizon: config.predictionHorizon)
                for (d, detection) in detections.enumerated() {
                    let iou = predicted.iou(with: detection.box)
                    if iou >= config.iouThreshold { pairs.append((iou, t, d)) }
                }
            }
            pairs.sort { $0.iou != $1.iou ? $0.iou > $1.iou : ($0.track, $0.detection) < ($1.track, $1.detection) }

            var trackTaken = Set<Int>(), detectionTaken = Set<Int>()
            var detectionToTrackID: [Int: UInt64] = [:]
            for pair in pairs where !trackTaken.contains(pair.track) && !detectionTaken.contains(pair.detection) {
                trackTaken.insert(pair.track)
                detectionTaken.insert(pair.detection)
                let detection = detections[pair.detection]
                var track = s.tracks[pair.track]
                let dt = time.seconds(since: track.lastDetectionTime)
                if dt > 0.001 {
                    let old = track.box.center, new = detection.box.center
                    var v = CGVector(dx: (new.x - old.x) / dt, dy: (new.y - old.y) / dt)
                    let speed = (v.dx * v.dx + v.dy * v.dy).squareRoot()
                    if speed > config.maxSpeedPxPerSecond {
                        let k = config.maxSpeedPxPerSecond / speed
                        v = CGVector(dx: v.dx * k, dy: v.dy * k)
                    }
                    track.velocity = v
                }
                track.box = detection.box
                track.lastDetectionTime = time
                track.quality = detection.quality
                s.tracks[pair.track] = track
                detectionToTrackID[pair.detection] = track.id
            }

            for (d, detection) in detections.enumerated() where !detectionTaken.contains(d) {
                let track = Track(id: s.nextID, box: detection.box, lastDetectionTime: time,
                                  velocity: .zero, quality: detection.quality, match: nil, embedded: nil)
                s.nextID += 1
                s.tracks.append(track)
                detectionToTrackID[d] = track.id
            }

            // Largest first; ties by older (smaller) ID so the order is stable.
            s.tracks.sort { $0.box.area != $1.box.area ? $0.box.area > $1.box.area : $0.id < $1.id }
            if s.tracks.count > config.maxTracks { s.tracks.removeLast(s.tracks.count - config.maxTracks) }

            let kept = s.tracks.map(\.id)
            let trackIDToDetection = Dictionary(uniqueKeysWithValues: detectionToTrackID.map { ($0.value, $0.key) })
            let assignments = kept.compactMap { id in trackIDToDetection[id].map { TrackAssignment(detectionIndex: $0, trackID: id) } }
            return TrackerUpdate(tracks: s.tracks.map { $0.face(box: $0.box) }, assignments: assignments)
        }
    }

    /// Live tracks at `time`, with boxes extrapolated at constant velocity (clamped to
    /// `predictionHorizon`), largest first. Tracks past the timeout are dropped.
    public func tracks(at time: MonotonicTime) -> [TrackedFace] {
        let config = configuration
        return state.withLock { s in
            s.tracks.removeAll { time.seconds(since: $0.lastDetectionTime) > config.timeout }
            return s.tracks.map { $0.face(box: $0.predictedBox(at: time, horizon: config.predictionHorizon)) }
        }
    }

    /// Whether this track is still alive.
    public func contains(trackID: UInt64) -> Bool {
        state.withLock { s in s.tracks.contains { $0.id == trackID } }
    }

    /// The embedding-cache rule: embed if the track was never embedded, or its centre moved
    /// more than `reembedMovementPx` since the last embedding, or its capture quality rose by
    /// at least `reembedQualityGain`, or `reembedInterval` has passed. False for unknown tracks.
    public func needsEmbedding(trackID: UInt64, at time: MonotonicTime) -> Bool {
        let config = configuration
        return state.withLock { s in
            guard let track = s.tracks.first(where: { $0.id == trackID }) else { return false }
            guard let last = track.embedded else { return true }
            let dx = track.box.center.x - last.center.x, dy = track.box.center.y - last.center.y
            if (dx * dx + dy * dy).squareRoot() > config.reembedMovementPx { return true }
            if let now = track.quality {
                guard let then = last.quality else { return true }
                if now.isBetter(than: then, byAtLeast: config.reembedQualityGain) { return true }
            }
            return time.seconds(since: last.time) >= config.reembedInterval
        }
    }

    /// Records that `trackID` is being embedded from a crop taken at `time` with this box
    /// centre and quality. The cache rule measures from here.
    public func recordEmbedding(trackID: UInt64, at time: MonotonicTime, center: CGPoint, quality: FaceQuality?) {
        state.withLock { s in
            guard let i = s.tracks.firstIndex(where: { $0.id == trackID }) else { return }
            s.tracks[i].embedded = EmbedRecord(time: time, center: center, quality: quality)
        }
    }

    /// Attaches a match to a track. It stays until the next match for that track.
    public func recordMatch(trackID: UInt64, result: MatchResult) {
        state.withLock { s in
            guard let i = s.tracks.firstIndex(where: { $0.id == trackID }) else { return }
            s.tracks[i].match = result
        }
    }

    /// Forgets every track (IDs keep increasing).
    public func reset() {
        state.withLock { $0.tracks.removeAll() }
    }
}
