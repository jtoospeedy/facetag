import CoreGraphics
import FaceTagCore

/// Conversions between Vision's coordinate space and stream pixels.
///
/// Vision reports boxes as normalized rects and landmark points in image pixels, both
/// with the origin at the **bottom-left** and y pointing up. FaceTag uses stream pixels
/// with the origin at the **top-left** and y pointing down, the way `CVPixelBuffer` rows
/// are laid out, and the way the display mapping expects them.
public enum VisionGeometry {
    /// A Vision normalized bounding box (bottom-left origin) → stream pixels (top-left origin).
    public static func pixelRect(fromNormalized rect: CGRect, imageSize: CGSize) -> CGRect {
        let width = rect.width * imageSize.width
        let height = rect.height * imageSize.height
        let x = rect.minX * imageSize.width
        let yTopLeft = imageSize.height - (rect.minY * imageSize.height + height)
        return CGRect(x: x, y: yTopLeft, width: width, height: height)
    }

    /// A Vision image-pixel point (bottom-left origin) → stream pixels (top-left origin).
    public static func pixelPoint(fromVisionImagePoint point: CGPoint, imageHeight: CGFloat) -> CGPoint {
        CGPoint(x: point.x, y: imageHeight - point.y)
    }

    /// A Vision normalized point (bottom-left origin, relative to the whole image) → stream pixels.
    public static func pixelPoint(fromNormalized point: CGPoint, imageSize: CGSize) -> CGPoint {
        CGPoint(x: point.x * imageSize.width, y: imageSize.height - point.y * imageSize.height)
    }

    /// Radians → degrees.
    public static func degrees(_ radians: Double) -> Double { radians * 180 / .pi }
}

/// Reduces Vision's landmark regions to the five ArcFace alignment points.
///
/// Output order is fixed and **by position in the image, not by Vision's naming**:
/// `leftEye` is the eye with the smaller x in stream pixels (the subject's right eye
/// when they face the camera), and the same for the mouth corners. That is the order
/// the ArcFace template uses (`FivePointAligner.arcFaceTemplate`, also image order).
public enum FivePointExtractor {
    /// The landmark regions Vision gives, already converted to stream pixels.
    public struct Regions: Sendable {
        public var eyeA: [CGPoint]
        public var eyeB: [CGPoint]
        /// One point each when Vision found the pupils; empty otherwise.
        public var pupilA: [CGPoint]
        public var pupilB: [CGPoint]
        /// The line down the bridge of the nose, ending at the tip.
        public var noseCrest: [CGPoint]
        /// The nose outline (nostrils and tip).
        public var nose: [CGPoint]
        public var outerLips: [CGPoint]

        public init(eyeA: [CGPoint], eyeB: [CGPoint], pupilA: [CGPoint] = [], pupilB: [CGPoint] = [],
                    noseCrest: [CGPoint], nose: [CGPoint], outerLips: [CGPoint]) {
            self.eyeA = eyeA
            self.eyeB = eyeB
            self.pupilA = pupilA
            self.pupilB = pupilB
            self.noseCrest = noseCrest
            self.nose = nose
            self.outerLips = outerLips
        }
    }

    /// The five points, or nil if a region needed for them is missing.
    ///
    /// - Eye centre: the pupil point when Vision has one, else the mean of the eye contour.
    /// - Nose tip: the lowest point (largest y) of the nose crest, which runs from between
    ///   the eyes down to the tip. Falls back to the lowest point of the nose outline.
    /// - Mouth corners: the outer-lip points with the smallest and largest x.
    public static func fivePoints(from regions: Regions) -> FaceLandmarks5? {
        guard let centreA = eyeCentre(contour: regions.eyeA, pupil: regions.pupilA),
              let centreB = eyeCentre(contour: regions.eyeB, pupil: regions.pupilB),
              let noseTip = noseTip(crest: regions.noseCrest, outline: regions.nose),
              let mouthMinX = regions.outerLips.min(by: { $0.x < $1.x }),
              let mouthMaxX = regions.outerLips.max(by: { $0.x < $1.x }),
              mouthMinX != mouthMaxX
        else { return nil }

        let (imageLeftEye, imageRightEye) = centreA.x <= centreB.x ? (centreA, centreB) : (centreB, centreA)
        return FaceLandmarks5(
            leftEye: imageLeftEye,
            rightEye: imageRightEye,
            nose: noseTip,
            mouthLeft: mouthMinX,
            mouthRight: mouthMaxX
        )
    }

    static func eyeCentre(contour: [CGPoint], pupil: [CGPoint]) -> CGPoint? {
        if let pupilPoint = pupil.first { return pupilPoint }
        guard !contour.isEmpty else { return nil }
        let sum = contour.reduce(CGPoint.zero) { CGPoint(x: $0.x + $1.x, y: $0.y + $1.y) }
        return CGPoint(x: sum.x / CGFloat(contour.count), y: sum.y / CGFloat(contour.count))
    }

    static func noseTip(crest: [CGPoint], outline: [CGPoint]) -> CGPoint? {
        if let lowest = crest.max(by: { $0.y < $1.y }) { return lowest }
        return outline.max(by: { $0.y < $1.y })
    }
}
