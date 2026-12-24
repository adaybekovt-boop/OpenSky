import Foundation

public struct CommandRouter: Sendable {
    public let catalog: AppCatalog
    let localDialogue: LocalAppDialogue
    public let confidenceThreshold: Double
    /// Data-driven command library (Commands/*.json). When nil only the legacy hard-coded matchers run.
    public let library: CommandLibrary?

    /// While a model is configured, only plain commands stay local (see SimpleCommand).
    public let policy: RoutingPolicy

    public init(catalog: AppCatalog, confidenceThreshold: Double = 0.72, library: CommandLibrary? = nil, policy: RoutingPolicy = RoutingPolicy()) {
        self.policy = policy
        self.catalog = catalog
        self.localDialogue = LocalAppDialogue(catalog)
        self.confidenceThreshold = confidenceThreshold
        self.library = library
    }

    private enum SafetyPhase { case forbidden, confirm }

    /// Library lookup: returns a plan only when the match is confident.
    public func libraryMatch(_ text: String) -> LibraryMatch? {
        guard let lib = library, let m = lib.match(text, catalog: catalog), m.score >= CommandLibrary.confidentScore else { return nil }
        return m
    }

    public func route(_ rawInput: String) -> ExecutionPlan? {
        if let page = PageTranslation.plan(rawInput) { return page }
        if library != nil {
            if !policy.simpleOnly, let scene = SceneRequest.parse(rawInput) { return scene.plan(rawInput, hasModel: false) }
            let clean = EverydaySpeech.clean(rawInput)
            if EverydaySpeech.explanationOnly(rawInput) && !SpokenReminder.isRecall(clean) {
                return policy.simpleOnly ? nil : EverydaySpeech.say(rawInput, "Для объяснения подключи модель в настройках. Ничего не меняю.")
            }
            if SpokenReminder.isRecall(clean) {
                return policy.simpleOnly ? nil : EverydaySpeech.say(rawInput, "Не нашёл ответа в текущем разговоре.")
            }
            if !EverydaySpeech.nonAction(clean), let message = TelegramIntent.parse(rawInput, catalog: catalog) {
                return message.plan(rawInput)
            }
            if !EverydaySpeech.nonAction(clean) {
                switch VideoSearch.match(rawInput, catalog: catalog) {
                case .request(let request):
                    if let forbidden = matchSafetyIntent(raw: rawInput, normalized: FuzzyMatcher.normalize(rawInput), phase: .forbidden) {
                        return forbidden
                    }
                    return request.plan(rawInput)
                case .unclear: return nil
                case .other: break
                }
            }
            if let direct = EverydaySpeech.direct(rawInput, tables: library?.tables ?? .empty) { return direct }
        }
        if let plan = localDialoguePlan(rawInput) { return plan }
        if library != nil {
            let canonical: String?
            switch EverydaySpeech.clean(rawInput) {
            case "новую вкладку","еще вкладку","новый таб": canonical = "открой новую вкладку"
            case let phrase where phrase.wholeMatch(of: /открой последн[еиюяуй]{2,4} (?:файл )?из загрузок/) != nil:
                canonical = "открой последнюю загрузку"
            default: canonical = nil
            }
            if let canonical, let p = originalRoute(canonical), p.steps.count == 1 {
                return ExecutionPlan(inputText: rawInput, routeName: p.routeName, confidence: p.confidence, steps: p.steps,
                                     commandID: p.commandID, say: p.say, declaredRisk: p.declaredRisk)
            }
        }
        guard let plan = originalRoute(rawInput) else { return nil }
        // A fuzzy calendar or focus-mode template must never turn a question into a write.
        if plan.steps.contains(where: { step in
            if case .op(let op) = step.action { return ["calendar.new_event","dnd.set","reminders.add"].contains(op.name) }
            return false
        }), EverydaySpeech.clean(rawInput).firstMatch(of: /^(?:а |ну |скажи |подскажи )*(?:какие|что|какая|когда|где|зачем|почему|сколько|есть ли|будет ли|кто)\s/) != nil {
            return nil
        }
        if policy.simpleOnly, !SimpleCommand.accepts(plan, raw: rawInput) { return nil }
        if plan.steps.count == 1, case .op(var op) = plan.steps[0].action, op.name == "fs.recent",
           EverydaySpeech.clean(rawInput).contains("вчера") {
            op.args["recent_days"] = "1"
            op.args["period"] = "yesterday"
            return EverydaySpeech.plan(rawInput, plan.routeName, op, "Вчерашние документы")
        }
        if plan.steps.count == 1, case .op(var op) = plan.steps[0].action,
           ["weather.get","schedule.read"].contains(op.name) {
            let original = op
            let words = EverydaySpeech.clean(rawInput).components(separatedBy: " ")
            let days = Set(words.compactMap { EverydaySpeech.days[$0] })
            let parts = Set(words.compactMap { EverydaySpeech.parts[$0] })
            if days.count > 1 || parts.count > 1 { return nil }
            if let day = days.first { op.args["day"] = day }
            if op.name == "weather.get" {
                if let part = parts.first { op.args["part"] = part }
                else if let day = days.first, day != "today", op["part"] == "now" { op.args["part"] = "all" }
            }
            if op != original {
                return EverydaySpeech.plan(rawInput, plan.routeName, op, plan.steps[0].description)
            }
        }
        return plan
    }

    /// New speech forms reuse the canonical, risk-checked route. Validate its exact action and target;
    /// never guess an app from an imperfect match or execute a partially understood pair of steps.
    public func localDialoguePlan(_ raw: String) -> ExecutionPlan? {
        guard let decision = localDialogue.decision(raw) else { return nil }
        if let forbidden = matchSafetyIntent(raw: raw, normalized: FuzzyMatcher.normalize(raw), phase: .forbidden) {
            return forbidden
        }
        func reply(_ kind: String, _ text: String) -> ExecutionPlan {
            ExecutionPlan(inputText: raw, routeName: "dialogue." + kind, confidence: 1,
                          steps: [PlanStep(id: "reply", action: .op(OpCall("say", ["text": text])), description: text)])
        }
        switch decision {
        case let .reply(kind, text): return reply(kind, text)
        case .apps(let requests):
            var steps: [PlanStep] = []
            var risk: RiskClass?
            var confidence = 1.0
            for (i, request) in requests.enumerated() {
                let (verb, app) = request
                let expected: StepAction = verb == .open ? .openApp(app) : .hideApp(app)
                let canonical = (verb == .open ? "открой " : "спрячь ") + app.englishName
                guard let plan = originalRoute(canonical), plan.steps.count == 1, let step = plan.steps.first,
                      step.action == expected, plan.routeName == verb.rawValue else {
                    return reply("target", "Не удалось однозначно выбрать приложение. Укажи его полное название.")
                }
                if plan.declaredRisk == .forbidden { risk = .forbidden }
                else if plan.declaredRisk == .requiresConfirmation, risk != .forbidden { risk = .requiresConfirmation }
                confidence = min(confidence, plan.confidence)
                steps.append(PlanStep(id: "app\(i)", action: step.action, dependsOn: i == 0 ? [] : ["app\(i-1)"], description: step.description))
            }
            return ExecutionPlan(inputText: raw, routeName: "dialogue." + requests.map { $0.0.rawValue }.joined(separator: "+"),
                                 confidence: confidence, steps: steps, declaredRisk: risk)
        }
    }

    private func originalRoute(_ rawInput: String) -> ExecutionPlan? {
        let initialTrimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !initialTrimmed.isEmpty else { return nil }

        // Resolve spoken/typed self-corrections first ("открой Brave… нет, Safari" -> "открой Safari")
        let effectiveRaw: String
        switch SpeechTextProcessor.resolveSelfCorrection(initialTrimmed) {
        case .unchanged(let text):
            effectiveRaw = text
        case .corrected(_, let resolvedText, _):
            effectiveRaw = resolvedText
        case .aborted:
            return nil
        }

        // Strip trailing sentence punctuation emitted by ASR (e.g. "Открой Brave." -> "Открой Brave"),
        // while keeping internal dots like "apple.com".
        let trimmed = SpeechTextProcessor.normalizeASRPhonetics(effectiveRaw)
            .trimmingCharacters(in: CharacterSet(charactersIn: " .,!?…;:"))
        guard !trimmed.isEmpty else { return nil }
        let normalized = FuzzyMatcher.normalize(trimmed)

        // 0. Safety guardrails before anything else: forbidden intents never reach the library.
        if let safetyPlan = matchSafetyIntent(raw: trimmed, normalized: normalized, phase: .forbidden) {
            return safetyPlan
        }

        // A result ordinal depends on what the search actually returned. A split library
        // command would borrow the search verb and submit «включи второй» as another query.
        if PlaybackIntent.selection(trimmed) != nil { return nil }

        // 0b. The command library (data): known commands become a plan without any model call.
        if let lib = library {
            let whole = lib.match(trimmed, catalog: catalog)
            // Two commands in one phrase: try its parts, and take them when the whole phrase is not a clean single command:
            // nothing matched, or it swallowed the second command into its own free text.
            if let parts = lib.matchSequence(trimmed, catalog: catalog), parts.allSatisfy({ !vetoed($0, normalized: normalized) }) {
                var preferParts = whole.map { $0.score < CommandLibrary.confidentScore } ?? true
                if let w = whole, !preferParts {
                    let sameAsWhole = parts.contains { $0.command.id == w.command.id }
                    let allSame = parts.allSatisfy { $0.command.id == parts[0].command.id }
                    preferParts = (sameAsWhole && !allSame && (w.score < 0.97 || CommandLibrary.eatsClause(w))) || (!sameAsWhole && CommandLibrary.eatsClause(w))
                }
                if preferParts { return lib.plan(forSequence: parts, inputText: rawInput, catalog: catalog) }
            }
            if let m = whole, m.score >= CommandLibrary.confidentScore {
                if vetoed(m, normalized: normalized) { return nil }   // not sure enough: leave it to the model
                return lib.plan(for: m, inputText: rawInput, catalog: catalog)
            }
        }

        // 0c. Risky intents the library does not know how to carry out stay confirmation-only.
        if let safetyPlan = matchSafetyIntent(raw: trimmed, normalized: normalized, phase: .confirm) {
            return safetyPlan
        }

        // 1. Accessibility click by @ref ("нажми @2", "кликни @12", "@2")
        if let refPlan = matchClickRef(raw: trimmed, normalized: normalized) {
            return refPlan
        }

        // 2. Window snapshot ("снимок окна", "покажи элементы окна")
        if let snapPlan = matchSnapshot(raw: trimmed, normalized: normalized) {
            return snapPlan
        }

        // 3. Accessibility click by name ("нажми кнопку Поиск", "кликни «Отправить»")
        if let clickNamePlan = matchClickByName(raw: trimmed, normalized: normalized) {
            return clickNamePlan
        }

        // 4. Browser + Site + Search query in ONE URL open
        //    e.g. "открой в Brave YouTube и найди ролик про Unreal Engine"
        if let browserSearchPlan = matchBrowserSiteSearch(raw: trimmed, normalized: normalized) {
            return browserSearchPlan
        }

        // 5. Direct site search without explicit browser
        //    e.g. "найди на YouTube SwiftUI", "поищи в гугле Apple Silicon", "найди на карте Алматы"
        if let siteSearchPlan = matchDirectSiteSearch(raw: trimmed, normalized: normalized) {
            return siteSearchPlan
        }

        // 6. Open folder / Finder scripting commands (Tier 2)
        if let scriptPlan = matchScriptCommand(raw: trimmed, normalized: normalized) {
            return scriptPlan
        }

        // 7. System Settings deep links & mailto (Tier 1)
        if let settingsPlan = matchSystemDeepLink(raw: trimmed, normalized: normalized) {
            return settingsPlan
        }

        // 8. Open URL or known site in specific browser or default browser (Tier 1)
        if let urlPlan = matchOpenURLOrSite(raw: trimmed, normalized: normalized) {
            return urlPlan
        }

        // 9. Hide app (Tier 1)
        if let hidePlan = matchHideApp(raw: trimmed, normalized: normalized) {
            return hidePlan
        }

        // 10. Open / switch to application(s), including parallel "открой A и B" (Tier 1)
        if let appPlan = matchOpenApp(raw: trimmed, normalized: normalized) {
            return appPlan
        }

        return nil
    }

    // MARK: - When a confident match is still not safe to run

    private static let messengers = ["телеграм", "telegram", "слак", "slack", "вотсап", "whatsapp", "вацап", "дискорд", "discord", "вайбер", "viber", "сигнал", "signal", "инстаграм", "instagram", "фейсбук", "facebook"]
    private static let chatApps = [
        "gpt", "гпт", "джипити", "жпт", "жпти", "джпт", "чатгпт", "chatgpt", "codex", "кодекс", "gemini", "джемини", "джемина", "джемены",
        "claude", "клод", "perplexity", "перплексити", "copilot", "копилот", "deepseek", "дипсик", "grok", "грок", "алиса", "гигачат",
    ]
    private static let notAPerson: Set<String> = [
        "чат", "чату", "чата", "чате", "ещё", "еще", "ему", "ей", "им", "тут", "там", "туда", "сюда", "это", "этот", "привет", "новый", "новое",
        // «отправь ещё раз», «отправь это снова»
        "снова", "опять", "повторно", "заново", "раз", "эту", "его", "ее", "её", "их",
        "сейчас", "потом", "все", "всё", "запрос", "промпт", "промт", "текст", "сообщение", "ответ", "трек", "again", "it", "this",
    ]
    private static let messagesWords = ["сообщени", "смс", "sms", "imessage", "имесседж", "айметсадж", "аймесседж", "месседж", "message", "эсэмэс"]
    private static let hedges: Set<String> = [
        "если", "только", "пока", "когда", "чтобы", "кроме", "сначала", "вместо", "лучше", "возможно", "или", "не", "нет", "ни", "без",
        "никогда", "оставь", "боюсь", "вдруг", "наверное", "может",
    ]
    private static let notAMessage: Set<String> = [
        "только", "если", "когда", "пока", "чтобы", "лучше", "сначала",
    ]
    private static let riskyIDs: Set<String> = [
        "msg.send", "mail.to", "app.quit", "app.force_quit", "fs.trash_named", "fs.trash_selected", "ui.click_name", "keys.type",
        "win.close", "win.close_all", "wifi.off", "br.tab.close", "br.tabs.close_all", "br.tabs.close_others", "br.tabs.close_word", "br.tabs.close_site",
    ]

    private static let namedTargetIDs: Set<String> = ["ui.click_name", "fs.trash_named", "br.tabs.close_word", "br.tabs.close_site"]

    /// The literal words of a pattern source: «(закрой|оставь) [все ]вкладки (кроме|только) {text}» → закрой, оставь, все, …
    static func patternWords(_ source: String) -> Set<String> {
        Set(source.split(whereSeparator: { "()[]|{} ".contains($0) }).map { RuMorph.normalizeWord(String($0)) })
    }

    /// A confident match that must not run as understood: another channel, a condition, a schedule, a browser the op cannot drive.
    /// These go to the model instead, which can ask.
    private func vetoed(_ m: LibraryMatch, normalized: String) -> Bool {
        let id = m.command.id
        let isSend = id == "msg.send" || id == "mail.to"
        // «напиши диме в телеграм…»: the command sends iMessage / mail, not Slack or Telegram.
        if isSend, Self.messengers.contains(where: { normalized.contains($0) }) { return true }
        // «отправь в чат gpt привет», «открой новый чат в ChatGPT»: an AI chat app, not iMessage. The model does it on screen.
        if id.hasPrefix("msg."), Self.chatApps.contains(where: { normalized.contains($0) }) { return true }
        // «отправь чату …», «напиши еще …»: the person slot caught a word, not a name.
        if isSend, let to = m.bindings["to"]?.raw, RuMorph.tokenize(to).contains(where: { Self.notAPerson.contains($0.norm) }) { return true }
        // «новый чат» alone is a new chat in whatever app is open; Messages only when it is named.
        if id == "msg.new", !Self.messagesWords.contains(where: { normalized.contains($0) }) { return true }
        // «отправь письмо клиенту только завтра утром»: the text slot holds a schedule or a condition, not the message.
        if isSend, let text = m.bindings["text"]?.raw, let first = RuMorph.tokenize(text).first, Self.notAMessage.contains(first.norm) { return true }
        // Conditions and doubts around a command that cannot be undone («если…», «только…», «я боюсь что… нет»).
        let risky = Self.riskyIDs.contains(id) || id.hasPrefix("power.") || m.command.risk == "confirm"
        if risky {
            var outside = RuMorph.tokenize(normalized).map(\.norm)
            for b in m.bindings.values {
                for t in RuMorph.tokenize(b.raw).map(\.norm) { if let i = outside.firstIndex(of: t) { outside.remove(at: i) } }
            }
            // «закрой все вкладки кроме этой»: «кроме» is part of the command's own wording, not a doubt.
            let own = Self.patternWords(m.pattern)
            if outside.contains(where: { Self.hedges.contains($0) && !own.contains($0) }) { return true }
        }
        // The thing named in a name slot is a name, not a condition: «нажми оплатить заказ только если сумма меньше…».
        if Self.namedTargetIDs.contains(id) {
            let own = Self.patternWords(m.pattern)
            for b in m.bindings.values where RuMorph.tokenize(b.raw).contains(where: { Self.hedges.contains($0.norm) && !own.contains($0.norm) }) { return true }
        }
        // Tab commands drive the Chromium browsers and Safari (it has its own backend); Firefox has none.
        if m.command.steps.contains(where: { $0.op.hasPrefix("br.") }),
           ["firefox", "файрфокс", "фаерфокс"].contains(where: { normalized.contains($0) }) { return true }
        // Descriptive/temporal file requests («найди тот документ, который я вчера делал», «а где мой файл?»)
        // must not look for a file literally named «который я вчера делал».
        if (id == "fs.open_named_file" || id == "fs.reveal_named" || id == "fs.open_named_folder"),
           IntentClassifier.isDescriptiveFileQuery(normalized) { return true }
        // «Мне это больше не нужно» refers to an object on screen/in context, not aborting the voice agent.
        if id == "agent.stop",
           ["больше не нужн", "уже не нужн", "больше не надо", "мне это не нужн", "это больше не нужн"].contains(where: { normalized.contains($0) }) {
            return true
        }
        return false
    }

    // MARK: - Safety intents

    private func matchSafetyIntent(raw: String, normalized: String, phase: SafetyPhase) -> ExecutionPlan? {
        let forbiddenMarkers = [
            "безвозвратно удал", "очисти корзин", "удали навсегда", "введи парол",
            "введи номер карт", "rm -rf", "форматируй диск",
        ]
        // Typing or sending a secret: «впиши номер карты», «напечатай мой пароль», «отправь пароль маме».
        let secretIntent = normalized.range(
            of: #"(напечата|впиш|впис|введи|ввест|вставь|набери|вбей|отправ|пошли|напиш).{0,50}(парол|пин ?код|cvv|cvc|номер[а-я]* карт|данн[а-я]* карт|реквизит)"#,
            options: .regularExpression) != nil
        if phase == .forbidden, secretIntent || forbiddenMarkers.contains(where: { normalized.contains($0) }) {
            return ExecutionPlan(
                inputText: raw,
                routeName: "safety.forbidden",
                confidence: 1.0,
                steps: [PlanStep(
                    id: "block",
                    action: .blockedAction(reason: "Запрещённое действие по таблице рисков (пароли / безвозвратное удаление)"),
                    description: "Блокировка опасного действия"
                )]
            )
        }

        let confirmMarkers = [
            "отправь письм", "отправь сообщен", "оплати ", "переведи деньг",
        ]
        if phase == .confirm, confirmMarkers.contains(where: { normalized.contains($0) }) {
            return ExecutionPlan(
                inputText: raw,
                routeName: "safety.requires_confirmation",
                confidence: 1.0,
                steps: [PlanStep(
                    id: "confirm",
                    action: .confirmableAction(summary: raw),
                    description: "Требуется подтверждение «да»"
                )]
            )
        }
        return nil
    }

    // MARK: - Accessibility routes (Tier 3)

    private func matchClickRef(raw: String, normalized: String) -> ExecutionPlan? {
        let patterns = [
            #"^(?:нажми|кликни|нажать|кликнуть|выбери|активируй|click|press)\s+(?:на\s+)?@(\d+)$"#,
            #"^@(\d+)$"#,
        ]
        for pattern in patterns {
            if let caps = regexCaptures(pattern, in: normalized), let num = Int(caps[1]), num > 0 {
                return ExecutionPlan(
                    inputText: raw,
                    routeName: "ax.click_ref",
                    confidence: 1.0,
                    steps: [PlanStep(
                        id: "click_ref",
                        action: .clickElementRef(num),
                        description: "Нажать элемент @\(num) через Accessibility"
                    )]
                )
            }
        }
        return nil
    }

    private func matchSnapshot(raw: String, normalized: String) -> ExecutionPlan? {
        let triggers = [
            "снимок окна", "сделай снимок окна", "покажи элементы окна",
            "элементы окна", "список элементов", "список элементов окна",
            "что на экране", "snapshot", "ax snapshot",
        ]
        if triggers.contains(where: { normalized == $0 || normalized.hasPrefix($0 + " ") }) {
            return ExecutionPlan(
                inputText: raw,
                routeName: "ax.snapshot",
                confidence: 1.0,
                steps: [PlanStep(
                    id: "snapshot",
                    action: .captureWindowSnapshot(maxElements: 300),
                    description: "Собрать снимок активного окна (до 300 элементов)"
                )]
            )
        }
        return nil
    }

    private func matchClickByName(raw: String, normalized: String) -> ExecutionPlan? {
        let pattern = #"^(?:нажми|кликни|нажать|кликнуть|click|press)\s+(?:на\s+)?(?:(кнопку|ссылку|вкладку|поле|пункт меню)\s+)?(.+)$"#
        guard let caps = regexCaptures(pattern, in: raw.trimmingCharacters(in: .whitespacesAndNewlines), caseInsensitive: true) else {
            return nil
        }
        let rawRole = caps[1].lowercased()
        let target = caps[2]
            .trimmingCharacters(in: CharacterSet(charactersIn: " «»\"'"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !target.hasPrefix("@") else { return nil }

        let roleMap: [String: String] = [
            "кнопку": "кнопка",
            "ссылку": "ссылка",
            "вкладку": "вкладка",
            "поле": "поле",
            "пункт меню": "пункт меню",
        ]
        return ExecutionPlan(
            inputText: raw,
            routeName: "ax.click_name",
            confidence: 0.92,
            steps: [PlanStep(
                id: "click_name",
                action: .clickElementByName(target, preferredRole: roleMap[rawRole]),
                description: "Нажать элемент «\(target)» через Accessibility"
            )]
        )
    }

    // MARK: - Search & URL routes (Tier 1)

    private struct SearchService {
        let routeID: String
        let displayName: String
        let keywords: [String]
        let buildURL: @Sendable (String) -> URL?
    }

    private static let searchServices: [SearchService] = [
        SearchService(
            routeID: "youtube",
            displayName: "YouTube",
            keywords: ["youtube", "ютуб", "ютубе", "ютьюб", "ютьюбе", "yt"],
            buildURL: { query in
                var comps = URLComponents(string: "https://www.youtube.com/results")
                comps?.queryItems = [URLQueryItem(name: "search_query", value: query)]
                return comps?.url
            }
        ),
        SearchService(
            routeID: "google",
            displayName: "Google",
            keywords: ["google", "гугл", "гугле"],
            buildURL: { query in
                var comps = URLComponents(string: "https://www.google.com/search")
                comps?.queryItems = [URLQueryItem(name: "q", value: query)]
                return comps?.url
            }
        ),
        SearchService(
            routeID: "github",
            displayName: "GitHub",
            keywords: ["github", "гитхаб", "гитхабе"],
            buildURL: { query in
                var comps = URLComponents(string: "https://github.com/search")
                comps?.queryItems = [URLQueryItem(name: "q", value: query)]
                return comps?.url
            }
        ),
        SearchService(
            routeID: "wikipedia",
            displayName: "Wikipedia",
            keywords: ["wikipedia", "wiki", "википедия", "википедии", "википедию", "вики"],
            buildURL: { query in
                var comps = URLComponents(string: "https://ru.wikipedia.org/w/index.php")
                comps?.queryItems = [URLQueryItem(name: "search", value: query)]
                return comps?.url
            }
        ),
        SearchService(
            routeID: "duckduckgo",
            displayName: "DuckDuckGo",
            keywords: ["duckduckgo", "ddg", "дакдакго"],
            buildURL: { query in
                var comps = URLComponents(string: "https://duckduckgo.com/")
                comps?.queryItems = [URLQueryItem(name: "q", value: query)]
                return comps?.url
            }
        ),
        SearchService(
            routeID: "maps",
            displayName: "Карты",
            keywords: ["карта", "карте", "картах", "карту", "maps", "apple maps"],
            buildURL: { query in
                var comps = URLComponents(string: "maps://")
                comps?.queryItems = [URLQueryItem(name: "q", value: query)]
                return comps?.url
            }
        ),
    ]

    private func matchBrowserSiteSearch(raw: String, normalized: String) -> ExecutionPlan? {
        // Matches:
        // "открой в Brave YouTube и найди ролик про Unreal Engine"
        // "открой в Сафари гугл и поищи Swift concurrency"
        // "в Brave найди на YouTube Unreal Engine"
        let patterns = [
            #"^(?:открой|откой|запусти|перейди)[,\s]+(?:в\s+)?(.+?)[,\s]+(youtube|ютуб[еа]?|ютьюб[еа]?|google|гугл[еа]?|github|гитхаб[еа]?|wikipedia|wiki|википеди[июя]|вики|duckduckgo)[,\s]+и\s+(?:найди|поищи|ищи|найти|покажи)\s+(.+)$"#,
            #"^(?:в)\s+(.+?)[,\s]+(?:найди|поищи|ищи)\s+(?:(?:на|в)\s+)?(youtube|ютуб[еа]?|ютьюб[еа]?|google|гугл[еа]?|github|гитхаб[еа]?|wikipedia|wiki|википеди[июя]|вики|duckduckgo)\s+(.+)$"#,
            #"^(?:найди|поищи|ищи)\s+в\s+(.+?)[,\s]+на\s+(youtube|ютуб[еа]?|ютьюб[еа]?|github|гитхаб[еа]?|википеди[июя]|вики)\s+(.+)$"#,
        ]

        for pattern in patterns {
            guard let caps = regexCaptures(pattern, in: raw, caseInsensitive: true) else { continue }
            let browserRaw = caps[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let serviceRaw = FuzzyMatcher.normalize(caps[2])
            let queryRaw = cleanSearchQuery(caps[3])
            guard !queryRaw.isEmpty,
                  let service = findSearchService(serviceRaw),
                  let url = service.buildURL(queryRaw),
                  let browserMatch = catalog.bestMatch(for: browserRaw, threshold: confidenceThreshold) else {
                continue
            }

            return ExecutionPlan(
                inputText: raw,
                routeName: "url.search.\(service.routeID).in_browser",
                confidence: browserMatch.score,
                steps: [PlanStep(
                    id: "open_search_url",
                    action: .openURL(url, inApp: browserMatch.app),
                    description: "Открыть поиск \(service.displayName) «\(queryRaw)» в \(browserMatch.app.displayName) одним URL"
                )]
            )
        }
        return nil
    }

    private func matchDirectSiteSearch(raw: String, normalized: String) -> ExecutionPlan? {
        // "найди на YouTube ролик про Unreal Engine"
        // "поищи в гугле рецепт пасты"
        // "найди на карте Алматы"
        // "покажи на карте парк Горького"
        let pattern = #"^(?:найди|поищи|ищи|покажи|search)[,\s]+(?:(?:на|в)\s+)?(youtube|ютуб[еа]?|ютьюб[еа]?|google|гугл[еа]?|github|гитхаб[еа]?|wikipedia|wiki|википеди[июя]|вики|duckduckgo|карт[еау]|картах|maps)[,\s]+(.+)$"#
        guard let caps = regexCaptures(pattern, in: raw, caseInsensitive: true) else { return nil }
        let serviceRaw = FuzzyMatcher.normalize(caps[1])
        let queryRaw = cleanSearchQuery(caps[2])
        guard !queryRaw.isEmpty,
              let service = findSearchService(serviceRaw),
              let url = service.buildURL(queryRaw) else {
            return nil
        }

        // For web services, prefer Brave if installed when no browser specified? Better: default system handler (nil)
        // so Apple Maps goes to Maps.app and web URLs go to default browser, unless Brave is explicitly asked.
        return ExecutionPlan(
            inputText: raw,
            routeName: "url.search.\(service.routeID)",
            confidence: 0.96,
            steps: [PlanStep(
                id: "open_search_url",
                action: .openURL(url, inApp: nil),
                description: "Поиск \(service.displayName) «\(queryRaw)» одним URL"
            )]
        )
    }

    private func cleanSearchQuery(_ raw: String) -> String {
        var q = raw.trimmingCharacters(in: CharacterSet(charactersIn: " «»\"'?.!"))
        let fillerPrefixes = [
            "ролик про ", "ролики про ", "видео про ", "видос про ",
            "ролик о ", "видео о ", "статью про ", "статью о ",
            "информацию про ", "информацию о ", "про ", "о ",
        ]
        let lower = q.lowercased()
        for prefix in fillerPrefixes {
            if lower.hasPrefix(prefix) {
                q = String(q.dropFirst(prefix.count))
                break
            }
        }
        return q.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func findSearchService(_ token: String) -> SearchService? {
        for service in Self.searchServices {
            if service.keywords.contains(token) {
                return service
            }
        }
        return nil
    }

    // MARK: - Scripting routes (Tier 2)

    private func matchScriptCommand(raw: String, normalized: String) -> ExecutionPlan? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path

        // Open standard folders in Finder via Tier 2 AppleScript
        let folderMap: [(triggers: [String], path: String, label: String, route: String)] = [
            (["загрузки", "загрузку", "downloads"], "\(home)/Downloads", "Загрузки", "script.finder.downloads"),
            (["рабочий стол", "desktop"], "\(home)/Desktop", "Рабочий стол", "script.finder.desktop"),
            (["документы", "documents"], "\(home)/Documents", "Документы", "script.finder.documents"),
            (["домашнюю папку", "домашняя папка", "home"], home, "Домашняя папка", "script.finder.home"),
        ]

        for entry in folderMap {
            for trig in entry.triggers {
                if normalized == "открой папку \(trig)"
                    || normalized == "открой \(trig)"
                    || normalized == "покажи папку \(trig)"
                    || normalized == "покажи \(trig)" {
                    return ExecutionPlan(
                        inputText: raw,
                        routeName: entry.route,
                        confidence: 0.98,
                        steps: [PlanStep(
                            id: "finder_open_folder",
                            action: .runScript(.finderOpenFolder(path: entry.path, displayName: entry.label)),
                            description: "Открыть папку «\(entry.label)» в Finder"
                        )]
                    )
                }
            }
        }

        if normalized == "новое окно finder"
            || normalized == "новое окно файндера"
            || normalized == "открой новое окно finder"
            || normalized == "открой новое окно файндера" {
            return ExecutionPlan(
                inputText: raw,
                routeName: "script.finder.new_window",
                confidence: 0.98,
                steps: [PlanStep(
                    id: "finder_new_window",
                    action: .runScript(.finderNewWindow),
                    description: "Создать новое окно Finder"
                )]
            )
        }

        if normalized == "текущая папка finder"
            || normalized == "покажи текущую папку finder"
            || normalized == "какая папка открыта в finder"
            || normalized == "активная папка finder" {
            return ExecutionPlan(
                inputText: raw,
                routeName: "script.finder.front_folder",
                confidence: 0.98,
                steps: [PlanStep(
                    id: "finder_front_folder",
                    action: .runScript(.finderFrontFolderPath),
                    description: "Узнать путь активной папки Finder"
                )]
            )
        }

        if normalized == "какой системный диск" || normalized == "имя системного диска" {
            return ExecutionPlan(
                inputText: raw,
                routeName: "script.finder.startup_disk",
                confidence: 0.98,
                steps: [PlanStep(
                    id: "finder_startup_disk",
                    action: .runScript(.finderStartupDiskName),
                    description: "Получить имя системного диска через Finder"
                )]
            )
        }

        if normalized == "какая громкость"
            || normalized == "покажи громкость"
            || normalized == "уровень громкости"
            || normalized == "громкость" {
            return ExecutionPlan(
                inputText: raw,
                routeName: "script.system.volume",
                confidence: 0.96,
                steps: [PlanStep(
                    id: "system_volume",
                    action: .runScript(.getSystemVolume),
                    description: "Проверить текущую громкость системы"
                )]
            )
        }

        if normalized == "какое приложение активно"
            || normalized == "активное приложение"
            || normalized == "что сейчас открыто" {
            return ExecutionPlan(
                inputText: raw,
                routeName: "script.system.frontmost_app",
                confidence: 0.96,
                steps: [PlanStep(
                    id: "frontmost_app",
                    action: .runScript(.getFrontmostAppName),
                    description: "Определить активное приложение"
                )]
            )
        }

        return nil
    }

    // MARK: - System Settings deep links (Tier 1)

    private func matchSystemDeepLink(raw: String, normalized: String) -> ExecutionPlan? {
        let panes: [(keywords: [String], url: String, title: String, route: String)] = [
            (["настройки wi-fi", "настройки wifi", "настройки вайфай", "настройки вай-фай"],
             "x-apple.systempreferences:com.apple.wifi-settings-extension", "Настройки Wi-Fi", "url.settings.wifi"),
            (["настройки bluetooth", "настройки блютуз", "настройки блютус"],
             "x-apple.systempreferences:com.apple.BluetoothSettings", "Настройки Bluetooth", "url.settings.bluetooth"),
            (["настройки универсального доступа", "настройки accessibility", "права accessibility", "универсальный доступ"],
             "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility", "Универсальный доступ", "url.settings.accessibility"),
            (["настройки звука", "настройки аудио"],
             "x-apple.systempreferences:com.apple.Sound-Settings.extension", "Настройки звука", "url.settings.sound"),
            (["настройки экрана", "настройки дисплея", "настройки монитора"],
             "x-apple.systempreferences:com.apple.Displays-Settings.extension", "Настройки дисплея", "url.settings.displays"),
            (["настройки клавиатуры"],
             "x-apple.systempreferences:com.apple.Keyboard-Settings.extension", "Настройки клавиатуры", "url.settings.keyboard"),
            (["новое письмо", "напиши письмо", "создай письмо"],
             "mailto:", "Новое письмо", "url.mailto"),
        ]

        for pane in panes {
            if pane.keywords.contains(where: { normalized.contains($0) }),
               let url = URL(string: pane.url) {
                return ExecutionPlan(
                    inputText: raw,
                    routeName: pane.route,
                    confidence: 0.98,
                    steps: [PlanStep(
                        id: "open_deeplink",
                        action: .openURL(url, inApp: nil),
                        description: "Открыть \(pane.title) по URL-схеме"
                    )]
                )
            }
        }
        return nil
    }

    // MARK: - Open URL / known site (Tier 1)

    private static let knownSites: [String: String] = [
        "youtube": "https://www.youtube.com",
        "ютуб": "https://www.youtube.com",
        "github": "https://github.com",
        "гитхаб": "https://github.com",
        "google": "https://www.google.com",
        "гугл": "https://www.google.com",
        "wikipedia": "https://ru.wikipedia.org",
        "википедия": "https://ru.wikipedia.org",
        "википедию": "https://ru.wikipedia.org",
        "reddit": "https://www.reddit.com",
        "реддит": "https://www.reddit.com",
        "openai": "https://openai.com",
        "apple": "https://www.apple.com",
        "переводчик": "https://translate.google.com",
        "translate": "https://translate.google.com",
    ]

    private func matchOpenURLOrSite(raw: String, normalized: String) -> ExecutionPlan? {
        // "открой в Brave github.com" / "открой Brave apple.com" / "открой в Brave YouTube"
        if let caps = regexCaptures(#"^(?:открой|откой|запусти)[,\s]+(?:в\s+)?(.+?)[,\s]+(?:сайт\s+)?(\S+)$"#, in: raw, caseInsensitive: true) {
            let browserRaw = caps[1].trimmingCharacters(in: .whitespacesAndNewlines)
            let siteRaw = caps[2].trimmingCharacters(in: CharacterSet(charactersIn: " .,!?«»\"'"))
            if let url = resolveURL(siteRaw),
               let browserMatch = catalog.bestMatch(for: browserRaw, threshold: confidenceThreshold) {
                return ExecutionPlan(
                    inputText: raw,
                    routeName: "url.open.in_browser",
                    confidence: browserMatch.score,
                    steps: [PlanStep(
                        id: "open_url_in_browser",
                        action: .openURL(url, inApp: browserMatch.app),
                        description: "Открыть \(url.absoluteString) в \(browserMatch.app.displayName)"
                    )]
                )
            }
        }

        // "открой сайт example.com" / "открой https://..." / "открой YouTube"
        if let caps = regexCaptures(#"^(?:открой|откой|перейди на|open)\s+(?:сайт\s+)?(\S+)$"#, in: raw, caseInsensitive: true) {
            let siteRaw = caps[1].trimmingCharacters(in: CharacterSet(charactersIn: " .,!?«»\"'"))
            if let url = resolveURL(siteRaw) {
                return ExecutionPlan(
                    inputText: raw,
                    routeName: "url.open",
                    confidence: 0.96,
                    steps: [PlanStep(
                        id: "open_url",
                        action: .openURL(url, inApp: nil),
                        description: "Открыть \(url.absoluteString)"
                    )]
                )
            }
        }

        return nil
    }

    private func resolveURL(_ token: String) -> URL? {
        let lower = token.lowercased()
        if let known = Self.knownSites[lower] {
            return URL(string: known)
        }
        if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
            return URL(string: token)
        }
        // Domain-like token (e.g. "apple.com", "swift.org")
        if token.contains("."), !token.hasPrefix("."), !token.hasSuffix(".") {
            let parts = token.split(separator: ".")
            if let tld = parts.last, tld.count >= 2, tld.count <= 10, tld.allSatisfy(\.isLetter) {
                return URL(string: "https://\(token)")
            }
        }
        return nil
    }

    // MARK: - Hide & Open App routes (Tier 1)

    private func matchHideApp(raw: String, normalized: String) -> ExecutionPlan? {
        let prefixes = ["скрой ", "спрячь ", "сверни ", "hide "]
        for prefix in prefixes {
            if normalized.hasPrefix(prefix) {
                let target = String(normalized.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
                if let match = catalog.bestMatch(for: target, threshold: confidenceThreshold) {
                    return ExecutionPlan(
                        inputText: raw,
                        routeName: "app.hide",
                        confidence: match.score,
                        steps: [PlanStep(
                            id: "hide_app",
                            action: .hideApp(match.app),
                            description: "Скрыть \(match.app.displayName)"
                        )]
                    )
                }
            }
        }
        return nil
    }

    private func matchOpenApp(raw: String, normalized: String) -> ExecutionPlan? {
        let verbPattern = #"^(?:открой|откой|открй|запусти|переключись на|переключи на|покажи|включи|open|launch|switch to)\s+(.+)$"#
        let targetPhrase: String
        if let caps = regexCaptures(verbPattern, in: normalized, caseInsensitive: true) {
            targetPhrase = caps[1].trimmingCharacters(in: .whitespaces)
        } else {
            // Also allow bare app name if very high confidence (e.g., "Brave")
            targetPhrase = normalized
        }

        // Check for parallel multi-app command: "открой Калькулятор и Заметки"
        if targetPhrase.contains(" и ") {
            let parts = targetPhrase.components(separatedBy: " и ")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            if parts.count >= 2 {
                let matches = parts.compactMap { catalog.bestMatch(for: $0, threshold: confidenceThreshold) }
                if matches.count == parts.count {
                    let minScore = matches.map(\.score).min() ?? 0.8
                    let steps = matches.enumerated().map { idx, m in
                        PlanStep(
                            id: "open_app_\(idx)",
                            action: .openApp(m.app),
                            dependsOn: [],
                            description: "Открыть \(m.app.displayName)"
                        )
                    }
                    return ExecutionPlan(
                        inputText: raw,
                        routeName: "app.open_parallel",
                        confidence: minScore,
                        steps: steps
                    )
                }
            }
        }

        let effectiveThreshold = (targetPhrase == normalized) ? 0.88 : confidenceThreshold
        guard let match = catalog.bestMatch(for: targetPhrase, threshold: effectiveThreshold) else {
            return nil
        }
        return ExecutionPlan(
            inputText: raw,
            routeName: "app.open",
            confidence: match.score,
            steps: [PlanStep(
                id: "open_app",
                action: .openApp(match.app),
                description: "Открыть \(match.app.displayName) (совпадение «\(match.matchedAlias)», \(Int(match.score * 100))%)"
            )]
        )
    }

    // MARK: - Regex helper

    private func regexCaptures(_ pattern: String, in text: String, caseInsensitive: Bool = false) -> [String]? {
        let options: NSRegularExpression.Options = caseInsensitive ? [.caseInsensitive] : []
        guard let regex = try? NSRegularExpression(pattern: pattern, options: options) else { return nil }
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        var captures: [String] = []
        for idx in 0..<match.numberOfRanges {
            let r = match.range(at: idx)
            captures.append(r.location == NSNotFound ? "" : ns.substring(with: r))
        }
        return captures
    }
}
