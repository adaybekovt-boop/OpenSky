import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Points of a screenshot on the screen")
struct ShotGeometryTests {
    // A window at (100, 50), 1200×800 points, pictured at half size (600×400 pixels).
    private let g = ShotGeometry(pixelWidth: 600, pixelHeight: 400, frame: CGRect(x: 100, y: 50, width: 1200, height: 800))

    @Test("a pixel of the picture is the matching point of the window; outside the picture there is no point")
    func points() {
        #expect(g.point(x: 0, y: 0) == CGPoint(x: 100, y: 50))
        #expect(g.point(x: 300, y: 200) == CGPoint(x: 700, y: 450))
        #expect(g.point(x: 600, y: 400) == CGPoint(x: 1300, y: 850))
        #expect(g.point(x: -1, y: 10) == nil)
        #expect(g.point(x: 601, y: 10) == nil)
        #expect(g.point(x: .nan, y: 10) == nil)
        #expect(ShotGeometry(pixelWidth: 0, pixelHeight: 0, frame: .zero).point(x: 0, y: 0) == nil)
    }

    @Test("a box of the picture becomes a box on the screen, clipped to the picture")
    func rects() {
        #expect(g.rect(x: 10, y: 20, width: 30, height: 40) == CGRect(x: 120, y: 90, width: 60, height: 80))
        #expect(g.rect(x: 590, y: 390, width: 100, height: 100) == CGRect(x: 1280, y: 830, width: 20, height: 20))
    }

    @Test("a picture is used only while it is fresh")
    func freshness() {
        let t = Date(timeIntervalSince1970: 5000)
        LastShot.remember(g, at: t)
        #expect(LastShot.current(now: t.addingTimeInterval(10)) == g)
        #expect(LastShot.current(now: t.addingTimeInterval(LastShot.lifetime + 1)) == nil)
        LastShot.forget()
        #expect(LastShot.current() == nil)
    }

    @Test("an annotation's area covers both corners whichever way they are given")
    func annotationRect() {
        let a = Annotation(kind: .box, from: CGPoint(x: 50, y: 80), to: CGPoint(x: 10, y: 20), label: nil)
        #expect(a.rect == CGRect(x: 10, y: 20, width: 40, height: 60))
    }
}
