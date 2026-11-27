import CoreGraphics

/// A 2-D similarity transform (rotation, uniform scale, translation; no reflection):
///
///     u = a·x − b·y + tx
///     v = b·x + a·y + ty
///
/// where `a = s·cos θ` and `b = s·sin θ`. Coordinates are in whatever space the points
/// were given in. FaceTag uses top-left-origin pixels for both the stream and the crop.
public struct SimilarityTransform: Sendable, Equatable {
    public var a: Double
    public var b: Double
    public var tx: Double
    public var ty: Double

    public init(a: Double, b: Double, tx: Double, ty: Double) {
        self.a = a
        self.b = b
        self.tx = tx
        self.ty = ty
    }

    public init(scale: Double, rotationRadians: Double, tx: Double, ty: Double) {
        self.init(a: scale * cos(rotationRadians), b: scale * sin(rotationRadians), tx: tx, ty: ty)
    }

    public static let identity = SimilarityTransform(a: 1, b: 0, tx: 0, ty: 0)

    public var scale: Double { (a * a + b * b).squareRoot() }
    public var rotationRadians: Double { atan2(b, a) }

    public func apply(_ p: CGPoint) -> CGPoint {
        let x = Double(p.x), y = Double(p.y)
        return CGPoint(x: a * x - b * y + tx, y: b * x + a * y + ty)
    }

    /// The inverse transform, or nil when the scale is zero.
    public var inverse: SimilarityTransform? {
        let s2 = a * a + b * b
        guard s2 > 0, s2.isFinite else { return nil }
        // Inverse of z·p + t is (q − t)·conj(z)/|z|².
        let ia = a / s2, ib = -b / s2
        return SimilarityTransform(a: ia, b: ib,
                                   tx: -(ia * tx - ib * ty),
                                   ty: -(ib * tx + ia * ty))
    }

    /// As a `CGAffineTransform` acting on the same coordinate space.
    public var affine: CGAffineTransform {
        CGAffineTransform(a: a, b: b, c: -b, d: a, tx: tx, ty: ty)
    }

    /// Least-squares similarity transform taking `source[i]` to `destination[i]`
    /// (Umeyama 1991, restricted to proper rotations).
    ///
    /// In 2-D, Umeyama's SVD solution has a closed form. Treat each centred point as a
    /// complex number p and q; the optimal z = a + ib is Σ conj(p)·q / Σ|p|², and the
    /// translation is mean(q) − z·mean(p). Returns nil for fewer than two points or when
    /// every source point coincides.
    public static func estimate(from source: [CGPoint], to destination: [CGPoint]) -> SimilarityTransform? {
        guard source.count == destination.count, source.count >= 2 else { return nil }
        let n = Double(source.count)
        let mpx = source.reduce(0) { $0 + Double($1.x) } / n
        let mpy = source.reduce(0) { $0 + Double($1.y) } / n
        let mqx = destination.reduce(0) { $0 + Double($1.x) } / n
        let mqy = destination.reduce(0) { $0 + Double($1.y) } / n

        var numRe = 0.0, numIm = 0.0, denom = 0.0
        for (p, q) in zip(source, destination) {
            let px = Double(p.x) - mpx, py = Double(p.y) - mpy
            let qx = Double(q.x) - mqx, qy = Double(q.y) - mqy
            // conj(p)·q = (px − i·py)(qx + i·qy)
            numRe += px * qx + py * qy
            numIm += px * qy - py * qx
            denom += px * px + py * py
        }
        guard denom > .ulpOfOne else { return nil }
        let a = numRe / denom
        let b = numIm / denom
        let tx = mqx - (a * mpx - b * mpy)
        let ty = mqy - (b * mpx + a * mpy)
        return SimilarityTransform(a: a, b: b, tx: tx, ty: ty)
    }

    /// Root-mean-square distance between `apply(source[i])` and `destination[i]`.
    public func rmsError(from source: [CGPoint], to destination: [CGPoint]) -> Double {
        guard !source.isEmpty, source.count == destination.count else { return .nan }
        let sum = zip(source, destination).reduce(0.0) { acc, pair in
            let mapped = apply(pair.0)
            let dx = Double(mapped.x - pair.1.x), dy = Double(mapped.y - pair.1.y)
            return acc + dx * dx + dy * dy
        }
        return (sum / Double(source.count)).squareRoot()
    }
}
