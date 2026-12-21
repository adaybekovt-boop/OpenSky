import Foundation

/// A plan the model made and that worked is kept under the exact phrase. The second time the phrase comes, the plan runs
/// straight from here: no model call, and the engine's risk table still checks every step.
public struct PlanMemory: Sendable {
    public static let capacity = 400
    let store: SQLiteStore

    public init(store: SQLiteStore) { self.store = store }

    /// «Открой, пожалуйста, Заметки!» and «открой заметки» are one phrase.
    public static func key(for text: String) -> String {
        let polite: Set<String> = ["пожалуйста", "плиз", "please", "слушай", "ну", "давай", "эй", "ладно", "слушайте"]
        let words = FuzzyMatcher.normalize(text).split(separator: " ").map(String.init).filter { !polite.contains($0) }
        return words.joined(separator: " ")
    }

    // MARK: stored form

    struct StoredStep: Codable {
        var id: String
        var deps: [String]
        var desc: String
        var kind: String          // openApp, hideApp, openURL, op, clickByName
        var bundleID: String?
        var url: String?
        var inApp: String?
        var op: String?
        var args: [String: String]?
        var name: String?
        var role: String?
    }

    struct StoredPlan: Codable {
        var route: String
        var steps: [StoredStep]
    }

    /// Steps that depend on what happened to be on screen, live external/system data, or that talk to the user, are not worth keeping.
    static let unkeepableOps: Set<String> = ["agent.ask", "agent.repeat", "agent.stop", "agent.mode", "agent.help", "ax.snapshot", "ax.click_ref", "ax.play_result", "keys.click_at", "screen.capture", "screen.ocr",
                                             // Live data or content of the moment: replaying it would repeat stale weather, schedule, or yesterday's text.
                                             "reminders.add", "timer.start", "timer.adjust", "fs.open_result", "weather.get", "schedule.read", "sys.diagnose", "sys.notifications", "fs.recent", "fs.spotlight", "profile.set", "profile.wrap_up",
                                             "text.paste", "keys.type", "msg.send", "msg.compose", "telegram.send", "telegram.draft", "mail.compose", "clip.set", "notes.new", "ui.sticker"]

    /// «вставь этот промпт», «отправь его»: the phrase points at the conversation, so the same words mean a new thing each time.
    static func pointsAtConversation(_ key: String) -> Bool {
        let words = Set(key.split(separator: " ").map(String.init))
        return !words.isDisjoint(with: SimpleCommand.deictic) || words.contains("промпт") || words.contains("prompt")
    }

    static func encode(_ plan: ExecutionPlan) -> StoredPlan? {
        // The model's reply step is only an answer for that moment; it is not part of what to repeat.
        let kept = plan.steps.filter { step in
            if case .op(let c) = step.action, c.name == "reply" { return false }
            return true
        }
        guard !kept.isEmpty else { return nil }
        guard Set(kept.map(\.id)).count == kept.count else { return nil }      // repeated ids: such a plan is not worth keeping
        let newID = Dictionary(uniqueKeysWithValues: kept.enumerated().map { ($1.id, "m\($0)") })
        var out: [StoredStep] = []
        for step in kept {
            var s = StoredStep(id: newID[step.id] ?? step.id, deps: step.dependsOn.compactMap { newID[$0] }, desc: step.description, kind: "")
            switch step.action {
            case .openApp(let a): s.kind = "openApp"; s.bundleID = a.bundleID
            case .hideApp(let a): s.kind = "hideApp"; s.bundleID = a.bundleID
            case .openURL(let u, let inApp): s.kind = "openURL"; s.url = u.absoluteString; s.inApp = inApp?.bundleID
            case .clickElementByName(let n, let r): s.kind = "clickByName"; s.name = n; s.role = r
            case .op(let c):
                if unkeepableOps.contains(c.name) { return nil }
                s.kind = "op"; s.op = c.name; s.args = c.args
            default:
                return nil     // snapshots, refs, raw scripts, blocked / confirmable markers
            }
            out.append(s)
        }
        return StoredPlan(route: plan.routeName, steps: out)
    }

    static func decode(_ stored: StoredPlan, text: String, catalog: AppCatalog) -> ExecutionPlan? {
        var steps: [PlanStep] = []
        for s in stored.steps {
            let action: StepAction
            switch s.kind {
            case "openApp":
                guard let id = s.bundleID, let a = catalog.app(bundleID: id) else { return nil }
                action = .openApp(a)
            case "hideApp":
                guard let id = s.bundleID, let a = catalog.app(bundleID: id) else { return nil }
                action = .hideApp(a)
            case "openURL":
                guard let raw = s.url, let u = URL(string: raw) else { return nil }
                var app: AppEntry?
                if let id = s.inApp { app = catalog.app(bundleID: id); if app == nil { return nil } }
                action = .openURL(u, inApp: app)
            case "clickByName":
                guard let n = s.name else { return nil }
                action = .clickElementByName(n, preferredRole: s.role)
            case "op":
                // Plans kept by an older version may hold a paste or a send: they are dropped, never replayed.
                guard let o = s.op, !unkeepableOps.contains(o) else { return nil }
                action = .op(OpCall(o, s.args ?? [:]))
            default:
                return nil
            }
            steps.append(PlanStep(id: s.id, action: action, dependsOn: s.deps, description: s.desc))
        }
        guard !steps.isEmpty else { return nil }
        return ExecutionPlan(inputText: text, routeName: "memory", confidence: 1.0, steps: steps, source: .memory)
    }

    // MARK: use

    /// Keeps the plan when the run is worth repeating. Returns true when it was stored.
    @discardableResult
    public func remember(_ text: String, plan: ExecutionPlan?, outcome: ExecutionOutcome) async -> Bool {
        guard let plan, plan.source == .model, outcome.trace.status == .succeeded else { return false }
        let key = Self.key(for: text)
        guard key.split(separator: " ").count >= 2, !Self.pointsAtConversation(key) else { return false }
        guard let stored = Self.encode(plan), let data = try? JSONEncoder().encode(stored), let json = String(data: data, encoding: .utf8) else { return false }
        do {
            try await store.rememberPlan(phrase: key, route: stored.route, payload: json)
            try await store.trimPlans(keep: Self.capacity)
            return true
        } catch { return false }
    }

    public func recall(_ text: String, catalog: AppCatalog) async -> ExecutionPlan? {
        let key = Self.key(for: text)
        guard !key.isEmpty, !Self.pointsAtConversation(key), let row = try? await store.recallPlan(phrase: key) else { return nil }
        guard let stored = try? JSONDecoder().decode(StoredPlan.self, from: Data(row.payload.utf8)),
              let plan = Self.decode(stored, text: text, catalog: catalog) else {
            try? await store.forgetPlan(phrase: key)        // an app was removed or the format changed
            return nil
        }
        return plan
    }

    /// What the person sees in the list of remembered plans.
    public struct Summary: Sendable, Equatable, Identifiable {
        public var phrase: String
        /// What the plan does, step by step, in the words the island showed while it ran.
        public var steps: [String]
        public var hits: Int
        public var updatedAt: Date
        public var pinned: Bool
        public var id: String { phrase }
    }

    /// Newest first. A row that cannot be read any more is shown without steps, so it can still be removed.
    public func list(limit: Int = 200) async -> [Summary] {
        guard let rows = try? await store.listPlans(limit: limit) else { return [] }
        return rows.map { row in
            let stored = try? JSONDecoder().decode(StoredPlan.self, from: Data(row.payload.utf8))
            return Summary(phrase: row.phrase, steps: stored?.steps.map(\.desc) ?? [], hits: row.hits, updatedAt: row.updatedAt, pinned: row.pinned)
        }
    }

    /// A pinned plan is not pushed out when the memory is full.
    public func setPinned(phrase: String, _ pinned: Bool) async { try? await store.setPlanPinned(phrase: phrase, pinned: pinned) }

    /// The plan answers to other words. They go through the same rules as a plan being remembered: at least two words,
    /// and nothing that points at the conversation («вставь его»). Returns the phrase now in use, nil when the words do not fit.
    public func rename(phrase old: String, to newText: String) async -> String? {
        let key = Self.key(for: newText)
        guard key.split(separator: " ").count >= 2, !Self.pointsAtConversation(key) else { return nil }
        guard (try? await store.renamePlan(from: old, to: key)) == true else { return nil }
        return key
    }

    /// Removes one plan by the phrase `list` gave.
    public func forget(phrase: String) async { try? await store.forgetPlan(phrase: phrase) }

    public func forget(_ text: String) async { try? await store.forgetPlan(phrase: Self.key(for: text)) }
    public func clear() async { try? await store.clearPlans() }
    public func count() async -> Int { (try? await store.planCount()) ?? 0 }
}
