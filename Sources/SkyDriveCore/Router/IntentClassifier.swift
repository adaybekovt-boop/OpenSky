import Foundation

/// High-level goal of what the user expects from SKYNT: an immediate computer action, a factual answer,
/// advice/recommendation, continuation of the previous turn, or a multi-step task.
public enum UserIntent: String, Sendable, Equatable {
    /// Execute a clear, concrete action right now («сделай потише», «открой Telegram», «открой погоду», «загугли X»).
    case directAction
    /// Fetch / read facts and reply directly — never just dump a search tab («какая сегодня погода?», «что по планам?»).
    case answer
    /// Analyze context / live data and recommend or decide («мне брать зонт?», «на улице холодно?», «хочу что-нибудь посмотреть»).
    case advice
    /// Short elliptical continuation or correction referencing the prior turn («а завтра?», «а в Алматы?», «не, я про другое»).
    case followUp
    /// Compound or workspace-level task requiring planning/verification («давай поработаем», «я закончил на сегодня»).
    case multiStep

    /// True when the user expects a spoken/text answer after analysis rather than silent execution alone.
    public var expectsReply: Bool {
        switch self {
        case .answer, .advice, .followUp: return true
        case .directAction, .multiStep: return false
        }
    }

    /// Short English hint placed into the model's per-request `<context>` block (never in the cached system prompt).
    public var promptHint: String {
        switch self {
        case .directAction: return "direct_action"
        case .answer: return "answer_question (get the real facts with tools and reply directly; do not merely open a search page)"
        case .advice: return "give_advice (check relevant data/context, analyze it, and give a concise natural recommendation)"
        case .followUp: return "follow_up (continue or correct the recent conversation topic)"
        case .multiStep: return "multi_step (plan and complete every step, verify the outcome, then reply)"
        }
    }
}

/// Fast, pure local intent classifier (< 1 ms, zero network).
/// Separates "open X / do X" from "answer me / advise me / continue what we were talking about".
public enum IntentClassifier {
    /// Commands whose ONLY effect is opening a web search / external lookup page instead of answering directly.
    /// When the user asks a question or wants advice without explicitly asking to open/google, these must NOT hijack it.
    static let browserLookupRoutes: Set<String> = [
        "web.google", "web.search_any", "web.translate", "web.weather_open",
        "web.weather", "web.weather_here", "info.activity_monitor",
    ]

    /// Explicit verbs meaning "open the page / search in browser / launch the monitor", i.e. a true `.directAction`.
    private static let explicitOpenOrSearch = SafeRegex.make(
        pattern: #"(?:^|\s)(?:открой|открыть|запусти|запустить|загугли|погугли|гугли|гуглани|в\s+гугле|в\s+google|в\s+яндексе|в\s+интернете|на\s+ютубе|в\s+youtube|в\s+википедии|open|launch|google|search\s+google|мониторинг\s+системы|диспетчер\s+задач)\b"#,
        options: .caseInsensitive
    )

    /// Advice / decision / recommendation patterns in everyday Russian & English.
    private static let advicePattern = SafeRegex.make(
        pattern: #"(?:^|\s)(?:мне\s+(?:брать|взять|надеть|одеть|одеться|нужен|нужна|нужно|стоит|холодно|жарко)|стоит\s+ли|брать\s+ли|нужен\s+ли\s+зонт|нужна\s+ли\s+куртк|как\s+одеться|что\s+(?:надеть|одеть|посмотреть|почитать|послушать|поиграть|поесть)|хочу\s+что[- ]?нибудь|что[- ]?нибудь\s+(?:посмотреть|почитать|послушать|интересн)|посоветуй|порекомендуй|подбери|как\s+думаешь|что\s+лучше|что[- ]?то\s+(?:мак|комп|ноут|система|вс[её])\s+(?:тормоз|лага|туп|греет)|почему\s+(?:тормоз|лага|туп|греет|шумит|не\s+работает)|мне\s+через\s+\S+\s+(?:выходить|уходить|ехать|идти)|should\s+i\s+(?:take|bring|wear)|do\s+i\s+need\s+(?:an?\s+)?(?:umbrella|jacket|coat)|what\s+should\s+i)\b"#,
        options: .caseInsensitive
    )

    /// Factual/live question patterns expecting a real answer rather than an open browser tab.
    private static let questionPattern = SafeRegex.make(
        pattern: #"(?:^(?:какая|какой|какое|какие|сколько|когда|где|что\s+(?:тут|здесь|там|у\s+меня|за|такое|значит|означает|я\s+пропустил|по\s+планам|с\s+погодой|на\s+улице|происходит)|кто\s+так|будет\s+ли|идет\s+ли|идёт\s+ли|есть\s+ли|холодно\s+ли|тепло\s+ли|жарко\s+ли|на\s+улице\s+(?:холодно|тепло|жарко|дождь|снег|ветер|мороз|сыро)|вечером\s+(?:дождь|снег|холодно|тепло)|завтра\s+(?:дождь|снег|холодно|тепло)|можешь\s+(?:глянуть|посмотреть|объяснить|сказать|подсказать)|what(?:'s|s|\s+is|\s+are|\s+did)\b|how\s+(?:cold|hot|warm|much\s+free\s+time)|will\s+it\b|is\s+it\b)|\?\s*$)"#,
        options: .caseInsensitive
    )

    /// Short elliptical continuations and conversational corrections that depend on recent context.
    private static let followUpPattern = SafeRegex.make(
        pattern: #"^(?:(?:а|и|но|ну)\s+(?:завтра|послезавтра|сегодня|вечером|утром|ночью|дн[её]м|на\s+неделю|на\s+выходных|в\s+[а-яёa-z][а-яёa-z\- ]{1,30}|дождь|снег|зонт|холодно|ветер|переведи|перевести|объясни|поподробнее|подробнее|ещ[её]|свободное\s+время|где\s+(?:мой|моя|мо[её]|тот|та)\s+\S+)|тогда\s+|не[т]?,?\s+я\s+(?:про\s+другое|не\s+про\s+то|имел|имела|хотел|хотела)|мне\s+это\s+(?:больше\s+)?не\s+нужно|сделай\s+как\s+вчера|как\s+вчера|верни\s+как\s+было|what\s+about\s+|and\s+tomorrow|and\s+in\s+|never\s*mind,?\s+i\s+meant)\b"#,
        options: .caseInsensitive
    )

    /// Everyday workspace/session goals that naturally span multiple actions or contextual reasoning.
    private static let workspaceGoalPattern = SafeRegex.make(
        pattern: #"^(?:давай\s+поработаем|пора\s+(?:работать|поработать)|за\s+работу|начинаем\s+работу|я\s+закончил(?:а)?\s+(?:на\s+сегодня|работу|работать)|вс[её]\s+на\s+сегодня|заканчиваю\s+(?:работу|на\s+сегодня)|let'?s\s+work|i'?m\s+done\s+for\s+today)\b"#,
        options: .caseInsensitive
    )

    /// Descriptive / temporal file references that must NOT be treated as literal file names.
    /// «Найди тот документ, который я вчера делал», «А где мой файл?», «файл за прошлую неделю».
    private static let descriptiveFilePattern = SafeRegex.make(
        pattern: #"(?:(?:тот|та|то|этот|эта|мой|моя|недавний|недавнюю|вчерашний|сегодняшний)\s+(?:файл|документ|презентаци|таблиц|pdf|пдф)|(?:файл|документ|презентаци|таблиц)\S*\s*,?\s*(?:который|которую|которое|что\s+я|за\s+(?:вчера|сегодня|прошл|эту\s+недел))|(?:вчера|недавно|сегодня)\s+(?:делал|редактировал|писал|открывал|сохранял|создавал)|^а?\s*где\s+(?:мой|моя)\s+(?:файл|документ)\s*\??$)"#,
        options: .caseInsensitive
    )

    /// Classifies the user's phrase given whether there is active recent conversation context.
    public static func classify(_ raw: String, hasRecentContext: Bool = false) -> UserIntent {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return .directAction }
        let t = trimmed.lowercased().replacingOccurrences(of: "ё", with: "е")
        let range = NSRange(location: 0, length: (t as NSString).length)

        // 1. Short elliptical follow-ups & conversational corrections.
        if followUpPattern.firstMatch(in: t, range: range) != nil {
            return .followUp
        }
        if hasRecentContext, isShortElliptical(t) {
            return .followUp
        }

        // 2. Explicit workspace/multi-step goals.
        if workspaceGoalPattern.firstMatch(in: t, range: range) != nil || ModelPrompt.isMultiStep(trimmed) {
            return .multiStep
        }

        // 3. Advice / judgement / recommendation requests.
        if JudgementGate.needsJudgement(trimmed) || advicePattern.firstMatch(in: t, range: range) != nil {
            return .advice
        }

        // 4. Explicit open/search actions stay `.directAction` even if phrased politely («открой погоду?»).
        let explicitAction = explicitOpenOrSearch.firstMatch(in: t, range: range) != nil
        if explicitAction && !t.contains("что-нибудь") && !t.contains("что нибудь") {
            return .directAction
        }

        // 5. Factual / live / screen questions.
        if questionPattern.firstMatch(in: t, range: range) != nil {
            return .answer
        }

        return .directAction
    }

    /// Very short elliptical fragments («завтра?», «а вечером?», «в москве?», «переведи это») when context exists.
    static func isShortElliptical(_ lowercasedNoYo: String) -> Bool {
        let cleaned = lowercasedNoYo.trimmingCharacters(in: CharacterSet(charactersIn: " .,!?…"))
        let words = cleaned.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        guard !words.isEmpty, words.count <= 4 else { return false }
        let starters: Set<String> = ["а", "тогда", "завтра", "послезавтра", "вечером", "утром", "ночью", "поподробнее", "подробнее"]
        if let first = words.first, starters.contains(first), words.count <= 3 { return true }
        if cleaned == "переведи это" || cleaned == "объясни это" || cleaned == "покажи подробнее" { return true }
        return false
    }

    /// True when the phrase describes a file by time/context («тот документ, который я вчера делал», «а где мой файл?»)
    /// rather than naming an exact file literal.
    public static func isDescriptiveFileQuery(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "ё", with: "е")
        return descriptiveFilePattern.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil
    }

    /// True when the phrase explicitly asks to open a page, search in Google/browser, or launch an app
    /// (as opposed to asking a question or wanting an answer/analysis).
    public static func isExplicitOpenOrSearch(_ raw: String) -> Bool {
        let t = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "ё", with: "е")
        return explicitOpenOrSearch.firstMatch(in: t, range: NSRange(location: 0, length: (t as NSString).length)) != nil
    }

    /// True when a matched local plan would merely dump the user into a browser search or monitor app
    /// even though their actual intent was to receive an answer, advice, or analysis.
    public static func mismatchesIntent(plan: ExecutionPlan, raw: String, intent: UserIntent) -> Bool {
        if SimpleCommand.alwaysLocal(plan) { return false }
        // Native live-answer ops ALWAYS satisfy `.answer` / `.advice` directly — never reject them!
        let nativeLiveOps: Set<String> = [
            "weather.get", "schedule.read", "sys.diagnose", "sys.notifications",
            "info.get", "time.in_city", "calc.eval", "convert.unit", "timer.status",
            "vol.get", "bright.get", "appearance.get", "wifi.status", "media.now_playing",
            "clip.read", "app.list_running", "app.frontmost", "fs.recent",
        ]
        if !plan.steps.isEmpty, plan.steps.allSatisfy({ step in
            if case .op(let c) = step.action { return nativeLiveOps.contains(c.name) }
            return false
        }) {
            return false
        }
        // Descriptive file requests must never be hijacked by literal `fs.open_named` / `fs.reveal_named`.
        if isDescriptiveFileQuery(raw),
           plan.steps.contains(where: { if case .op(let c) = $0.action { return c.name == "fs.open_named" || c.name == "fs.reveal_named" }; return false }) {
            return true
        }
        // Browser-lookup plans (Google Search, Translate URL, Activity Monitor launch) do NOT fulfill questions/advice
        // unless the user explicitly asked to open/google them.
        if (intent == .answer || intent == .advice),
           browserLookupRoutes.contains(plan.routeName),
           !isExplicitOpenOrSearch(raw) {
            return true
        }
        return false
    }
}
