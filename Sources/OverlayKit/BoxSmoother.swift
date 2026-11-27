import CoreGraphics
import FaceTagCore
import os

/// Smooths each track's box between detections with a one-euro filter (Casiez et al.,
/// CHI 2012): heavy smoothing when the box is still (it removes detection jitter, which
/// calibration magnifies about 6× on the glasses), light smoothing when it moves fast (low lag).
/// Works in stream pixels, before the mapping.
public final class BoxSmoother: Sendable {
    public struct Parameters: Sendable, Equatable {
        /// Cut-off frequency at rest (Hz). Lower means smoother and laggier.
        public var minCutoffHz: Double = 1.2
        /// How fast the cut-off rises with speed (per stream px/s).
        public var beta: Double = 0.02
        /// Cut-off for the speed estimate (Hz).
        public var derivativeCutoffHz: Double = 1.0
        public init() {}
    }

    private struct Channel: Sendable {
        var value: Double
        var derivative: Double = 0
    }

    private struct Track: Sendable {
        var channels: [Channel]   // centre x, centre y, width, height
        var time: MonotonicTime
    }

    public let parameters: Parameters
    private let state = OSAllocatedUnfairLock(initialState: [UInt64: Track]())

    public init(parameters: Parameters = Parameters()) {
        self.parameters = parameters
    }

    /// The smoothed tracks. Tracks that disappeared are forgotten.
    public func smooth(_ tracks: [TrackedFace], at time: MonotonicTime) -> [TrackedFace] {
        state.withLock { memory in
            var next: [UInt64: Track] = [:]
            let smoothed = tracks.map { track -> TrackedFace in
                let r = track.box.rect
                let raw = [Double(r.midX), Double(r.midY), Double(r.width), Double(r.height)]
                var filtered = raw
                if var previous = memory[track.id] {
                    let dt = time.seconds(since: previous.time)
                    if dt > 0 {
                        for i in 0..<4 {
                            previous.channels[i] = step(previous.channels[i], raw: raw[i], dt: dt)
                            filtered[i] = previous.channels[i].value
                        }
                    } else {
                        filtered = previous.channels.map(\.value)
                    }
                    next[track.id] = Track(channels: previous.channels, time: dt > 0 ? time : previous.time)
                } else {
                    next[track.id] = Track(channels: raw.map { Channel(value: $0) }, time: time)
                }
                var copy = track
                copy.box = FaceBox(rect: CGRect(x: filtered[0] - filtered[2] / 2, y: filtered[1] - filtered[3] / 2,
                                                width: filtered[2], height: filtered[3]))
                return copy
            }
            memory = next
            return smoothed
        }
    }

    public func reset() { state.withLock { $0.removeAll() } }

    private func step(_ channel: Channel, raw: Double, dt: Double) -> Channel {
        let derivative = (raw - channel.value) / dt
        let smoothedDerivative = lowPass(channel.derivative, derivative, alpha: alpha(parameters.derivativeCutoffHz, dt))
        let cutoff = parameters.minCutoffHz + parameters.beta * abs(smoothedDerivative)
        let value = lowPass(channel.value, raw, alpha: alpha(cutoff, dt))
        return Channel(value: value, derivative: smoothedDerivative)
    }

    private func alpha(_ cutoffHz: Double, _ dt: Double) -> Double {
        let tau = 1 / (2 * Double.pi * cutoffHz)
        return 1 / (1 + tau / dt)
    }

    private func lowPass(_ previous: Double, _ raw: Double, alpha: Double) -> Double {
        previous + alpha * (raw - previous)
    }
}
