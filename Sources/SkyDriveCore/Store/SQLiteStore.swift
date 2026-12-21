import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public enum StoreError: Error, LocalizedError, Sendable {
    case openFailed(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "SQLite open failed: \(msg)"
        case .executionFailed(let msg): return "SQLite execution failed: \(msg)"
        }
    }
}

public struct StoredHistoryRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let inputText: String
    public let routeName: String?
    public let handTier: Int?
    public let status: String
    public let textToFirstActionMs: Double?
    public let textToVisibleResultMs: Double?
    public let outputSummary: String?
    public let createdAt: Date
}

public actor SQLiteStore {
    private nonisolated(unsafe) var db: OpaquePointer?
    public let path: String

    public init(path: String = SQLiteStore.defaultDatabasePath()) throws {
        self.path = path
        if path != ":memory:" {
            let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let opened = handle else {
            let msg = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let h = handle { sqlite3_close(h) }
            throw StoreError.openFailed(msg)
        }
        self.db = opened
        // Another connection (a second window, the bench) holding a lock makes this one wait, not fail.
        sqlite3_busy_timeout(opened, 3000)
        try Self.bootstrapSchema(db: opened)
        try Self.migrate(db: opened, path: path)
    }

    // MARK: versioned migrations

    /// The schema version this build writes (`PRAGMA user_version`).
    public static let schemaVersion: Int32 = 3

    /// Steps from one version to the next. Each runs in its own transaction; before the first step on an existing
    /// file the database is copied aside (`skydrive.sqlite.bak-v<from>`), so a failed upgrade never loses data.
    /// `unlessColumn`: the step adds that column, so it is skipped when the table already has it (a file whose version
    /// number was reset by hand, or a step that was applied and not recorded).
    static let migrations: [(to: Int32, sql: String, unlessColumn: (table: String, name: String)?)] = [
        // v1: the tables of `bootstrapSchema` (created there, idempotently).
        (1, "", nil),
        // v2: remembered plans are listed and trimmed newest first.
        (2, "CREATE INDEX IF NOT EXISTS idx_plan_cache_updated_at ON plan_cache(updated_at DESC);", nil),
        // v3: a remembered plan can be pinned: it is never pushed out when the memory is full.
        (3, "ALTER TABLE plan_cache ADD COLUMN pinned INTEGER NOT NULL DEFAULT 0;", (table: "plan_cache", name: "pinned")),
    ]

    private static func hasColumn(_ db: OpaquePointer, table: String, name: String) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let c = sqlite3_column_text(stmt, 1), String(cString: c) == name { return true }
        }
        return false
    }

    static func userVersion(_ db: OpaquePointer) -> Int32 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int(stmt, 0) : 0
    }

    private static func migrate(db: OpaquePointer, path: String) throws {
        let from = userVersion(db)
        guard from < schemaVersion else { return }
        if path != ":memory:", from > 0 || hasRows(db) { backup(db: db, path: path, from: from) }
        for step in migrations where step.to > from {
            var sql = "BEGIN IMMEDIATE;\n"
            let alreadyThere = step.unlessColumn.map { hasColumn(db, table: $0.table, name: $0.name) } ?? false
            if !step.sql.isEmpty, !alreadyThere { sql += step.sql + "\n" }
            sql += "PRAGMA user_version = \(step.to);\nCOMMIT;"
            var errMsg: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &errMsg) != SQLITE_OK {
                let message = errMsg.map { String(cString: $0) } ?? "migration v\(step.to)"
                sqlite3_free(errMsg)
                sqlite3_exec(db, "ROLLBACK;", nil, nil, nil)
                throw StoreError.executionFailed("миграция до v\(step.to): \(message)")
            }
        }
    }

    private static func hasRows(_ db: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        let sql = "SELECT (SELECT COUNT(*) FROM apps) + (SELECT COUNT(*) FROM command_history) + (SELECT COUNT(*) FROM plan_cache);"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int64(stmt, 0) > 0
    }

    /// A consistent copy (WAL included) next to the database; the last two are kept.
    private static func backup(db: OpaquePointer, path: String, from: Int32) {
        let target = "\(path).bak-v\(from)"
        try? FileManager.default.removeItem(atPath: target)
        let quoted = target.replacingOccurrences(of: "'", with: "''")
        if sqlite3_exec(db, "VACUUM INTO '\(quoted)';", nil, nil, nil) == SQLITE_OK {
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: target)
        }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let base = URL(fileURLWithPath: path).lastPathComponent + ".bak-v"
        let old = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
            .filter { $0.hasPrefix(base) }.sorted { (Int($0.dropFirst(base.count)) ?? 0) > (Int($1.dropFirst(base.count)) ?? 0) }
        for name in old.dropFirst(2) { try? FileManager.default.removeItem(at: dir.appendingPathComponent(name)) }
    }

    /// The schema version the open database is at (tests, diagnostics).
    public func currentSchemaVersion() -> Int32 {
        guard let db else { return 0 }
        return Self.userVersion(db)
    }

    /// «Очистить всю историю»: commands and remembered plans are deleted, and the file is compacted so the
    /// deleted text does not linger in free pages. App list (no personal data) stays.
    public func clearHistory() throws {
        try exec("DELETE FROM command_history; DELETE FROM plan_cache;")
        try? exec("PRAGMA wal_checkpoint(TRUNCATE);")
        try? exec("VACUUM;")
        // The copies made before a migration hold the whole history as it was (unmasked): they go too.
        guard path != ":memory:" else { return }
        let dir = URL(fileURLWithPath: path).deletingLastPathComponent()
        let base = URL(fileURLWithPath: path).lastPathComponent + ".bak-v"
        for name in (try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [] where name.hasPrefix(base) {
            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
        }
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    public static func defaultDatabasePath() -> String {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("SkyDrive", isDirectory: true)
            .appendingPathComponent("skydrive.sqlite")
            .path
    }

    private static func bootstrapSchema(db: OpaquePointer) throws {
        let sql = """
        PRAGMA journal_mode = WAL;
        PRAGMA synchronous = NORMAL;

        CREATE TABLE IF NOT EXISTS apps (
            bundle_id TEXT PRIMARY KEY,
            english_name TEXT NOT NULL,
            localized_name TEXT NOT NULL,
            aliases_json TEXT NOT NULL,
            app_path TEXT NOT NULL,
            url_schemes_json TEXT NOT NULL,
            has_scripting_dictionary INTEGER NOT NULL,
            updated_at REAL NOT NULL
        );

        CREATE TABLE IF NOT EXISTS command_history (
            id TEXT PRIMARY KEY,
            input_text TEXT NOT NULL,
            route_name TEXT,
            hand_tier INTEGER,
            status TEXT NOT NULL,
            text_to_first_action_ms REAL,
            text_to_visible_result_ms REAL,
            output_summary TEXT,
            created_at REAL NOT NULL
        );

        CREATE INDEX IF NOT EXISTS idx_command_history_created_at ON command_history(created_at DESC);

        CREATE TABLE IF NOT EXISTS plan_cache (
            normalized_phrase TEXT PRIMARY KEY,
            route_name TEXT NOT NULL,
            payload_json TEXT NOT NULL,
            hit_count INTEGER NOT NULL DEFAULT 1,
            updated_at REAL NOT NULL
        );
        """
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let message = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(errMsg)
            throw StoreError.executionFailed(message)
        }
    }

    public func saveApps(_ apps: [AppEntry]) throws {
        guard let db else { return }
        try exec("BEGIN IMMEDIATE TRANSACTION;")
        do {
            try exec("DELETE FROM apps;")
            let sql = """
            INSERT OR REPLACE INTO apps
            (bundle_id, english_name, localized_name, aliases_json, app_path, url_schemes_json, has_scripting_dictionary, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            let encoder = JSONEncoder()
            let now = Date().timeIntervalSince1970

            for app in apps {
                sqlite3_reset(stmt)
                sqlite3_clear_bindings(stmt)
                let aliasesData = (try? encoder.encode(app.aliases)) ?? Data("[]".utf8)
                let schemesData = (try? encoder.encode(app.urlSchemes)) ?? Data("[]".utf8)
                let aliasesStr = String(decoding: aliasesData, as: UTF8.self)
                let schemesStr = String(decoding: schemesData, as: UTF8.self)

                bindText(stmt, index: 1, value: app.bundleID)
                bindText(stmt, index: 2, value: app.englishName)
                bindText(stmt, index: 3, value: app.localizedName)
                bindText(stmt, index: 4, value: aliasesStr)
                bindText(stmt, index: 5, value: app.appURL.path)
                bindText(stmt, index: 6, value: schemesStr)
                sqlite3_bind_int(stmt, 7, app.hasScriptingDictionary ? 1 : 0)
                sqlite3_bind_double(stmt, 8, now)

                let rc = sqlite3_step(stmt)
                if rc != SQLITE_DONE {
                    throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db)))
                }
            }
            try exec("COMMIT;")
        } catch {
            try? exec("ROLLBACK;")
            throw error
        }
    }

    public func loadApps() throws -> [AppEntry] {
        guard let db else { return [] }
        let sql = """
        SELECT bundle_id, english_name, localized_name, aliases_json, app_path, url_schemes_json, has_scripting_dictionary
        FROM apps ORDER BY english_name ASC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        let decoder = JSONDecoder()
        var result: [AppEntry] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let bundleID = columnText(stmt, 0) ?? ""
            let englishName = columnText(stmt, 1) ?? ""
            let localizedName = columnText(stmt, 2) ?? englishName
            let aliasesJSON = columnText(stmt, 3) ?? "[]"
            let appPath = columnText(stmt, 4) ?? ""
            let schemesJSON = columnText(stmt, 5) ?? "[]"
            let hasSdef = sqlite3_column_int(stmt, 6) != 0

            let aliases = (try? decoder.decode([String].self, from: Data(aliasesJSON.utf8))) ?? []
            let schemes = (try? decoder.decode([String].self, from: Data(schemesJSON.utf8))) ?? []

            result.append(AppEntry(
                bundleID: bundleID,
                englishName: englishName,
                localizedName: localizedName,
                aliases: aliases,
                appURL: URL(fileURLWithPath: appPath),
                urlSchemes: schemes,
                hasScriptingDictionary: hasSdef
            ))
        }
        return result
    }

    public func recordTrace(_ trace: CommandTrace) throws {
        guard let db else { return }
        let sql = """
        INSERT OR REPLACE INTO command_history
        (id, input_text, route_name, hand_tier, status, text_to_first_action_ms, text_to_visible_result_ms, output_summary, created_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }

        // What the user dictated or typed for someone else is not kept; keys and tokens are masked (TracePrivacy).
        let trace = TracePrivacy.masked(trace)
        bindText(stmt, index: 1, value: trace.id.uuidString)
        bindText(stmt, index: 2, value: trace.inputText)
        bindOptionalText(stmt, index: 3, value: trace.routeName)
        if let tier = trace.handTier {
            sqlite3_bind_int(stmt, 4, Int32(tier))
        } else {
            sqlite3_bind_null(stmt, 4)
        }
        bindText(stmt, index: 5, value: trace.status.rawValue)
        if let t1 = trace.textToFirstActionMs {
            sqlite3_bind_double(stmt, 6, t1)
        } else {
            sqlite3_bind_null(stmt, 6)
        }
        if let t2 = trace.textToVisibleResultMs {
            sqlite3_bind_double(stmt, 7, t2)
        } else {
            sqlite3_bind_null(stmt, 7)
        }
        bindOptionalText(stmt, index: 8, value: trace.outputSummary ?? trace.errorMessage)
        sqlite3_bind_double(stmt, 9, trace.startedAt.timeIntervalSince1970)

        let rc = sqlite3_step(stmt)
        if rc != SQLITE_DONE {
            throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db)))
        }
    }

    public func recentHistory(limit: Int = 50) throws -> [StoredHistoryRecord] {
        guard let db else { return [] }
        let sql = """
        SELECT id, input_text, route_name, hand_tier, status, text_to_first_action_ms, text_to_visible_result_ms, output_summary, created_at
        FROM command_history ORDER BY created_at DESC LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db)))
        }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var rows: [StoredHistoryRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let tier: Int? = sqlite3_column_type(stmt, 3) == SQLITE_NULL ? nil : Int(sqlite3_column_int(stmt, 3))
            let t1: Double? = sqlite3_column_type(stmt, 5) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 5)
            let t2: Double? = sqlite3_column_type(stmt, 6) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 6)
            rows.append(StoredHistoryRecord(
                id: columnText(stmt, 0) ?? "",
                inputText: columnText(stmt, 1) ?? "",
                routeName: columnText(stmt, 2),
                handTier: tier,
                status: columnText(stmt, 4) ?? "",
                textToFirstActionMs: t1,
                textToVisibleResultMs: t2,
                outputSummary: columnText(stmt, 7),
                createdAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 8))
            ))
        }
        return rows
    }

    // MARK: remembered plans

    public struct RememberedPlan: Sendable, Equatable {
        public let phrase: String
        public let payload: String
        public let hits: Int
        public let updatedAt: Date
        public var pinned: Bool = false
    }

    public func rememberPlan(phrase: String, route: String, payload: String) throws {
        guard let db else { return }
        let sql = "INSERT OR REPLACE INTO plan_cache (normalized_phrase, route_name, payload_json, hit_count, updated_at, pinned) VALUES (?, ?, ?, COALESCE((SELECT hit_count FROM plan_cache WHERE normalized_phrase = ?), 0) + 1, ?, COALESCE((SELECT pinned FROM plan_cache WHERE normalized_phrase = ?), 0));"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db))) }
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, index: 1, value: phrase)
        bindText(stmt, index: 2, value: route)
        bindText(stmt, index: 3, value: payload)
        bindText(stmt, index: 4, value: phrase)
        sqlite3_bind_double(stmt, 5, Date().timeIntervalSince1970)
        bindText(stmt, index: 6, value: phrase)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db))) }
    }

    private static func quoted(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }

    /// A pinned plan stays when the memory is full and is listed first.
    public func setPlanPinned(phrase: String, pinned: Bool) throws {
        try exec("UPDATE plan_cache SET pinned = \(pinned ? 1 : 0) WHERE normalized_phrase = \(Self.quoted(phrase));")
    }

    /// The same plan under another phrase. A plan already kept under the new phrase is replaced by this one.
    /// False when there is no plan under the old phrase.
    @discardableResult
    public func renamePlan(from old: String, to new: String) throws -> Bool {
        guard old != new else { return true }
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM plan_cache WHERE normalized_phrase = ?;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return false }
        bindText(stmt, index: 1, value: old)
        let exists = sqlite3_step(stmt) == SQLITE_ROW && sqlite3_column_int(stmt, 0) > 0
        sqlite3_finalize(stmt)
        guard exists else { return false }
        try exec("BEGIN IMMEDIATE; DELETE FROM plan_cache WHERE normalized_phrase = \(Self.quoted(new)); UPDATE plan_cache SET normalized_phrase = \(Self.quoted(new)) WHERE normalized_phrase = \(Self.quoted(old)); COMMIT;")
        return true
    }

    /// The stored plan for a phrase; every recall counts as a hit.
    public func recallPlan(phrase: String) throws -> RememberedPlan? {
        guard let db else { return nil }
        var stmt: OpaquePointer?
        let sql = "SELECT payload_json, hit_count, updated_at FROM plan_cache WHERE normalized_phrase = ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw StoreError.executionFailed(String(cString: sqlite3_errmsg(db))) }
        bindText(stmt, index: 1, value: phrase)
        var found: RememberedPlan?
        if sqlite3_step(stmt) == SQLITE_ROW, let payload = columnText(stmt, 0) {
            found = RememberedPlan(phrase: phrase, payload: payload, hits: Int(sqlite3_column_int(stmt, 1)) + 1, updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 2)))
        }
        sqlite3_finalize(stmt)
        if found != nil {
            try exec("UPDATE plan_cache SET hit_count = hit_count + 1, updated_at = \(Date().timeIntervalSince1970) WHERE normalized_phrase = '\(phrase.replacingOccurrences(of: "'", with: "''"))';")
        }
        return found
    }

    public func forgetPlan(phrase: String) throws {
        try exec("DELETE FROM plan_cache WHERE normalized_phrase = '\(phrase.replacingOccurrences(of: "'", with: "''"))';")
    }

    public func clearPlans() throws { try exec("DELETE FROM plan_cache;") }

    public func planCount() throws -> Int {
        guard let db else { return 0 }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM plan_cache;", -1, &stmt, nil) == SQLITE_OK, let stmt else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? Int(sqlite3_column_int(stmt, 0)) : 0
    }

    /// The oldest, least used plans go first when the memory is over its size.
    public func trimPlans(keep: Int) throws {
        try exec("DELETE FROM plan_cache WHERE normalized_phrase IN (SELECT normalized_phrase FROM plan_cache WHERE pinned = 0 ORDER BY hit_count ASC, updated_at ASC LIMIT max(0, (SELECT COUNT(*) FROM plan_cache) - \(keep)));")
    }

    public func listPlans(limit: Int = 100) throws -> [RememberedPlan] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        let sql = "SELECT normalized_phrase, payload_json, hit_count, updated_at, pinned FROM plan_cache ORDER BY pinned DESC, updated_at DESC LIMIT ?;"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
        var rows: [RememberedPlan] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(RememberedPlan(phrase: columnText(stmt, 0) ?? "", payload: columnText(stmt, 1) ?? "", hits: Int(sqlite3_column_int(stmt, 2)), updatedAt: Date(timeIntervalSince1970: sqlite3_column_double(stmt, 3)), pinned: sqlite3_column_int(stmt, 4) != 0))
        }
        return rows
    }

    private func exec(_ sql: String) throws {
        guard let db else { return }
        var errMsg: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errMsg)
        if rc != SQLITE_OK {
            let msg = errMsg.map { String(cString: $0) } ?? "code \(rc)"
            sqlite3_free(errMsg)
            throw StoreError.executionFailed(msg)
        }
    }

    private func bindText(_ stmt: OpaquePointer, index: Int32, value: String) {
        value.withCString { cStr in
            _ = sqlite3_bind_text(stmt, index, cStr, -1, SQLITE_TRANSIENT)
        }
    }

    private func bindOptionalText(_ stmt: OpaquePointer, index: Int32, value: String?) {
        if let value {
            bindText(stmt, index: index, value: value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    private func columnText(_ stmt: OpaquePointer, _ index: Int32) -> String? {
        guard sqlite3_column_type(stmt, index) != SQLITE_NULL,
              let ptr = sqlite3_column_text(stmt, index) else {
            return nil
        }
        return String(cString: ptr)
    }
}
