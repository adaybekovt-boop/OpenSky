import Foundation

/// One line per step, written to a local file: what was asked, what ran, how it ended. Text the user typed or sent is not stored,
/// only its length; keys and tokens are masked.
public struct StepRecord: Codable, Sendable, Equatable {
    public var time: Date
    public var session: String
    public var phrase: String
    public var route: String
    public var tier: Int
    public var step: String
    public var op: String
    public var args: [String: String]
    public var risk: String
    public var result: String
    public var summary: String
    public var ms: Double
    public var dryRun: Bool

    public init(time: Date = Date(), session: String, phrase: String, route: String, tier: Int, step: String, op: String,
                args: [String: String], risk: String, result: String, summary: String, ms: Double, dryRun: Bool = false) {
        self.time = time; self.session = session; self.phrase = phrase; self.route = route; self.tier = tier; self.step = step
        self.op = op; self.args = args; self.risk = risk; self.result = result; self.summary = summary; self.ms = ms; self.dryRun = dryRun
    }

    static let contentKeys: Set<String> = ["text", "artifact", "body", "content", "message", "password", "subject", "token", "secret", "api_key"]
    static let contentOps: Set<String> = ["msg.send", "msg.compose", "telegram.send", "telegram.draft", "mail.compose", "keys.type", "text.paste", "clip.set", "notes.new", "ui.sticker",
                                         "safety.manual", "safety.forbidden", "reminders.add", "calendar.new_event"]

    /// Arguments as they may be written down.
    public static func sanitized(_ args: [String: String]) -> [String: String] {
        var out: [String: String] = [:]
        for (k, v) in args {
            out[k] = contentKeys.contains(k.lowercased()) ? "‹\(v.count) симв.›" : String(Secrets.redact(v).prefix(160))
        }
        return out
    }

    /// Removes message / typed payloads and redacts secrets from free-text fields before persisting to steps.jsonl.
    public static func safeText(_ text: String, op: String) -> String {
        if contentOps.contains(op) || SecretText.mentionsSecret(text) { return "‹\(op) · \(text.count) симв.›" }
        return String(Secrets.redact(text).prefix(200))
    }
}

public actor StepLog {
    public static func defaultURL() -> URL? {
        guard let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        return base.appendingPathComponent("SkyDrive", isDirectory: true).appendingPathComponent("steps.jsonl")
    }

    private let url: URL?
    private let maxBytes: Int
    private let encoder: JSONEncoder
    private var handle: FileHandle?
    public private(set) var written = 0

    public init(url: URL? = StepLog.defaultURL(), maxBytes: Int = 2_000_000) {
        self.url = url
        self.maxBytes = maxBytes
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.withoutEscapingSlashes]
        self.encoder = e
    }

    /// «Очистить всю историю и логи»: both files are deleted.
    public func clear() {
        try? handle?.close()
        handle = nil
        guard let url else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("1.jsonl"))
    }

    public func record(_ r: StepRecord) {
        guard let url, var data = try? encoder.encode(r) else { return }
        data.append(0x0A)
        do {
            if handle == nil {
                try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil) }
                handle = try FileHandle(forWritingTo: url)
            }
            guard let h = handle else { return }
            let size = (try? h.seekToEnd()) ?? 0
            if Int(size) + data.count > maxBytes {
                try? h.close()
                handle = nil
                let old = url.deletingPathExtension().appendingPathExtension("1.jsonl")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
                FileManager.default.createFile(atPath: url.path, contents: nil)
                handle = try FileHandle(forWritingTo: url)
            }
            try handle?.write(contentsOf: data)
            written += 1
        } catch {
            handle = nil
        }
    }

    /// The last `limit` records (for the settings window and tests).
    public func recent(_ limit: Int = 50) -> [StepRecord] {
        guard let url, let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return text.split(separator: "\n").suffix(limit).compactMap { try? d.decode(StepRecord.self, from: Data($0.utf8)) }
    }

    public func close() { try? handle?.close(); handle = nil }
}
