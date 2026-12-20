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

    static let maxArtifactChars = 6000

    /// Called by the engine for every finished run, local or model.
    public func record(_ outcome: ExecutionOutcome, now: Date = Date()) {
        let trace = outcome.trace
        let user = trace.inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !user.isEmpty else { return }
        var written: String?
        for step in outcome.plan?.steps ?? [] {
            if case .op(let call) = step.action, call.name == "reply", let a = call.args["artifact"]?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty {
                written = String(a.prefix(Self.maxArtifactChars))
            }
        }
        let did = outcome.stepResults.filter { $0.reply == nil }.map { Self.short($0.summary, 90) }.prefix(6)
        lock.withLock {
            prune(now)
            var id: String?
            if let written, trace.status == .succeeded {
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
                guard budget > 0 else { break }
                let body = String(a.text.prefix(budget))
                budget -= body.count
                lines.append("<artifact id=\"\(a.id)\" chars=\"\(a.text.count)\">\n\(Self.escape(body))\n</artifact>")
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
