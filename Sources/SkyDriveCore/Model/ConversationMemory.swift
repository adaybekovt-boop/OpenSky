import Foundation

/// Structured topic of a conversation turn so short follow-ups («А завтра?», «А в Алматы?», «А свободное время?»)
/// continue the exact subject even without repeating nouns.
public enum ConversationTopic: Sendable, Equatable {
    case weather(city: String?, dayOffset: Int)
    case schedule(dayOffset: Int)
    case files(query: String?)
    case diagnostics
    case notifications
    case screen
    case translation(targetLang: String?)
    case app(bundleID: String, name: String)

    public var label: String {
        switch self {
        case .weather(let city, let day):
            let d = day == 1 ? "завтра" : (day == 2 ? "послезавтра" : (day == -1 ? "неделя" : "сегодня"))
            return "weather(city=\(city ?? "auto"), day=\(d))"
        case .schedule(let day):
            let d = day == 1 ? "завтра" : (day == -1 ? "неделя" : "сегодня")
            return "schedule(day=\(d))"
        case .files(let q):
            return "files(query=\(q ?? "recent"))"
        case .diagnostics: return "diagnostics"
        case .notifications: return "notifications"
        case .screen: return "screen"
        case .translation(let l): return "translation(lang=\(l ?? "auto"))"
        case .app(_, let name): return "app(\(name))"
        }
    }
}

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
        public let topic: ConversationTopic?
        let operation: OpCall?
        let timerID: Int?
        let files: [URL]
    }

    /// A text the agent produced for the user to use somewhere: a prompt, a message, a letter.
    public struct Artifact: Sendable, Equatable {
        public let id: String
        public let text: String
        public let at: Date
    }

    private struct State {
        var turns: [Turn] = []
        var followUpCutoff = Date.distantPast
        var artifacts: [Artifact] = []
        var counter = 0
        /// The text in use now, apart from storage order: going back to an earlier version makes it current again.
        var currentID: String?
        /// The newest text was too long to keep: «last» must not fall back to an older one.
        var latestRejected = false
        /// A voice session (the mic button on until it is pressed again): every phrase in it is one conversation,
        /// kept whole for the whole session, however long it lasts.
        var sessionStart: Date?

        mutating func prune(_ now: Date, window: TimeInterval) {
            if sessionStart == nil { turns.removeAll { now.timeIntervalSince($0.at) > window } }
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
        let inSession = state.withLock { $0.sessionStart != nil }
        let did = outcome.stepResults.filter { $0.reply == nil }.map { Self.short($0.summary, 90) }.prefix(inSession ? 12 : 6)
        let inferredTopic = trace.status == .succeeded ? Self.inferTopic(from: outcome) : nil
        var operation: OpCall?
        if trace.status == .succeeded, outcome.plan?.steps.count == 1,
           case .op(let op)? = outcome.plan?.steps.first?.action,
           ["vol.change","bright.change","weather.get","schedule.read","timer.start","timer.adjust","fs.recent","say"].contains(op.name) {
            operation = op
        }
        let last = outcome.stepResults.last
        state.withLock { s in
            s.prune(now, window: window)
            // Registered while the model wrote it (kept even if the run failed later: a draft that was not sent).
            var id: String? = writtenID.flatMap { w in s.artifacts.contains { $0.id == w } ? w : nil }
            if id == nil, let written, written.count <= Self.maxArtifactChars {
                id = s.artifacts.last(where: { $0.text == written })?.id ?? s.add(written, now, maxArtifacts: maxArtifacts)
            }
            let reply = outcome.reply.map { Self.short($0, s.sessionStart != nil ? 600 : 240) }
            s.turns.append(Turn(at: now, user: Self.short(user, s.sessionStart != nil ? 800 : 400), source: trace.planSource ?? "local", status: trace.status,
                                did: Array(did), reply: reply, artifactID: id, topic: inferredTopic,
                                operation: operation, timerID: last?.timerID, files: last?.recentFiles ?? []))
            let keep = s.sessionStart != nil ? Self.sessionTurns : maxTurns
            if s.turns.count > keep { s.turns.removeFirst(s.turns.count - keep) }
        }
    }

    /// Most recent topic still relevant for short follow-ups («А завтра?», «А в Алматы?»):
    /// within the voice session or the last 5 minutes.
    public func latestTopic(now: Date = Date(), maxAge: TimeInterval = 5 * 60) -> ConversationTopic? {
        latestTurn(now: now, maxAge: maxAge)?.topic
    }

    func latestTurn(now: Date = Date(), maxAge: TimeInterval = 5 * 60) -> Turn? {
        state.withLock { s in
            s.prune(now, window: window)
            guard let turn = s.turns.last, turn.at >= s.followUpCutoff, turn.status == .succeeded,
                  now.timeIntervalSince(turn.at) <= maxAge else { return nil }
            return turn
        }
    }

    func resetFollowUp() {
        state.withLock { $0.followUpCutoff = Date() }
    }

    /// True when there was a turn recently enough that an elliptical phrase («а завтра?», «не, я про другое») makes sense.
    public func hasRecentTurn(now: Date = Date(), maxAge: TimeInterval = 5 * 60) -> Bool {
        state.withLock { s in
            s.prune(now, window: window)
            guard let last = s.turns.last else { return false }
            return s.sessionStart != nil || now.timeIntervalSince(last.at) <= maxAge
        }
    }

    /// Infers structured topic metadata from executed steps so follow-ups know the active subject and parameters.
    static func inferTopic(from outcome: ExecutionOutcome) -> ConversationTopic? {
        let steps = outcome.plan?.steps ?? []
        for step in steps.reversed() {
            switch step.action {
            case .op(let call):
                switch call.name {
                case "weather.get", "weather.open":
                    let city = call.args["city"].flatMap { $0.isEmpty ? nil : $0 }
                        ?? outcome.stepResults.last?.weatherCity ?? extractCityFromWeatherSummary(outcome.reply)
                    let dayOffset: Int
                    switch (call.args["day"] ?? "today").lowercased() {
                    case "tomorrow": dayOffset = 1
                    case "day_after": dayOffset = 2
                    case "week": dayOffset = -1
                    default: dayOffset = 0
                    }
                    return .weather(city: city, dayOffset: dayOffset)
                case "schedule.read":
                    let dayOffset: Int
                    switch (call.args["day"] ?? "today").lowercased() {
                    case "tomorrow": dayOffset = 1
                    case "day_after": dayOffset = 2
                    case "week": dayOffset = -1
                    default: dayOffset = 0
                    }
                    return .schedule(dayOffset: dayOffset)
                case "fs.spotlight", "fs.recent", "fs.open_named", "fs.reveal_named":
                    return .files(query: call.args["query"] ?? call.args["name"])
                case "sys.diagnose":
                    return .diagnostics
                case "sys.notifications":
                    return .notifications
                case "screen.ocr", "screen.capture", "ax.snapshot":
                    return .screen
                default: break
                }
            case .openApp(let app):
                return .app(bundleID: app.bundleID, name: app.displayName)
            default: break
            }
        }
        return nil
    }

    private static func extractCityFromWeatherSummary(_ reply: String?) -> String? {
        guard let reply, let colon = reply.firstIndex(of: ":") else { return nil }
        let prefix = String(reply[..<colon]).trimmingCharacters(in: .whitespaces)
        guard !prefix.isEmpty, prefix.count <= 32, !prefix.lowercased().hasPrefix("завтра"), !prefix.lowercased().hasPrefix("сегодня") else { return nil }
        return prefix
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

    /// The mic button turned the voice session on: a new conversation starts (earlier turns go, written texts stay).
    public func beginSession(now: Date = Date()) {
        state.withLock { s in s.turns.removeAll(); s.sessionStart = now }
    }

    /// The voice session ended: its turns stay as ordinary recent history and age out as usual.
    public func endSession() { state.withLock { $0.sessionStart = nil } }

    public var inSession: Bool { state.withLock { $0.sessionStart != nil } }

    /// Turns kept in a voice session.
    static let sessionTurns = 60

    public var isEmpty: Bool { state.withLock { $0.turns.isEmpty && $0.artifacts.isEmpty } }

    public func clear() { state.withLock { s in s.turns.removeAll(); s.artifacts.removeAll(); s.currentID = nil; s.latestRejected = false } }

    /// The block that goes before the user's words in the model request; nil when there is nothing recent.
    public func render(now: Date = Date(), relevantTo query: String? = nil) -> String? {
        state.withLock { s in
            s.prune(now, window: window)
            guard !s.turns.isEmpty || !s.artifacts.isEmpty else { return nil }
            var lines: [String] = []
            let activeTopic = s.turns.last.flatMap { $0.at >= s.followUpCutoff && now.timeIntervalSince($0.at) <= 300 ? $0.topic : nil }
            let topicAttr = activeTopic.map { " active_topic=\"\($0.label)\"" } ?? ""
            if let start = s.sessionStart {
                lines.append("<recent_conversation voice_session=\"on\" started=\"\(Self.ago(now.timeIntervalSince(start)))\"\(topicAttr)>")
                lines.append("One continuous voice conversation: every phrase below was said in it, in order. The new request continues it: «это», «туда», «ещё раз», «нет, другой», «а теперь …», «а завтра?» refer to these turns, and the task may already be half done.")
            } else {
                lines.append("<recent_conversation\(topicAttr)>")
            }
            // Keep the complete local history. For long conversations send the last few
            // turns plus older directly relevant ones, in chronological order.
            let recentStart = max(0, s.turns.count - 8)
            let terms = query.map(PromptSlicer.queryStems) ?? []
            let hits = query == nil ? [] : s.turns.prefix(recentStart).indices.reversed().filter { i in
                !terms.isDisjoint(with: PromptSlicer.queryStems(s.turns[i].user))
            }.prefix(3).map { $0 }
            for (index,t) in s.turns.enumerated() {
                if query != nil && index < recentStart && !hits.contains(index) { continue }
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
