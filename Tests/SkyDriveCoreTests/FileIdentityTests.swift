import Foundation
import Testing
@testable import SkyDriveCore

@Suite("File identity for «в Корзину» by name")
struct FileIdentityTests {
    private func folder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-identity-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test("the confirmed file is recalled while it is the same file; a different file under the same name is not")
    func sameFileOnly() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let report = dir.appendingPathComponent("отчёт.txt")
        try "первый".write(to: report, atomically: false, encoding: .utf8)
        let book = TrashCandidates()
        await book.remember(name: "Отчёт", url: report)
        let r1 = await book.recall(name: " отчёт ")
        #expect(r1 == report)

        // another file takes the name: made first (so its file number is new), then the old one goes and the new one is renamed
        let other = dir.appendingPathComponent("другой.txt")
        try "второй".write(to: other, atomically: false, encoding: .utf8)
        try FileManager.default.removeItem(at: report)
        try FileManager.default.moveItem(at: other, to: report)
        #expect(FileManager.default.fileExists(atPath: report.path))
        let r2 = await book.recall(name: "отчёт")
        #expect(r2 == nil)
    }

    @Test("a file that is gone, a stale question and a forgotten one are not recalled")
    func goneStaleForgotten() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("a.txt")
        try "x".write(to: file, atomically: false, encoding: .utf8)
        let book = TrashCandidates()
        let long = Date().addingTimeInterval(-(TrashCandidates.lifetime + 5))
        await book.remember(name: "a", url: file, now: long)
        let r3 = await book.recall(name: "a")
        #expect(r3 == nil)                   // asked more than ten minutes ago

        await book.remember(name: "a", url: file)
        let r4 = await book.recall(name: "a")
        #expect(r4 == file)
        await book.forget(name: "a")
        let r5 = await book.recall(name: "a")
        #expect(r5 == nil)

        await book.remember(name: "a", url: file)
        try FileManager.default.removeItem(at: file)
        let r6 = await book.recall(name: "a")
        #expect(r6 == nil)
        #expect(FileIdentity.of(file) == nil)
    }
}
