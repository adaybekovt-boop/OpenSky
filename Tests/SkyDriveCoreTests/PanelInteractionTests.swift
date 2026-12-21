import Foundation
import Testing
@testable import SkyDriveUI

@Suite("Desktop command panel")
struct PanelInteractionTests {
    @Test("Drag targets and cards stay inside the visible area on an external display")
    func panelPosition() {
        let screen = CGRect(x: -1512, y: 30, width: 1400, height: 890)
        for anchor in PillAnchor.allCases {
            for width: CGFloat in [76, 380, 512] {
                let x = anchor.originX(width: width, in: screen)
                #expect(x >= screen.minX + 16)
                #expect(x + width <= screen.maxX - 16)
                #expect(PillAnchor.nearest(to: x + width / 2, in: screen) == anchor)
            }
        }
        let narrow = CGRect(x: 100, y: 0, width: 390, height: 720)
        #expect(PillAnchor.left.originX(width: 380, in: narrow) == 105)
        #expect(PillAnchor.right.originX(width: 380, in: narrow) == 105)
    }

    @Test("Double Escape within one second stops once. A different key cancels the pair")
    @MainActor func stopShortcut() {
        let monitor = StopMonitor()
        var stops = 0
        monitor.onDoubleEsc = { stops += 1 }
        monitor.feedKey(code: 53, at: 1)
        monitor.feedKey(code: 53, at: 1.94)
        #expect(stops == 1)
        monitor.feedKey(code: 53, at: 3)
        monitor.feedKey(code: 0, at: 3.1)
        monitor.feedKey(code: 53, at: 3.2)
        monitor.feedKey(code: 53, at: 4.21)
        #expect(stops == 1)
    }
}
