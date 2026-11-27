import CoreGraphics
import OverlayKit
import Testing

@Suite("Overlay appearance (box size)")
struct OverlayAppearanceTests {
    @Test func boxIsScaledAboutTheFaceCentre() {
        var values = OverlayAppearance.Values()
        values.boxScale = 0.5
        values.maxBoxSidePx = 1000
        let face = CGRect(x: 100, y: 100, width: 200, height: 240)
        let drawn = OverlayAppearance.drawnRect(for: face, values)
        #expect(drawn.width == 100 && drawn.height == 120)
        #expect(drawn.midX == face.midX && drawn.midY == face.midY)
    }

    @Test func boxIsCappedKeepingItsAspect() {
        var values = OverlayAppearance.Values()
        values.boxScale = 1
        values.maxBoxSidePx = 220
        let drawn = OverlayAppearance.drawnRect(for: CGRect(x: 0, y: 0, width: 400, height: 500), values)
        #expect(abs(drawn.height - 220) < 0.001)
        #expect(abs(drawn.width - 176) < 0.001)
    }

    @Test func scaleIsClampedToTheSliderRange() {
        let appearance = OverlayAppearance()
        appearance.update { $0.boxScale = 0.05 }
        #expect(appearance.values.boxScale == OverlayAppearance.boxScaleRange.lowerBound)
    }
}
