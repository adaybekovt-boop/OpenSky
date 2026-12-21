import Foundation
import SQLite3
import Testing
@testable import SkyDriveCore

private func scratch(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-\(name)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Suite("Store, traces and updater on disk")
struct StoreUpdaterTests {
    @Test("a new database is at the current schema version; an old one is backed up before it is migrated")
    func migrations() async throws {
        let dir = try scratch("db")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("skydrive.sqlite").path
        // An «old» database: the tables with a row, user_version 0, the way earlier builds left it.
        do {
            let store = try SQLiteStore(path: path)
            try await store.recordTrace(CommandTrace(inputText: "открой Brave", routeName: "app.open", status: .succeeded))
            #expect(await store.currentSchemaVersion() == SQLiteStore.schemaVersion)
        }
        var db: OpaquePointer?
        #expect(sqlite3_open(path, &db) == SQLITE_OK)
        sqlite3_exec(db, "PRAGMA user_version = 0;", nil, nil, nil)
        sqlite3_close(db)
        let reopened = try SQLiteStore(path: path)
        #expect(await reopened.currentSchemaVersion() == SQLiteStore.schemaVersion)
        #expect(FileManager.default.fileExists(atPath: path + ".bak-v0"))
        #expect(try await reopened.recentHistory(limit: 5).count == 1)       // nothing lost
        try await reopened.clearHistory()
        let leftover = try await reopened.recentHistory(limit: 5)
        let plans = try await reopened.planCount()
        #expect(leftover.isEmpty && plans == 0)
    }

    @Test("traces.jsonl holds no dictated text and rotates past its size")
    func traceFile() async throws {
        let dir = try scratch("traces")
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("traces.jsonl")
        let rec = TraceRecorder(logFileURL: url, maxFileBytes: 4_000)
        let secret = "очень личное сообщение, которое никто не должен прочитать в логах"
        for _ in 0..<30 {
            await rec.record(CommandTrace(inputText: "отправь \(secret)", routeName: "msg.send", status: .succeeded, outputSummary: "«\(secret)»"))
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        #expect(!text.contains("личное"))
        #expect(FileManager.default.fileExists(atPath: dir.appendingPathComponent("traces.1.jsonl").path))
        #expect(((try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int ?? 0) <= 4_000)
        let inMemory = await rec.all()
        #expect(inMemory.first?.inputText.contains("личное") == true)    // this session's journal keeps it in memory
        await rec.clearAll()
        let afterClear = await rec.all()
        #expect(!FileManager.default.fileExists(atPath: url.path) && afterClear.isEmpty)
    }

    @Test("the updates folder is private to the user and a symlink is refused")
    func updatesFolder() throws {
        let dir = try scratch("updates")
        defer { try? FileManager.default.removeItem(at: dir) }
        let target = dir.appendingPathComponent("Updates", isDirectory: true)
        try AppUpdater.secureDirectory(target)
        let perms = (try FileManager.default.attributesOfItem(atPath: target.path)[.posixPermissions] as? NSNumber)?.intValue
        #expect(perms == 0o700)
        let link = dir.appendingPathComponent("Link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        #expect(throws: AppUpdater.Failure.self) { try AppUpdater.secureDirectory(link) }
    }

    @Test("SHA-256 of a file, and the published hash taken from a release")
    func checksum() throws {
        let dir = try scratch("sha")
        defer { try? FileManager.default.removeItem(at: dir) }
        let f = dir.appendingPathComponent("a.txt")
        try Data("abc".utf8).write(to: f)
        #expect(try AppUpdater.sha256(of: f) == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        let h = String(repeating: "0f", count: 32)
        let current = try #require(AppVersion("0.0.1-alpha"))
        let inNotes = #"""
        [{"tag_name":"v0.0.9-alpha","draft":false,"prerelease":true,"body":"SkyDrive-0.0.9-alpha.zip sha256 \#(h)",
          "assets":[{"name":"SkyDrive-0.0.9-alpha.zip","browser_download_url":"https://example.test/a.zip"},
                    {"name":"SkyDrive-0.0.9-alpha.zip.sha256","browser_download_url":"https://example.test/a.zip.sha256"}]}]
        """#
        let r = try #require(try AppUpdater.pick(from: Data(inNotes.utf8), current: current))
        #expect(r.tag == "v0.0.9-alpha" && r.sha256 == h && r.checksumURL?.lastPathComponent == "a.zip.sha256")
        let asDigest = #"""
        [{"tag_name":"v0.0.8-alpha","draft":false,"prerelease":true,"body":"",
          "assets":[{"name":"SkyDrive-0.0.8-alpha.zip","browser_download_url":"https://example.test/b.zip","digest":"sha256:\#(h)"}]}]
        """#
        #expect(try AppUpdater.pick(from: Data(asDigest.utf8), current: current)?.sha256 == h)
        let none = #"""
        [{"tag_name":"v0.0.7-alpha","draft":false,"prerelease":true,"body":"Исправления",
          "assets":[{"name":"SkyDrive-0.0.7-alpha.zip","browser_download_url":"https://example.test/c.zip"}]}]
        """#
        let plain = try #require(try AppUpdater.pick(from: Data(none.utf8), current: current))
        #expect(plain.sha256 == nil && plain.checksumURL == nil)
    }

    @Test("«очистить всю историю» empties the history, the logs, the conversation and the undo stack")
    func clearAll() async throws {
        let dir = try scratch("clear")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try SQLiteStore(path: dir.appendingPathComponent("s.sqlite").path)
        let steps = dir.appendingPathComponent("steps.jsonl")
        let rt = SkyDriveRuntime(catalog: AppCatalog(entries: []), store: store,
                                 traceRecorder: TraceRecorder(logFileURL: dir.appendingPathComponent("traces.jsonl")),
                                 library: nil, stepLogURL: steps, registry: OpRegistry(handlers: []))
        try await store.recordTrace(CommandTrace(inputText: "x", status: .succeeded))
        await rt.traceRecorder.record(CommandTrace(inputText: "x", status: .succeeded))
        await rt.stepLog?.record(StepRecord(session: "s", phrase: "x", route: "r", tier: 1, step: "x", op: "o", args: [:], risk: "reversible", result: "ok", summary: "x", ms: 0))
        _ = rt.engine.conversation.register("текст")
        rt.engine.undo.record(title: "x", steps: [UndoRecord(title: "x", inverse: [OpCall("vol.set", ["value": "1"])])])
        await rt.clearAllHistory()
        #expect(try await store.recentHistory(limit: 5).isEmpty)
        #expect(!FileManager.default.fileExists(atPath: dir.appendingPathComponent("traces.jsonl").path))
        #expect(!FileManager.default.fileExists(atPath: steps.path))
        #expect(rt.engine.conversation.render() == nil && !rt.engine.undo.canUndo)
    }
}
