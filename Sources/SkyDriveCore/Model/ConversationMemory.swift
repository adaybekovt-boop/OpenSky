import Foundation

/// What was said and done in the last minutes, and the texts the agent wrote, kept in memory only (never on disk).
/// «вставь этот промпт», «ну, вписывай», «и сегодняшнюю дату» make sense only next to the turn before them.
public final class ConversationMemory: Sendable {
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

    private struct State {
        var turns: [Turn] = []
        var artifacts: [Artifact] = []
        var counter = 0
        /// The text in use now, apart from storage order: going back to an earlier version makes it current again.
        var currentID: String?
        /// The newest text was too long to keep: «last» must not fall back to an older one.
        var latestRejected = false

        mutating func prune(_ now: Date, window: TimeInterval) {
            turns.removeAll { now.timeIntervalSince($0.at) > window }
            artifacts.removeAll { now.timeIntervalSince($0.at) > window }
        }

        mutating func add(_ text: String, _ now: Date, maxArtifacts: Int) -> String {
            counter += 1
            let id = "A\(counter)"
            artifacts.append(Artifact(id: id, text: text, at: now))
            if artifacts.count > maxArtifacts { artifacts.removeFirst(artifacts.count - maxArtifacts) }
            currentID = id
            latestRejected = false
            return id
        }

        /// Makes a kept text current again and restarts its 15 minutes.
        mutating func select(_ id: String, _ now: Date) {
            guard let i = artifacts.firstIndex(where: { $0.id == id }) else { return }
            let a = artifacts.remove(at: i)
            artifacts.append(Artifact(id: a.id, text: a.text, at: now))
            currentID = id
            latestRejected = false
        }
    }

    private let state = Guarded(State())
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
        guard !text.isEmpty else { return nil }
        return state.withLock { s in
            s.prune(now, window: window)
            guard text.count <= Self.maxArtifactChars else {
                s.currentID = nil
                s.latestRejected = true
                return nil
            }
            if let same = s.artifacts.last(where: { $0.text == text }) {
                s.select(same.id, now)
                return same.id
            }
            return s.add(text, now, maxArtifacts: maxArtifacts)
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
        state.withLock { s in
            s.prune(now, window: window)
            // Registered while the model wrote it (kept even if the run failed later: a draft that was not sent).
            var id: String? = writtenID.flatMap { w in s.artifacts.contains { $0.id == w } ? w : nil }
            if id == nil, let written, written.count <= Self.maxArtifactChars {
                id = s.artifacts.last(where: { $0.text == written })?.id ?? s.add(written, now, maxArtifacts: maxArtifacts)
            }
            let reply = outcome.reply.map { Self.short($0, 240) }
            s.turns.append(Turn(at: now, user: Self.short(user, 400), source: trace.planSource ?? "local", status: trace.status,
                                did: Array(did), reply: reply, artifactID: id))
            if s.turns.count > maxTurns { s.turns.removeFirst(s.turns.count - maxTurns) }
        }
    }

    /// «A2», «a2», «2» or «last»/empty for the newest one.
    public func artifact(_ ref: String?, now: Date = Date()) -> Artifact? {
        state.withLock { s in
            s.prune(now, window: window)
            let r = (ref ?? "").trimmingCharacters(in: .whitespaces).uppercased()
            if r.isEmpty || r == "LAST" || r == "LATEST" || r == "CURRENT" {
                if s.latestRejected { return nil }
                return s.artifacts.first { $0.id == s.currentID } ?? s.artifacts.last
            }
            let id = r.hasPrefix("A") ? r : "A" + r
            guard let found = s.artifacts.first(where: { $0.id == id }) else { return nil }
            s.select(found.id, now)            // chosen again: it is the current one now
            return s.artifacts.last
        }
    }

    public var isEmpty: Bool { state.withLock { $0.turns.isEmpty && $0.artifacts.isEmpty } }

    public func clear() { state.withLock { s in s.turns.removeAll(); s.artifacts.removeAll(); s.currentID = nil; s.latestRejected = false } }

    /// The block that goes before the user's words in the model request; nil when there is nothing recent.
    public func render(now: Date = Date()) -> String? {
        state.withLock { s in
            s.prune(now, window: window)
            guard !s.turns.isEmpty || !s.artifacts.isEmpty else { return nil }
            var lines: [String] = ["<recent_conversation>"]
            for t in s.turns {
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
            for a in s.artifacts.reversed() {
                // Past the budget only the id and size go: paste_text still inserts the whole text from here.
                guard budget > 0 else { lines.append("<artifact id=\"\(a.id)\" chars=\"\(a.text.count)\" shown=\"0\"/>"); continue }
                let body = String(a.text.prefix(budget))
                budget -= body.count
                let cut = body.count < a.text.count ? " truncated=\"true\"" : ""
                let cur = a.id == s.currentID ? " current=\"true\"" : ""
                lines.append("<artifact id=\"\(a.id)\" chars=\"\(a.text.count)\"\(cur)\(cut)>\n\(Self.escape(body))\n</artifact>")
            }
            return lines.joined(separator: "\n")
        }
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
