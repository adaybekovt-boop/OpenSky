import AppKit
import Foundation
import SkyDriveUI

/// `SkyDriveBench ui-frames [dir]`: stills of the oval, cards, settings and first run.
enum UIBench {
    /// The bench has no app bundle: the frames use the mark from the repository it is run in.
    @MainActor
    static func useRepositoryMark() {
        let mark = URL(fileURLWithPath: FileManager.default.currentDirectoryPath).appendingPathComponent("Resources/LogoMark.png")
        if FileManager.default.fileExists(atPath: mark.path) { AgentCursor.markFile = mark }
    }

    @MainActor
    static func frames(to dir: URL) {
        useRepositoryMark()
        do { for u in try UIFrames.renderAll(to: dir) { print(u.path) } } catch { print("ошибка: \(error)") }
    }
}
