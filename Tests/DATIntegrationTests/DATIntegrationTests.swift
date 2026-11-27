import CoreGraphics
import DATIntegration
import FaceTagCore
import Foundation
import Testing

@Suite("DAT configuration")
struct DATConfigurationTests {
    @Test func streamMatchesPhase0() {
        #expect(DATConfiguration.deliversDecodedFrames)
        #expect(DATConfiguration.configuredFrameRate == StreamConstants.frameRate)
        // Wi-Fi asks for the Phase 0 stream (720×1280); our constants must agree with the SDK's size.
        #expect(DATConfiguration.configuredFrameSize(for: .wifi) == CGSize(width: StreamConstants.width, height: StreamConstants.height))
        #expect(DATConfiguration.streamConfiguration(for: .wifi).frameRate == 15)
    }

    @Test func bluetoothClassicAsksForMedium() {
        // `.high` is reported to fall back to ~504×896 on Bluetooth Classic, so ask for that.
        #expect(DATConfiguration.configuredFrameSize(for: .bluetoothClassic) == CGSize(width: 504, height: 896))
        #expect(DATConfiguration.streamConfiguration(for: .bluetoothClassic).frameRate == 15)
        #expect(DATConfiguration.streamConfiguration(for: .bluetoothClassic).videoCodec == .raw)
    }

    @Test func callbackFilter() throws {
        let meta = try #require(URL(string: "facetag://callback?metaWearablesAction=register&x=1"))
        let other = try #require(URL(string: "facetag://somewhere?foo=bar"))
        #expect(DATConfiguration.isWearablesCallback(meta))
        #expect(!DATConfiguration.isWearablesCallback(other))
    }
}

@Suite("FOV calibration")
struct FOVCalibrationTests {
    @Test func identityMapping() {
        let p = CGPoint(x: 12, y: 34)
        #expect(AffineMapping2D.identity.apply(p) == p)
    }

    @Test func aspectFitCentersPortraitStreamInSquareDisplay() {
        let mapping = AffineMapping2D.aspectFit(source: CGSize(width: 720, height: 1280), destination: CGSize(width: 600, height: 600))
        // Height limits: 600 / 1280.
        #expect(abs(mapping.scaleY - 600.0 / 1280.0) < 1e-12)
        let topLeft = mapping.apply(CGPoint.zero)
        let bottomRight = mapping.apply(CGPoint(x: 720, y: 1280))
        #expect(abs(topLeft.y) < 1e-9)
        #expect(abs(bottomRight.y - 600) < 1e-9)
        #expect(abs((topLeft.x + bottomRight.x) / 2 - 300) < 1e-9)
    }

    @Test func uncalibratedIsFlaggedAndCodable() throws {
        let calibration = FOVCalibration.uncalibrated
        #expect(!calibration.isCalibrated)
        let decoded = try JSONDecoder().decode(FOVCalibration.self, from: JSONEncoder().encode(calibration))
        #expect(decoded == calibration)
    }

    @Test func adaptsToADownscaledStream() {
        let calibration = FOVCalibration.uncalibrated
        let small = calibration.adapted(toStreamSize: CGSize(width: 504, height: 896))
        #expect(small.referenceStreamSize == CGSize(width: 504, height: 896))
        // The same place in the picture lands on the same display point at either resolution.
        let full = calibration.displayRect(forStreamRect: CGRect(x: 360, y: 640, width: 72, height: 72))
        let scaled = small.displayRect(forStreamRect: CGRect(x: 252, y: 448, width: 50.4, height: 50.4))
        #expect(abs(full.midX - scaled.midX) < 1e-6 && abs(full.midY - scaled.midY) < 1e-6)
        #expect(abs(full.width - scaled.width) < 1e-6)
        #expect(calibration.adapted(toStreamSize: calibration.referenceStreamSize) == calibration)
    }

    @Test func gyroShiftUsesAxisMapping() {
        var calibration = FOVCalibration.uncalibrated
        calibration.displayPixelsPerRadian = CGVector(dx: 100, dy: 200)
        calibration.gyroAxes = GyroAxisMapping(horizontalAxis: 1, horizontalSign: -1, verticalAxis: 0, verticalSign: 1)
        let shift = calibration.displayShift(forRotation: SIMD3<Float>(0.5, 0.25, 0))
        #expect(abs(shift.dx - (-25)) < 1e-6)
        #expect(abs(shift.dy - 100) < 1e-6)
    }
}
