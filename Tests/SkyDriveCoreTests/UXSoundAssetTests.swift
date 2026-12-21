import Foundation
import Testing
@testable import SkyDriveUI

/// The files the build script bundles: one per cue, short 16-bit PCM. Levels are measured by `scripts/ux_sounds.py --check`.
@Suite("UX: every cue has its sound")
struct UXSoundAssetTests {
    static let sounds = URL(fileURLWithPath: #filePath).resolvingSymlinksInPath()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Resources/Sounds")

    @Test("Each cue is a 48 kHz 16-bit WAV of 40 to 300 ms", arguments: SoundCue.allCases)
    func cueFile(cue: SoundCue) throws {
        let data = try Data(contentsOf: Self.sounds.appendingPathComponent(cue.rawValue + ".wav"))
        func number(_ offset: Int, _ bytes: Int) -> Int {
            (0..<bytes).reduce(0) { $0 | Int(data[offset + $1]) << (8 * $1) }
        }
        #expect(String(decoding: data.prefix(4), as: UTF8.self) == "RIFF")
        #expect(number(20, 2) == 1)          // PCM
        #expect(number(24, 4) == 48_000)
        #expect(number(34, 2) == 16)
        #expect(String(decoding: data[36..<40], as: UTF8.self) == "data")
        let milliseconds = Double(number(40, 4)) / Double(number(28, 4)) * 1000
        #expect((40...300).contains(milliseconds), "\(cue.rawValue): \(milliseconds) ms")
    }
}
