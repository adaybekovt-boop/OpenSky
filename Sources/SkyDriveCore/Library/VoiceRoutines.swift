import Foundation

/// Converts only an explicit request by the user into editable, typed steps. No model tool,
/// shell command, arbitrary URL, message text or dynamically resolved target can be recorded.
final class VoiceRoutines: Sendable {
    struct Proposal: Sendable {
        let owner: VoiceRoutines
        let candidate: UserRoutine
        let previous: UserRoutine?
        var captions: [String] {
            candidate.steps.enumerated().map { RoutineCompiler.stepDef($1, index: $0).caption ?? $1.label }
        }
        var question: ConfirmationRequest {
            let verb = previous == nil ? "Запомнить" : "Заменить"
            var request = ConfirmationRequest(action: "\(verb) «\(candidate.phrase)»?", detail: "Проверь шаги. Они запустятся только по команде.", items: captions)
            request.selectingRoutineSteps = true
            return request
        }

        func save(excluding indices: Set<Int>) throws -> UserRoutine {
            var approved = candidate
            approved.steps = approved.steps.enumerated().compactMap { indices.contains($0.offset) ? nil : $0.element }
            guard RoutineCompiler.problems(approved).isEmpty else {
                throw HandError.actionFailed("Для сохранения нужен хотя бы один шаг.")
            }
            let updated = try owner.store.insert(approved, replacing: previous)
            owner.saved.withLock { $0 = updated }
            NotificationCenter.default.post(name: RoutineStore.didChange, object: owner.store.root)
            return approved
        }
    }

    enum Decision {
        case teach(Proposal)
        case run(ExecutionPlan)
    }

    let store: RoutineStore
    private let saved: Guarded<[UserRoutine]>
    // A short, in-memory tail of consecutive, safe actions. No transcript, clipboard, URL,
    // contacts or model arguments are kept. An unsupported command breaks the sequence.
    private struct Recent: Sendable {
        let when: Date
        let steps: [RoutineStep]
    }
    private let recent = Guarded<[Recent]>([])

    func clearRecent() { recent.withLock { $0.removeAll() } }

    var available: [UserRoutine] {
        saved.withLock { $0 }.filter { RoutineCompiler.problems($0).isEmpty }
    }

    func observe(_ outcome: ExecutionOutcome, now: Date = Date()) {
        guard outcome.trace.status == .succeeded, outcome.trace.modelCalls == 0,
              let plan = outcome.plan, plan.source != .model, !plan.steps.isEmpty,
              outcome.stepResults.count == plan.steps.count, !plan.routeName.hasPrefix("dialogue."),
              plan.routeName != ExecutionEngine.undoRoute else { return clearRecent() }
        var accepted = [RoutineStep]()
        for step in plan.steps {
            switch step.action {
            case .openApp(let app):
                accepted.append(RoutineStep(kind: .openApp, value: app.bundleID, label: "Открыть \(app.displayName)"))
            case .op(let op):
                let kind: RoutineStep.Kind
                let field: String
                switch op.name {
                case "vol.set": kind = .volume; field = "value"
                case "vol.change": kind = .volumeDelta; field = "delta"
                case "bright.set": kind = .brightness; field = "value"
                case "appearance.set": kind = .theme; field = "mode"
                case "dnd.set": kind = .dnd; field = "state"
                case "timer.start" where (op["label"] ?? "").isEmpty: kind = .timer; field = "seconds"
                case "win.action" where op["layout"] == "pair":
                    guard let i = accepted.indices.last, accepted[i].kind == .openApp, accepted[i].value == op["app"],
                          let side = op["action"].flatMap(RoutineStep.Side.init(rawValue:)) else { return clearRecent() }
                    accepted[i].side = side
                    continue
                default: return clearRecent()
                }
                guard let value = op[field] else { return clearRecent() }
                accepted.append(RoutineStep(kind: kind, value: value))
            default: return clearRecent()
            }
        }
        guard accepted.count <= 8 else { return clearRecent() }
        recent.withLock {
            $0.removeAll { now.timeIntervalSince($0.when) > 300 }
            $0.append(Recent(when: now, steps: accepted))
            if $0.count > 5 { $0.removeFirst() }
        }
    }
    private let names: [String: Set<String>]
    private let catalog: AppCatalog

    init(store: RoutineStore, catalog: AppCatalog) {
        self.store = store
        self.saved = Guarded(store.load())
        self.catalog = catalog
        var index = [String: Set<String>]()
        for app in catalog.entries {
            for alias in app.aliases + [app.localizedName, app.englishName] {
                index[Self.key(alias), default: []].insert(app.bundleID)
            }
        }
        self.names = index
    }

    static func key(_ raw: String) -> String {
        EverydaySpeech.clean(raw).split(whereSeparator: { "«»“”„\"‘’:;—–".contains($0) || $0.isWhitespace }).joined(separator: " ")
    }

    private static let intro = SafeRegex.make(pattern: #"^(?:(?:слушай|давай|пожалуйста|короче|скай|скайдрайв) )*(?:(?:запомни )?когда (?:я )?(?:говорю|скажу|произнесу|произношу|попрошу)(?: фразу| команду)?|(?:создай|сохрани|запомни|добавь|измени|обнови) (?:мне )?(?:новый |новую )?(?:сценарий|команду|режим)(?: под названием)?|научись команде)(?: |$)"#)

    private static let guided = Set(["научись новой команде", "научись команде", "я хочу научить тебя команде",
                                     "хочу научить тебя новой команде", "новый сценарий", "новая команда",
                                     "запомни сценарий", "создай сценарий", "создай новую команду", "запомни команду"])

    static func isTeaching(_ text: String) -> Bool {
        let s = key(SpeechTextProcessor.withoutAddress(text))
        if guided.contains(s) { return true }
        if s.firstMatch(of: /^(?:добавь в сценарий|добавь к сценарию|дополни сценарий|измени в сценарии|поменяй в сценарии|поменяй сценарий|запомни это как|запомни последние)\b/) != nil { return true }
        return intro.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }

    private static let starts = Set("открой размести расположи разложи раздели запусти включи выключи поставь установи выставь сделай убавь прибавь уменьши увеличь понизь повысь переключи засеки заведи звук громкость яркость таймер потише погромче тише громче".split(separator: " ").map(String.init))
    private static let reserved = Set("да нет ок хорошо ладно все стоп остановись отмена отмени назад хватит повтори продолжи дальше еще покажи слушай подожди ничего давай включи выключи открой закрой удали отправь напомни создай поставь".split(separator: " ").map(String.init))

    func resolve(_ raw: String, last: ConversationMemory.Turn?) -> Decision? {
        let s = Self.key(raw)
        guard !s.isEmpty, !EverydaySpeech.nonAction(s) else { return nil }
        let list = saved.withLock { $0 }
        if Self.guided.contains(s) {
            let prompt = "Как назвать команду? Например, «фокус»."
            return .run(EverydaySpeech.plan(raw, "dialogue.routineName", OpCall("say", ["text":prompt,"pendingRoutine":""]), prompt))
        }
        func say(_ text: String) -> Decision { .run(EverydaySpeech.say(raw, text)) }
        if let m = s.wholeMatch(of: /(?:сохрани|запомни) (?:это|последнюю команду|последние (две|два|три|четыре|пять|[2-5]) команд(?:ы)?) как (?:сценарий |команду )?(.+)/) {
            let amount = m.1.flatMap { SpokenReminder.number(String($0)) } ?? 1
            let tail = recent.withLock { $0.filter { Date().timeIntervalSince($0.when) <= 300 }.suffix(amount) }
            let steps = tail.flatMap(\.steps)
            guard tail.count == amount, steps.count <= 8 else {
                return say("Не могу повторить эти действия целиком. Назови шаги через «когда я говорю…».")
            }
            return propose(raw, name: String(m.2), body: "", list: list, previousSteps: steps)
        }
        if let start = Self.intro.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
           let range = Range(start.range, in: s) {
            let words = s[range.upperBound...].split(separator: " ").map(String.init)
            let boundary = words.firstIndex { Self.starts.contains($0) } ?? words.endIndex
            var name = Array(words.prefix(boundary))
            while let tail = name.last, ["то","ты","просто","нужно","сначала","пожалуйста"].contains(tail) { name.removeLast() }
            let phrase = name.joined(separator: " ")
            let body = words.dropFirst(boundary).joined(separator: " ")
            // A lost «в» must not replace all steps with a single changed timer or level.
            if s.hasPrefix("измени сценарий "), let head = body.split(separator: " ").first,
               ["таймер","громкость","яркость","звук"].contains(head), let step = Self.setting(body) {
                guard let saved = list.first(where: { Self.key($0.phrase) == phrase }) else {
                    return say("Такого сценария нет. Скажи «покажи мои сценарии».")
                }
                return replaceStep(step, in: saved, raw: raw, list: list)
            }
            return propose(raw, name: phrase, body: body, list: list)
        }
        if let last, Date().timeIntervalSince(last.at) < 90, let name = last.operation?["pendingRoutine"] {
            if ["стоп","нет","отмена","отмени","не надо","хватит","забудь","забудь это","выйди из обучения","ничего не делай"].contains(s) { return say("Не сохраняю.") }
            if name.isEmpty {
                let newName = s.replacingOccurrences(of: #"^(?:назови ее|назови|назовем|пусть будет|давай) "#, with: "", options: .regularExpression)
                return propose(raw, name: newName, body: "", list: list)
            }
            return propose(raw, name: name, body: s, list: list)
        }
        if s.wholeMatch(of: /(?:(?:какие|покажи|назови|перечисли) )?(?:у меня |мои )?сценарии(?: у меня есть| есть)?/) != nil {
            return say(list.isEmpty ? "Скажи «Когда я говорю фокус, открой Заметки и поставь таймер на 25 минут»." :
                        list.prefix(12).map { "«\($0.phrase)»" }.joined(separator: " · "))
        }
        if let question = s.wholeMatch(of: /(?:что делает|покажи|опиши) (?:сценарий|команда|режим) (.+)/) {
            guard let r = list.first(where: { Self.key($0.phrase) == String(question.1) }) else { return say("Нет такого сценария.") }
            let steps = Proposal(owner: self, candidate: r, previous: nil).captions
            return say("«\(r.phrase)»\n" + steps.joined(separator: "\n"))
        }
        if let edit = s.wholeMatch(of: /(?:добавь (?:в сценарий|к сценарию)|дополни сценарий|измени в сценарии|поменяй в сценарии|поменяй сценарий) (.+)/) {
            let request = String(edit.1)
            guard let routine = namedPrefix(in: request, list: list) else { return say("Назови сценарий и новый шаг.") }
            let tail = String(request.dropFirst(Self.key(routine.phrase).count + 1))
            guard let extra = parse(tail), !extra.isEmpty else { return say("Не понял новый шаг. Сценарий оставил без изменений.") }
            var steps = routine.steps
            if s.hasPrefix("измени") || s.hasPrefix("поменяй") {
                guard extra.count == 1 else { return say("Назови один шаг для замены.") }
                return replaceStep(extra[0], in: routine, raw: raw, list: list)
            } else { steps += extra }
            guard steps.count <= 8 else { return say("Слишком много шагов для голосового сценария.") }
            return propose(raw, name: Self.key(routine.phrase), body: "", list: list, previousSteps: steps)
        }
        if let invocation = invocation(raw, normalized: s, in: list) { return invocation }
        if s.hasPrefix("запусти сценарий ") || s.hasPrefix("включи сценарий ") {
            return say("Такого сценария нет. Скажи «покажи мои сценарии».")
        }
        if let pair = layout(s) {
            return .run(plan(raw, routine: UserRoutine(id: "layout", phrase: "Два окна рядом", steps: pair)))
        }
        // The very same parser handles a one-off compound request. Do not swallow a partial match.
        if let first = s.split(separator: " ").first, Self.starts.contains(String(first)),
           s.contains(" и ") || s.contains(" потом ") || raw.contains(","),
           let steps = parse(s), steps.count >= 2 {
            return .run(plan(raw, routine: UserRoutine(id: "once", phrase: "По порядку", steps: steps)))
        }
        return nil
    }

    /// Never edit, propose or execute a routine on a partial transcript. A known shortcut
    /// can inform the end-of-speech timer and must suppress unrelated speculative launches.
    func previewInvocation(_ raw: String) -> ExecutionPlan? {
        let list = saved.withLock { $0 }
        guard !list.isEmpty, case .run(let plan) = invocation(raw, normalized: Self.key(raw), in: list),
              plan.routeName.hasPrefix(RoutineCompiler.idPrefix) else { return nil }
        return plan
    }

    private func invocation(_ raw: String, normalized s: String, in list: [UserRoutine]) -> Decision? {
        guard !list.isEmpty else { return nil }
        func say(_ text: String) -> Decision { .run(EverydaySpeech.say(raw, text)) }
        let shorter = s.replacingOccurrences(of: #"^(?:давай|запусти|активируй|включи) (?:(?:сценарий|режим) )?"#, with: "", options: .regularExpression)
        if let r = list.first(where: { Self.key($0.phrase) == s }) ?? list.first(where: { Self.key($0.phrase) == shorter }) {
            return .run(plan(raw, routine: r))
        }
        // A one-off time change never edits the saved recipe.
        if var routine = namedPrefix(in: shorter, list: list) {
            let tail = String(shorter.dropFirst(Self.key(routine.phrase).count + 1))
            let timers = routine.steps.indices.filter { routine.steps[$0].kind == .timer }
            if tail == "без таймера" {
                routine.steps.removeAll { $0.kind == .timer }
                guard !routine.steps.isEmpty else { return say("В этом сценарии есть только таймер.") }
                return .run(plan(raw, routine: routine))
            }
            if tail.hasPrefix("на ") {
                guard let timer = Self.setting("таймер " + tail), timers.count == 1, let index = timers.first else {
                    return say("Укажи время для сценария с одним таймером. Например, «фокус на 15 минут».")
                }
                routine.steps[index] = timer
                return .run(plan(raw, routine: routine))
            }
        }
        return nil
    }

    private func replaceStep(_ step: RoutineStep, in routine: UserRoutine, raw: String, list: [UserRoutine]) -> Decision {
        var steps = routine.steps
        let indexes = steps.indices.filter { steps[$0].kind == step.kind }
        guard indexes.count == 1, let i = indexes.first else {
            return .run(EverydaySpeech.say(raw, "Неясно, какой шаг заменить. Проверь сценарий в настройках."))
        }
        steps[i] = step
        return propose(raw, name: Self.key(routine.phrase), body: "", list: list, previousSteps: steps)
    }

    private func namedPrefix(in request: String, list: [UserRoutine]) -> UserRoutine? {
        list.filter { request.hasPrefix(Self.key($0.phrase) + " ") }
            .max { Self.key($0.phrase).count < Self.key($1.phrase).count }
    }

    private func propose(_ raw: String, name: String, body: String, list: [UserRoutine], previousSteps: [RoutineStep]? = nil) -> Decision {
        func reply(_ text: String, pending: Bool = false) -> Decision {
            var args = ["text": text]
            if pending { args["pendingRoutine"] = name }
            return .run(EverydaySpeech.plan(raw, "dialogue.routine", OpCall("say", args), text))
        }
        guard !Self.guided.contains(name), !Self.isTeaching(name),
              let first = name.split(separator: " ").first, !Self.reserved.contains(String(first)),
              !Self.starts.contains(String(first)), (2...48).contains(name.count),
              name.wholeMatch(of: /[\p{L}\d]+(?:[ -][\p{L}\d]+){0,5}/) != nil, !name.hasPrefix("не ") else {
            return reply("Дай сценарию короткое имя. Например, «Когда я говорю фокус, открой Заметки».")
        }
        if body.isEmpty && previousSteps == nil {
            return reply("Что делать по команде «\(name)»? Перечисли шаги или скажи «отмена».", pending: true)
        }
        guard let steps = previousSteps ?? parse(body) else {
            return reply("Не сохранил «\(name)». Подойдут приложения, звук, яркость, тема, «Не беспокоить» и таймер. Повтори шаги или скажи «отмена».", pending: true)
        }
        let old = list.first { Self.key($0.phrase) == name }
        var candidate = old ?? UserRoutine(phrase: name)
        candidate.steps = steps
        if let problem = RoutineCompiler.problems(candidate).first { return reply(problem, pending: true) }
        return .teach(Proposal(owner: self, candidate: candidate, previous: old))
    }

    private func plan(_ text: String, routine r: UserRoutine) -> ExecutionPlan {
        guard let def = RoutineCompiler.compile([r]).commands.first else {
            return EverydaySpeech.say(text, "Проверь шаги в разделе «Сценарии».")
        }
        var steps = [PlanStep]()
        for item in def.steps {
            let call = OpCall(item.op, item.args ?? [:])
            if call.name == "app.open", catalog.app(bundleID: call["app"] ?? "") == nil {
                return EverydaySpeech.say(text, "Приложение из сценария не установлено. Проверь «\(r.phrase)» в настройках.")
            }
            steps.append(PlanStep(id: item.id ?? "s\(steps.count + 1)", action: CommandLibrary.action(for: call, catalog: catalog),
                                  dependsOn: item.after ?? [], description: item.caption ?? r.phrase))
        }
        return ExecutionPlan(inputText: text, routeName: def.id, confidence: 1, steps: steps)
    }

    private func appStep(_ name: String, side: RoutineStep.Side? = nil) -> RoutineStep? {
        guard let ids = names[name], ids.count == 1, let id = ids.first, let app = catalog.app(bundleID: id) else { return nil }
        return RoutineStep(kind: .openApp, value: id, label: "Открыть \(app.displayName)", side: side)
    }

    private func layout(_ s: String) -> [RoutineStep]? {
        let left: String, right: String
        if let m = s.wholeMatch(of: /(?:(?:открой|размести|расположи|поставь) )?(.+?) (слева|справа) (?:а |и )?(?:открой |поставь )?(.+?) (слева|справа)/), m.2 != m.4 {
            left = String(m.2 == "слева" ? m.1 : m.3)
            right = String(m.2 == "справа" ? m.1 : m.3)
        } else if let m = s.wholeMatch(of: /(?:открой|размести|расположи|разложи|поставь) (.+?) и (.+?) (?:рядом|бок о бок|на полэкрана|на одном экране)/) {
            left = String(m.1)
            right = String(m.2)
        } else if let m = s.wholeMatch(of: /(?:размести|расположи|поставь|открой) (.+?) рядом/),
                  let pair = appList(String(m.1)), pair.count == 2, pair[0].value != pair[1].value {
            var steps = pair
            steps[0].side = .left
            steps[1].side = .right
            return steps
        } else if let m = s.wholeMatch(of: /раздели экран между (.+?) и (.+)/) {
            left = String(m.1)
            right = String(m.2)
        } else { return nil }
        guard let a = appStep(left, side: .left), let b = appStep(right, side: .right), a.value != b.value else { return nil }
        return [a,b]
    }

    private func appList(_ raw: String) -> [RoutineStep]? {
        var result = [RoutineStep]()
        var tail = raw
        while !tail.isEmpty {
            guard result.count < 8 else { return nil }
            let words = tail.split(separator: " ")
            // ASR can drop list commas. Consume only whole, unambiguous names.
            var next: (Int,RoutineStep)?
            for n in (1...min(words.count, 8)).reversed() {
                if let step = appStep(words.prefix(n).joined(separator: " ")) { next = (n, step); break }
            }
            guard let (n, step) = next else { return nil }
            result.append(step)
            var rest = words.dropFirst(n)
            if let word = rest.first, ["и","затем","потом"].contains(word) {
                rest = rest.dropFirst()
                guard !rest.isEmpty else { return nil }
            }
            tail = rest.joined(separator: " ")
        }
        return result
    }

    /// No fuzzy matching. Every word must belong to the name, a supported action or a connector.
    private func parse(_ text: String) -> [RoutineStep]? {
        guard text.count <= 512, !text.contains("|"), !text.contains("·") else { return nil }
        if let pair = layout(text) { return pair }
        var parts = [String]()
        var current = [String]()
        for word in text.split(separator: " ").map(String.init) {
            let previous = current.last ?? ""
            let connected = ["и", "а", "затем", "потом", "дальше"].contains(previous)
            // «Сделай звук потише» is one clause. «Открой Заметки и потише» is two.
            let startsClause: Bool
            switch word {
            case "таймер", "громкость", "яркость", "звук":
                startsClause = !["поставь", "сделай", "выставь", "установи", "заведи", "запусти", "включи", "убавь", "прибавь"].contains(previous)
            case "потише", "погромче", "тише", "громче", "немного", "чуть", "чуть-чуть":
                startsClause = connected
            default:
                startsClause = Self.starts.contains(word)
            }
            if startsClause && !current.isEmpty {
                if current.suffix(2) == ["после", "этого"] { current.removeLast(2) }
                if let last = current.last, ["затем","потом","дальше"].contains(last) { current.removeLast() }
                if let last = current.last, ["и","а"].contains(last) { current.removeLast() }
                guard !current.isEmpty else { return nil }
                parts.append(current.joined(separator: " "))
                current.removeAll(keepingCapacity: true)
            }
            current.append(word)
        }
        if !current.isEmpty { parts.append(current.joined(separator: " ")) }
        var steps = [RoutineStep]()
        for part in parts {
            if let pair = layout(part) { steps += pair }
            else if let step = Self.setting(part) { steps.append(step) }
            else if let match = part.wholeMatch(of: /(?:открой|запусти) (?:приложение )?(.+)/) {
                guard let apps = appList(String(match.1)) else { return nil }
                steps += apps
            } else { return nil }
        }
        guard (1...8).contains(steps.count) else { return nil }
        return steps
    }

    private static func setting(_ s: String) -> RoutineStep? {
        if ["яркость наполовину", "яркость на половину"].contains(s) {
            return RoutineStep(kind: .brightness, value: "50")
        }
        if let m = s.wholeMatch(of: /(?:(?:поставь|выставь|сделай|установи) )?(громкость|звук|яркость) (?:на )?(.+?)(?: ?%| процент(?:а|ов)?)?/),
           let n = SpokenReminder.number(String(m.2)), (0...100).contains(n) {
            return RoutineStep(kind: m.1 == "яркость" ? .brightness : .volume, value: String(n))
        }
        if let m = s.wholeMatch(of: /(?:сделай )?(?:звук |громкость )?(чуть |немного |чуть-чуть )?(громче|погромче|тише|потише)/) {
            let n = m.2.hasSuffix("тише") ? -1 : 1
            return RoutineStep(kind: .volumeDelta, value: String(n * (m.1 == nil ? 10 : 5)))
        }
        if let m = s.wholeMatch(of: /(прибавь|убавь) (?:звук|громкость)(?: на (.+?)(?: ?%| процентов)?)?/) {
            let n = m.2.map { SpokenReminder.number(String($0)) ?? 0 } ?? 10
            guard (1...100).contains(n) else { return nil }
            return RoutineStep(kind: .volumeDelta, value: String(m.1 == "убавь" ? -n : n))
        }
        if let m = s.wholeMatch(of: /(?:включи|поставь|установи) (темную|светлую) тему/) {
            return RoutineStep(kind: .theme, value: m.1 == "темную" ? "dark" : "light")
        }
        if let m = s.wholeMatch(of: /(включи|выключи) (?:режим )?не (?:беспокоить|беспокойте)/) {
            return RoutineStep(kind: .dnd, value: m.1 == "включи" ? "on" : "off")
        }
        if let m = s.wholeMatch(of: /(?:(?:(?:поставь|заведи|включи|запусти|установи) )?таймер (?:на )?|засеки )(.+)/) {
            let tokens = RuMorph.tokenize(String(m.1))
            guard let candidate = SlotResolver.durationCandidates(toks: tokens, start: 0).first,
                  candidate.length == tokens.count, let seconds = Int(candidate.binding.value), (1...86400).contains(seconds) else { return nil }
            return RoutineStep(kind: .timer, value: String(seconds))
        }
        return nil
    }
}
