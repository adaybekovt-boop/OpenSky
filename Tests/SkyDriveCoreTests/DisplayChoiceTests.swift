import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Which screen holds the window")
struct DisplayChoiceTests {
    // Main display 1440×900, another to its right (1920×1080, its bottom edge level with the main one), another above the main.
    private let frames = [CGRect(x: 0, y: 0, width: 1440, height: 900),
                          CGRect(x: 1440, y: 0, width: 1920, height: 1080),
                          CGRect(x: 0, y: 900, width: 1440, height: 1080)]

    @Test("a window's screen follows its centre, whichever way the screens are laid out")
    func byCentre() {
        #expect(DisplayChoice.screenIndex(forWindowBounds: CGRect(x: 100, y: 100, width: 600, height: 500), frames: frames, mainHeight: 900) == 0)
        #expect(DisplayChoice.screenIndex(forWindowBounds: CGRect(x: 1500, y: 100, width: 800, height: 600), frames: frames, mainHeight: 900) == 1)
        // above the main display: Quartz y is negative there
        #expect(DisplayChoice.screenIndex(forWindowBounds: CGRect(x: 400, y: -800, width: 600, height: 600), frames: frames, mainHeight: 900) == 2)
        // straddling two screens: the one that holds the centre
        #expect(DisplayChoice.screenIndex(forWindowBounds: CGRect(x: 1200, y: 100, width: 600, height: 400), frames: frames, mainHeight: 900) == 1)
    }

    @Test("a window on no display, or with no size, answers nothing")
    func nowhere() {
        #expect(DisplayChoice.screenIndex(forWindowBounds: CGRect(x: 9000, y: 9000, width: 100, height: 100), frames: frames, mainHeight: 900) == nil)
        #expect(DisplayChoice.screenIndex(forWindowBounds: .zero, frames: frames, mainHeight: 900) == nil)
        #expect(DisplayChoice.screenIndex(forWindowBounds: CGRect(x: 0, y: 0, width: 10, height: 10), frames: [], mainHeight: 900) == nil)
    }
}
