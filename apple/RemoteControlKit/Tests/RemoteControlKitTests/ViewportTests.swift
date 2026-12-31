import CoreGraphics
import Testing
@testable import RemoteControlKit

@Suite struct ViewportTests {
    func landscape() -> Viewport {
        var v = Viewport()
        v.setFrame(CGRect(x: 0, y: 0, width: 800, height: 400))
        v.setContent(CGSize(width: 1920, height: 1080))
        return v
    }

    @Test func showsAllAtFirst() {
        let v = landscape()
        #expect(v.isFit)
        #expect(abs(v.rect.height - 400) < 0.01)
        #expect(abs(v.rect.midX - 400) < 0.01)
        #expect(v.remote(at: CGPoint(x: 400, y: 200)) == CGPoint(x: 960, y: 540))
    }

    @Test func zoomKeepsThePointUnderTheFingers() {
        var v = landscape()
        let finger = CGPoint(x: 500, y: 130)
        let before = v.remote(at: finger)
        v.zoom(by: 3, at: finger)
        let after = v.remote(at: finger)
        #expect(abs(before.x - after.x) < 0.01 && abs(before.y - after.y) < 0.01)
    }

    @Test func neverShowsEmptySpaceBesideALargerPicture() {
        var v = landscape()
        v.zoom(by: 4, at: CGPoint(x: 400, y: 200))
        v.pan(by: CGSize(width: 9999, height: -9999))
        #expect(abs(v.rect.minX) < 0.01)
        #expect(abs(v.rect.maxY - 400) < 0.01)
    }

    @Test func rubberGivesAndSettles() {
        var v = landscape()
        v.zoom(by: 0.5, at: CGPoint(x: 400, y: 200), rubber: true)
        #expect(v.scale < v.fitScale && v.scale > v.fitScale * 0.6)
        v.settle()
        #expect(v.isFit)
        #expect(abs(v.rect.midX - 400) < 0.01)
    }

    @Test func keyboardKeepsAWholePictureWhole() {
        var v = landscape()
        v.setFrame(CGRect(x: 0, y: 0, width: 800, height: 180))
        #expect(v.isFit)
        #expect(abs(v.rect.height - 180) < 0.01)
    }

    @Test func keyboardKeepsTheZoomAndThePointerInSight() {
        var v = landscape()
        v.zoom(by: 3, at: CGPoint(x: 400, y: 200))
        let zoom = v.scale
        let pointer = v.remote(at: CGPoint(x: 400, y: 390)) // where the keyboard comes
        v.setFrame(CGRect(x: 0, y: 0, width: 800, height: 180), keeping: pointer)
        #expect(v.scale == zoom)
        #expect(CGRect(x: 0, y: 0, width: 800, height: 180).contains(v.view(pointer)))
    }

    @Test func newResolutionOfTheSameShapeKeepsTheView() {
        var v = landscape()
        v.zoom(by: 2, at: CGPoint(x: 100, y: 100))
        let shown = v.rect
        v.setContent(CGSize(width: 1280, height: 720))
        #expect(abs(v.rect.minX - shown.minX) < 0.01 && abs(v.rect.width - shown.width) < 0.01)
    }

    @Test func pointsRoundTrip() {
        var v = landscape()
        v.zoom(by: 2.7, at: CGPoint(x: 10, y: 390))
        let p = CGPoint(x: 1234, y: 567)
        let back = v.view(p)
        #expect(abs(v.center.x + (back.x - v.frame.midX) / v.scale - p.x) < 0.01)
    }

    @Test func revealMovesOnlyWhenNeeded() {
        var v = landscape()
        v.zoom(by: 3, at: CGPoint(x: 400, y: 200))
        let before = v
        v.reveal(v.remote(at: CGPoint(x: 400, y: 200)), margin: 40)
        #expect(v == before)
        v.reveal(CGPoint(x: 0, y: 0), margin: 40)
        #expect(v.rect.minX == 0 && v.rect.minY == 0)
    }

    /// A dialog on the right of the desktop, clicked at its left edge: the
    /// zoom shows it whole.
    @Test func focusShowsTheWindowNotTheDesktopBeside() {
        var v = Viewport()
        v.setFrame(CGRect(x: 0, y: 0, width: 402, height: 480))
        v.setContent(CGSize(width: 1920, height: 1080))
        v.focus(on: CGPoint(x: 1280, y: 490), scale: v.fillScale)
        #expect(v.view(CGPoint(x: 1230, y: 0)).x >= 0)
        #expect(v.view(CGPoint(x: 1850, y: 0)).x <= 402)
        v.focus(on: CGPoint(x: 5, y: 5), scale: v.fillScale * 2)
        #expect(v.rect.minX == 0 && v.frame.contains(v.view(CGPoint(x: 5, y: 5))))
    }

    @Test func emptyIsHarmless() {
        var v = Viewport()
        v.pan(by: CGSize(width: 5, height: 5))
        v.zoom(by: 2, at: .zero)
        #expect(v.scale.isFinite)
    }
}
