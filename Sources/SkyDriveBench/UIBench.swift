import AppKit
import Foundation
import SkyDriveUI

/// `SkyDriveBench ui-frames [dir]`: stills of the oval, cards, settings and first run.
enum UIBench {
    @MainActor
    static func frames(to dir: URL) {
        do { for u in try UIFrames.renderAll(to: dir) { print(u.path) } } catch { print("ошибка: \(error)") }
    }
}
