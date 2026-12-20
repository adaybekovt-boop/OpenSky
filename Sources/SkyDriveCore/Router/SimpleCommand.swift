import Foundation

/// Shared switch: while a model is configured, the algorithm keeps only plain commands it explains fully.
/// Without a model everything the library matches still runs locally (there is nobody better to ask).
public final class RoutingPolicy: @unchecked Sendable {
    private let lock = NSLock()
    private var _simpleOnly = false
    public var simpleOnly: Bool {
        get { lock.withLock { _simpleOnly } }
        set { lock.withLock { _simpleOnly = newValue } }
    }
    public init(simpleOnly: Bool = false) { _simpleOnly = simpleOnly }
}

/// Does a local plan explain the whole phrase, or did an open slot swallow a sentence it does not understand?
/// «…спокойная приятная песня, Gemini уже открыт…» matched «песню {q}»; «сравни эти две вкладки» matched «вкладка 2».
public enum SimpleCommand {
    /// Routes that always stay local: control of the agent, safety refusals, the strict app dialogue.
    static func alwaysLocal(_ plan: ExecutionPlan) -> Bool {
        plan.declaredRisk == .forbidden || plan.routeName.hasPrefix("agent.") || plan.routeName.hasPrefix("dialogue.")
            || plan.routeName.hasPrefix("safety") || plan.steps.contains { if case .blockedAction = $0.action { return true }; return false }
    }

    static let fillers: Set<String> = ["пожалуйста", "ну", "вот", "так", "слушай", "давай", "короче", "типа", "хорошо", "ладно",
                                        "окей", "ok", "please", "а", "и", "мне", "ка", "просто", "теперь", "тогда", "привет"]
    /// Words that point back to something said or shown before. Local commands that act on «this tab / this window» are fine.
    static let deictic: Set<String> = ["этот", "эта", "это", "эти", "эту", "этого", "этой", "этих", "этим", "тот", "ту", "того",
                                        "там", "туда", "его", "её", "ее", "их", "предыдущий", "предыдущую", "прошлый", "прошлую", "последний", "последнюю"]
    static let deicticOK: [String] = ["br.tab.", "win.", "media.", "clip.", "app.hide", "app.quit", "app.open", "keys.scroll", "vol.", "sys.",
                                       "power.", "info.", "time.", "timer.", "calc.", "bright.", "display.", "net.", "web.speedtest",
                                       "keys.select", "keys.copy", "keys.paste", "keys.cut", "keys.undo", "keys.redo"]
    static let conversational = try! NSRegularExpression(pattern: #"^(?:я|мы|ты)\s+(?:же\s+)?(?:говорил|говорила|имел|имела|хотел|хотела|сказал|сказала|просил|просила)\b"#, options: .caseInsensitive)
    static let typedTarget = try! NSRegularExpression(pattern: #"\b(?:в|во)\s+(?:название|имя|поле|строку|строке|папку|файл|заметку|чат|окно|документ|сообщение|запрос)\b"#, options: .caseInsensitive)

    /// Verbs that ask to think, not to press: no library command means them, whatever else the phrase contains.
    static let thinkingVerbs: Set<String> = ["сравни", "сравнить", "объясни", "объяснить", "проанализируй", "придумай", "сочини",
                                              "перескажи", "суммируй", "подытожь", "опиши", "оцени", "исправь", "улучши",
                                              "compare", "explain", "summarize", "analyze", "write", "compose"]

    static func words(_ s: String) -> [String] {
        s.lowercased().replacingOccurrences(of: "ё", with: "е")
            .components(separatedBy: CharacterSet.letters.union(.decimalDigits).union(CharacterSet(charactersIn: "-")).inverted)
            .filter { !$0.isEmpty }
    }

    /// A search query a step carries. Text that is the content of a note, a reminder or typing is meant to be long.
    static func freeText(_ step: PlanStep) -> [String] {
        guard case .op(let call) = step.action else { return [] }
        return call.args.compactMap { key, value in ["q", "query"].contains(key) ? value : nil }
    }

    /// Each step, by its op or by its library command id (the route names the commands: «keys.select_all+keys.copy»).
    static func deicticHandled(ops: [String], route: String) -> Bool {
        let ok: (String) -> Bool = { name in deicticOK.contains { name.hasPrefix($0) } }
        let commands = route.split(separator: "+").map(String.init)
        return (!ops.isEmpty && ops.allSatisfy(ok)) || (!commands.isEmpty && commands.allSatisfy(ok))
    }

    public static func accepts(_ plan: ExecutionPlan, raw: String) -> Bool { rejection(plan, raw: raw) == nil }

    /// nil ⇒ the plan stays local; otherwise why the phrase goes to the model (for the probe and the trace).
    public static func rejection(_ plan: ExecutionPlan, raw: String) -> String? {
        if alwaysLocal(plan) { return nil }
        let all = words(raw)
        let content = all.filter { !fillers.contains($0) }
        let ns = raw as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if conversational.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) != nil { return "conversational" }
        if let verb = content.first, thinkingVerbs.contains(verb) { return "thinking verb" }
        // A long sentence is a task, not a command, unless every part of it is a known step (a compound).
        if content.count > 14 { return "long" }
        let ops = plan.steps.compactMap { step -> String? in
            switch step.action {
            case .op(let c): return c.name
            case .openApp: return "app.open"
            case .hideApp: return "app.hide"
            case .openURL: return "url.open"
            default: return nil
            }
        }
        // «эти две вкладки», «вставь этот промпт»: a back-reference the matched command does not handle.
        if content.contains(where: deictic.contains), !deicticHandled(ops: ops, route: plan.routeName) { return "back-reference" }
        // An open slot that swallowed most of a longer phrase.
        let slotWords = plan.steps.flatMap(freeText).map { words($0).count }.max() ?? 0
        if slotWords >= 5 && content.count >= 9 { return "slot swallowed \(slotWords)/\(content.count)" }
        if slotWords >= 4 && content.count >= 7 && Double(slotWords) / Double(max(1, content.count)) > 0.55 { return "slot swallowed \(slotWords)/\(content.count)" }
        // «впиши тест в название папки»: where to type is part of the task; locally it would go wherever focus is.
        if ops.contains("keys.type"), typedTarget.firstMatch(in: raw, range: whole) != nil { return "typing target" }
        return nil
    }
}
