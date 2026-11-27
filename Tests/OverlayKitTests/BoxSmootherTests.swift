import CoreGraphics
import FaceTagCore
import OverlayKit
import Testing

@Suite("Box smoother (one-euro)")
struct BoxSmootherTests {
    private func track(_ id: UInt64, x: CGFloat, y: CGFloat = 300) -> TrackedFace {
        TrackedFace(id: id, box: FaceBox(x: x - 30, y: y - 40, width: 60, height: 80),
                    lastDetectionTime: MonotonicTime(nanoseconds: 0), quality: nil, match: nil)
    }

    private func time(_ seconds: Double) -> MonotonicTime { MonotonicTime(nanoseconds: UInt64(seconds * 1e9)) }

    @Test func jitterAtRestIsReduced() {
        let smoother = BoxSmoother()
        var rawSpread: [CGFloat] = [], smoothedSpread: [CGFloat] = []
        for i in 0..<60 {
            let x: CGFloat = 200 + (i.isMultiple(of: 2) ? 3 : -3)   // ±3 px detection jitter at 15 fps
            let out = smoother.smooth([track(1, x: x)], at: time(Double(i) / 15))
            if i > 20 { rawSpread.append(x); smoothedSpread.append(out[0].box.center.x) }
        }
        let raw = (rawSpread.max()! - rawSpread.min()!)
        let smoothed = (smoothedSpread.max()! - smoothedSpread.min()!)
        #expect(smoothed < raw / 2, "smoothed jitter \(smoothed) px vs raw \(raw) px")
    }

    @Test func fastMovementIsFollowedWithLittleLag() {
        let smoother = BoxSmoother()
        var last: CGFloat = 0
        for i in 0..<30 {
            let x = 100 + CGFloat(i) * 20   // 300 px/s at 15 fps
            last = smoother.smooth([track(1, x: x)], at: time(Double(i) / 15))[0].box.center.x
        }
        let truth: CGFloat = 100 + 29 * 20
        #expect(truth - last < 40, "lag \(truth - last) px while moving 300 px/s")
    }

    @Test func newTracksStartAtTheirDetectedBoxAndGoneTracksAreForgotten() {
        let smoother = BoxSmoother()
        _ = smoother.smooth([track(1, x: 100)], at: time(0))
        let out = smoother.smooth([track(2, x: 400)], at: time(0.1))
        #expect(out[0].box.center.x == 400)
        let back = smoother.smooth([track(1, x: 300)], at: time(0.2))
        #expect(back[0].box.center.x == 300, "track 1 was forgotten, so it restarts unsmoothed")
    }
}
