import Foundation

/// What was said and done in the last minutes, and the texts the agent wrote, kept in memory only (never on disk).
/// «вставь этот промпт», «ну, вписывай», «и сегодняшнюю дату» make sense only next to the turn before them.
public final class ConversationMemory: @unchecked Sendable {
    public struct Turn: Sendable {
        public let at: Date
        public let user: String
        public let source: String
        public let status: TraceStatus
        public let did: [String]
        public let reply: String?
        public let artifactID: String?
    }

    /// A text the agent produced for the user to use somewhere: a prompt, a message, a letter.
    public struct Artifact: Sendable, Equatable {
        public let id: String
        public let text: String
        public let at: Date
    }

    private let lock = NSLock()
    private var turns: [Turn] = []
    private var artifacts: [Artifact] = []
    private var counter = 0
    let window: TimeInterval
    let maxTurns: Int
    let maxArtifacts: Int

    public init(window: TimeInterval = 15 * 60, maxTurns: Int = 8, maxArtifacts: Int = 4) {
        self.window = window
        self.maxTurns = maxTurns
        self.maxArtifacts = maxArtifacts
    }

    /// A written text is kept exactly as written up to this size; a longer one is not kept (and so never pasted cut short).
    static let maxArtifactChars = 20_000

    /// Called when the model writes the text, before its run ends: a paste later in the same answer can use it.
    /// Returns the id, or nil when the text is too long to keep exactly.
    public func register(_ text: String, now: Date = Date()) -> String? {
        guard !text.isEmpty, text.count <= Self.maxArtifactChars else { return nil }
        return lock.withLock {
            prune(now)
            if let same = artifacts.last(where: { $0.text == text }) { return same.id }
            counter += 1
            let id = "A\(counter)"
            artifacts.append(Artifact(id: id, text: text, at: now))
            if artifacts.count > maxArtifacts { artifacts.removeFirst(artifacts.count - maxArtifacts) }
            return id
        }
    }

    /// Called by the engine for every finished run, local or model.
    public func record(_ outcome: ExecutionOutcome, now: Date = Date()) {
        let trace = outcome.trace
        let user = trace.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty else { return }
        var written: String?
        var writtenID: String?
        for step in outcome.plan?.steps ?? [] {
            if case .op(let call) = step.action, call.name == "reply", let a = call.args["artifact"], !a.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                written = a
                writtenID = call.args["artifact_id"]
            }
        }
        let did = outcome.stepResults.filter { $0.reply == nil }.map { Self.short($0.summary, 90) }.prefix(6)
        lock.withLock {
            prune(now)
            // Registered while the model wrote it (kept even if the run failed later: a draft that was not sent).
            var id: String? = writtenID.flatMap { w in artifacts.contains { $0.id == w } ? w : nil }
            if id == nil, let written, written.count <= Self.maxArtifactChars {
                counter += 1
                id = "A\(counter)"
                artifacts.append(Artifact(id: id!, text: written, at: now))
                if artifacts.count > maxArtifacts { artifacts.removeFirst(artifacts.count - maxArtifacts) }
            }
            let reply = outcome.reply.map { Self.short($0, 240) }
            turns.append(Turn(at: now, user: Self.short(user, 400), source: trace.planSource ?? "local", status: trace.status,
                              did: Array(did), reply: reply, artifactID: id))
            if turns.count > maxTurns { turns.removeFirst(turns.count - maxTurns) }
        }
    }

    /// «A2», «a2», «2» or «last»/empty for the newest one.
    public func artifact(_ ref: String?, now: Date = Date()) -> Artifact? {
        lock.withLock {
            prune(now)
            let r = (ref ?? "").trimmingCharacters(in: .whitespaces).uppercased()
            if r.isEmpty || r == "LAST" || r == "LATEST" { return artifacts.last }
            let id = r.hasPrefix("A") ? r : "A" + r
            return artifacts.first { $0.id == id }
        }
    }

    public var isEmpty: Bool { lock.withLock { turns.isEmpty && artifacts.isEmpty } }

    public func clear() { lock.withLock { turns.removeAll(); artifacts.removeAll() } }

    /// The block that goes before the user's words in the model request; nil when there is nothing recent.
    public func render(now: Date = Date()) -> String? {
        lock.withLock {
            prune(now)
            guard !turns.isEmpty || !artifacts.isEmpty else { return nil }
            var lines: [String] = ["<recent_conversation>"]
            for t in turns {
                let ago = Self.ago(now.timeIntervalSince(t.at))
                lines.append("[\(ago)] user: \(t.user)")
                var parts: [String] = []
                if t.status != .succeeded { parts.append("status: \(t.status.rawValue)") }
                if !t.did.isEmpty { parts.append("did: " + t.did.joined(separator: "; ")) }
                if let r = t.reply, t.artifactID == nil { parts.append("said: \(r)") }
                if let a = t.artifactID { parts.append("wrote text \(a)") }
                if !parts.isEmpty { lines.append("  agent (\(t.source)): " + parts.joined(separator: " · ")) }
            }
            lines.append("</recent_conversation>")
            // The newest texts in full: the model can edit them or paste them with paste_text(artifact).
            var budget = 7000
            for a in artifacts.reversed() {
                // Past the budget only the id and size go: paste_text still inserts the whole text from here.
                guard budget > 0 else { lines.append("<artifact id=\"\(a.id)\" chars=\"\(a.text.count)\" shown=\"0\"/>"); continue }
                let body = String(a.text.prefix(budget))
                budget -= body.count
                let cut = body.count < a.text.count ? " truncated=\"true\"" : ""
                lines.append("<artifact id=\"\(a.id)\" chars=\"\(a.text.count)\"\(cut)>\n\(Self.escape(body))\n</artifact>")
            }
            return lines.joined(separator: "\n")
        }
    }

    private func prune(_ now: Date) {
        turns.removeAll { now.timeIntervalSince($0.at) > window }
        artifacts.removeAll { now.timeIntervalSince($0.at) > window }
    }

    static func short(_ s: String, _ n: Int) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count > n ? String(one.prefix(n)) + "…" : one
    }

    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "</artifact>", with: "&lt;/artifact&gt;")
            .replacingOccurrences(of: "</recent_conversation>", with: "&lt;/recent_conversation&gt;")
    }

    static func ago(_ seconds: TimeInterval) -> String {
        if seconds < 60 { return "\(max(0, Int(seconds))) s ago" }
        return "\(Int(seconds / 60)) min ago"
    }
}
