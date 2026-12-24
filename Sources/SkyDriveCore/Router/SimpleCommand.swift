import Foundation

/// Shared switch: while a model is configured, the algorithm keeps only plain commands it explains fully.
/// Without a model everything the library matches still runs locally (there is nobody better to ask).
public final class RoutingPolicy: Sendable {
    private let flag: Guarded<Bool>
    public var simpleOnly: Bool {
        get { flag.withLock { $0 } }
        set { flag.withLock { $0 = newValue } }
    }
    public init(simpleOnly: Bool = false) { flag = Guarded(simpleOnly) }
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
    static let deicticOK: [String] = ["br.tab.", "win.", "media.", "clip.read", "clip.clear", "clip.open_url", "clip.search", "app.hide", "app.quit", "app.open", "keys.scroll", "vol.", "sys.",
                                       "power.", "info.", "time.", "timer.", "calc.", "bright.", "display.", "net.", "web.speedtest",
                                       "weather.get", "schedule.read", "fs.recent", "fs.latest",
                                       "keys.select", "keys.copy", "keys.paste", "keys.cut", "keys.undo", "keys.redo"]
    static let conversational = SafeRegex.make(pattern: #"^(?:я|мы|ты)\s+(?:же\s+)?(?:говорил|говорила|имел|имела|хотел|хотела|сказал|сказала|просил|просила)\b"#, options: .caseInsensitive)
    /// «впиши привет в Gemini», «напечатай в поле…»: typing with a named destination is a task, not «type into whatever has focus».
    static let typedTarget = SafeRegex.make(pattern: #"\s(?:в|во)\s+\S+"#, options: .caseInsensitive)
    static let instructionVerbs = [
        "добавь", "допиши", "впиши", "вставь", "напиши", "открой", "сделай", "переименуй",
        "положи", "перемести", "создай", "закрой", "удали", "включи", "найди", "отправь",
        "скопируй", "покажи", "поставь", "сохрани", "запусти", "нажми", "выбери", "кликни",
        "жми", "сгенерируй", "генерируй", "введи", "напечатай", "начни", "перейди", "загрузи",
        "выключи", "подтверди", "прокрути", "дождись", "подожди"
    ]

    /// «создай папку тест и добавь дату»: a second instruction swallowed into a name.
    static let swallowedInstruction = SafeRegex.make(
        // «выбери модель Helium и запусти генерацию»: a click name that swallowed the next step of the task.
        pattern: #"(?:\bи|,|\bпотом|\bзатем)\s+(?:потом\s+|затем\s+)?(?:\#(instructionVerbs.joined(separator: "|")))\b"#,
        options: .caseInsensitive)
    /// «найди в гугле <любой длинный запрос>»: the user named the search, so a long literal is still one plain command.
    static let explicitSearch = SafeRegex.make(
        pattern: #"\b(?:в\s+гугле|в\s+google|в\s+яндексе|загугли|в\s+интернете|на\s+ютубе|в\s+youtube|в\s+википедии)\b"#, options: .caseInsensitive)
    /// Text inside quotes is the user's literal words: «найди песню "объясни мне"» has no thinking verb.
    static let quoted = SafeRegex.make(pattern: #"«[^»]*»|"[^"]*"|“[^”]*”"#)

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
        guard case .openURL(let url, _) = step.action else { return args(step, ["q", "query"]) }
        guard var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return [] }
        parts.percentEncodedQuery = parts.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%20")
        return (parts.queryItems ?? []).compactMap { item in
            ["q", "query", "search_query", "text", "search"].contains(item.name.lowercased()) ? item.value : nil
        }
    }

    static func args(_ step: PlanStep, _ keys: Set<String>) -> [String] {
        guard case .op(let call) = step.action else { return [] }
        return call.args.compactMap { key, value in keys.contains(key) ? value : nil }
    }

    /// Each step, by its op or by its library command id (the route names the commands: «keys.select_all+keys.copy»).
    static func deicticHandled(ops: [String], route: String) -> Bool {
        let ok: (String) -> Bool = { name in deicticOK.contains { name.hasPrefix($0) } }
        let commands = route.split(separator: "+").map(String.init)
        return (!ops.isEmpty && ops.allSatisfy(ok)) || (!commands.isEmpty && commands.allSatisfy(ok))
    }

    public static func accepts(_ plan: ExecutionPlan, raw: String) -> Bool { rejection(plan, raw: raw) == nil }

    /// Ops that work locally as a fallback when no model is configured, but should go to the model when one is available
    /// so the model can reason over the screen / preferences / multi-step workspace state.
    static let deferToModelWhenAvailable: Set<String> = [
        "screen.ocr", "profile.wrap_up",
    ]

    /// nil ⇒ the plan stays local; otherwise why the phrase goes to the model (for the probe and the trace).
    public static func rejection(_ plan: ExecutionPlan, raw: String) -> String? {
        if alwaysLocal(plan) { return nil }
        let unquoted = quoted.stringByReplacingMatches(in: raw, range: NSRange(location: 0, length: (raw as NSString).length), withTemplate: " ")
        let all = words(raw)
        let content = all.filter { !fillers.contains($0) }
        let spoken = words(unquoted).filter { !fillers.contains($0) }
        let ns = raw as NSString
        let whole = NSRange(location: 0, length: ns.length)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if conversational.firstMatch(in: trimmed, range: NSRange(location: 0, length: (trimmed as NSString).length)) != nil { return "conversational" }
        // «…и сравни результаты», «…и объясни слова»: a part that needs thinking, wherever it stands.
        if spoken.contains(where: thinkingVerbs.contains) { return "thinking verb" }
        let intent = IntentClassifier.classify(raw)
        if IntentClassifier.mismatchesIntent(plan: plan, raw: raw, intent: intent) { return "intent mismatch (\(intent.rawValue))" }
        if plan.steps.contains(where: { if case .op(let c) = $0.action { return deferToModelWhenAvailable.contains(c.name) }; return false }) {
            return "needs model analysis"
        }
        let named = plan.steps.flatMap { args($0, ["name", "title"]) }
        if named.contains(where: { swallowedInstruction.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil }) {
            return "instruction in a name"
        }
        for step in plan.steps {
            guard case .openURL = step.action else { continue }
            let terms = freeText(step)
            if terms.count > 1 { return "ambiguous search URL" }
            if terms.contains(where: VideoSearch.isSentence) { return "instruction in a search URL" }
        }
        let searchByName = plan.steps.count == 1 && plan.routeName.hasPrefix("web.")
            && explicitSearch.firstMatch(in: raw, range: NSRange(location: 0, length: (raw as NSString).length)) != nil
        // A long sentence is a task, not a command, unless every part of it is a known step (a compound).
        if content.count > 14, !searchByName { return "long" }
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
        // A deictic word inside a folder or file name («папку Последний звонок») is part of the name, not a reference.
        // Only for something being created: in «найди файл за прошлый месяц» the word is a reference again.
        let created = plan.steps.filter { step in if case .op(let c) = step.action { return c.name.hasPrefix("fs.new") }; return false }
        let nameWords = Set(created.flatMap { args($0, ["name", "title"]) }.flatMap { words($0) })
        if content.contains(where: { deictic.contains($0) && !nameWords.contains($0) }), !deicticHandled(ops: ops, route: plan.routeName) { return "back-reference" }
        // An open slot that swallowed most of a longer phrase.
        let slotWords = searchByName ? 0 : plan.steps.flatMap(freeText).map { words($0).count }.max() ?? 0
        if slotWords >= 5 && content.count >= 9 { return "slot swallowed \(slotWords)/\(content.count)" }
        if slotWords >= 4 && content.count >= 7 && Double(slotWords) / Double(max(1, content.count)) > 0.55 { return "slot swallowed \(slotWords)/\(content.count)" }
        // «впиши тест в название папки»: where to type is part of the task; locally it would go wherever focus is.
        if ops.contains("keys.type"), typedTarget.firstMatch(in: raw, range: whole) != nil { return "typing target" }
        return nil
    }
}
