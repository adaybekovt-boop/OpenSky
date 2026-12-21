import Foundation
import Testing
@testable import SkyDriveCore

private final class Hits: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.lock(); n += 1; lock.unlock() }
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
}

@Suite("DirectoryWatcher")
struct DirectoryWatcherTests {
    @Test("a new file in a watched folder is reported after the quiet moment; a missing folder is skipped; stop is final")
    func reportsChangesAndStops() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-watch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let hits = Hits()
        let watcher = DirectoryWatcher(paths: [dir.path, "/no-such-folder-\(UUID().uuidString)"], debounce: 0.3) { hits.bump() }
        #expect(watcher.watchedCount == 1)

        for i in 0..<3 {
            try "x".write(to: dir.appendingPathComponent("a\(i)"), atomically: false, encoding: .utf8)
            try await Task.sleep(for: .milliseconds(20))
        }
        try await Task.sleep(for: .seconds(1.5))
        #expect(hits.value >= 1)
        #expect(hits.value <= 3)

        watcher.stop()
        let before = hits.value
        try "x".write(to: dir.appendingPathComponent("b"), atomically: false, encoding: .utf8)
        try await Task.sleep(for: .seconds(1))
        #expect(hits.value == before)
        #expect(watcher.watchedCount == 0)
    }
}
