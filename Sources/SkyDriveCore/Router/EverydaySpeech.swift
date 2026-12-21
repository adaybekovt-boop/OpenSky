import Foundation

/// Preserve explicit constraints before fuzzy matching can discard a short word.
enum EverydaySpeech {
    static let days = ["сегодня":"today", "завтра":"tomorrow", "послезавтра":"day_after", "неделю":"week", "выходных":"weekend", "выходные":"weekend"]
        .merging(Dictionary(uniqueKeysWithValues: SpokenDay.weekdays.map { ($0,$0) })) { a,_ in a }
    static let parts = ["утром":"morning", "днем":"day", "вечером":"evening", "ночью":"night"]

    static func clean(_ raw: String) -> String {
        raw.lowercased().replacingOccurrences(of: "ё", with: "е")
            .split(whereSeparator: { $0.isWhitespace || ",!?…".contains($0) }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ."))
    }

    static func plan(_ text: String, _ route: String, _ op: OpCall, _ title: String) -> ExecutionPlan {
        ExecutionPlan(inputText: text, routeName: route, confidence: 1,
                      steps: [PlanStep(id: "local", action: .op(op), description: title)])
    }

    static func say(_ text: String, _ reply: String) -> ExecutionPlan {
        plan(text, "dialogue.clarify", OpCall("say", ["text": reply]), reply)
    }

    static func explanationOnly(_ raw: String) -> Bool {
        let s = clean(raw)
        return SpokenReminder.isRecall(s) ||
            s.firstMatch(of: /^(?:(?:а|ну|пожалуйста|ты|можешь|просто|слушай) )*(?:я (?:только |просто )?спрашиваю |не делай ничего |ничего не делай |(?:объясни|объяснить|расскажи|рассказать|подскажи) (?:мне )?(?:как|зачем|что будет|почему) |как (?:мне |можно |на маке )?(?:сделать|закрыть|открыть|нажать|включить|выключить|отправить|удалить|установить|перенести|поменять)\b)/) != nil
    }

    static func nonAction(_ s: String) -> Bool {
        if s.firstMatch(of: /^(?:я |я же )?не (?:хочу|собираюсь|планирую) (?:запускать|открывать|закрывать|ставить|выключать|включать|отправлять|удалять|покупать|нажимать)\b/) != nil { return true }
        if s.firstMatch(of: /^(?:кто |ты же |я же |я |вчера я )?(?:сказал[аи]?|произнес|написал[аи]?|нажал[аи]?)(?: |:)/) != nil { return true }
        if s.firstMatch(of: /^(?:только |пожалуйста |лучше |пока )?не (?:надо |нужно )?(?:меняй|запускай|открывай|закрывай|ставь|выключай|включай|отправляй|удаляй|пиши|покупай|жми|нажимай)/) != nil { return true }
        return s.firstMatch(of: /^(?:(?:ну|я|вчера|сегодня|раньше|случайно|только что|пожалуйста|короче) )*(?:(?:нажал[аи]?|сказал[аи]?|произнес[ла]?|написал[аи]?|услышал[аи]?|нажимал[аи]?) |(?:не |не надо |не нужно |не вздумай )(?:выключа|включа|открыва|закрыва|став|ставить|напомина|удаля|меня|трога|запуска|отправля|дела|убавля|прибавля|глуши))/) != nil
    }

    static func direct(_ raw: String, tables: LibraryTables) -> ExecutionPlan? {
        let s = clean(raw)
        if nonAction(s) { return say(raw, "Понял, ничего не меняю.") }
        if s.hasPrefix("если ") { return nil }
        if s.wholeMatch(of: /(?:почему |чего |что-то )?(?:у меня |мой )?(?:мак|ноут|комп|компьютер|макбук) (?:так |сильно )?(?:тормозит|лагает|тупит|греется|зависает)/) != nil {
            return plan(raw, "sys.diagnose", OpCall("sys.diagnose"), "Проверяю нагрузку")
        }
        if s.wholeMatch(of: /(?:(?:немного |чуть |чуть-чуть )?поярче|темновато что-то|что-то темновато)/) != nil {
            return plan(raw, "bright.up", OpCall("bright.change", ["delta":"5"]), "Ярче")
        }
        if s.wholeMatch(of: /(?:(?:сделай |поставь )?яркость (?:на )?(?:половину|половина|половинку)|яркость наполовину)/) != nil {
            return plan(raw, "bright.set", OpCall("bright.set", ["value":"50"]), "Яркость 50%")
        }
        if s == "я почти ничего не слышу" {
            return plan(raw, "vol.up", OpCall("vol.change", ["delta":"10"]), "Громче")
        }
        if let dir = s.wholeMatch(of: /(?:прокрути|пролистай|листни) (?:немного |чуть-чуть |чуть )?(вниз|вверх)/) {
            return plan(raw, "keys.scroll", OpCall("keys.scroll", ["dir":dir.1 == "вниз" ? "down" : "up", "unit":"page"]), "Прокрутить")
        }
        if let timer = s.wholeMatch(of: /(?:(?:поставь|заведи|установи|запусти) )?(?:мне )?таймер (?:на )?(?:час|ча|один час|1 час) (.+?)(?: минут[уы]?)?/),
           let minutes = SpokenReminder.number(String(timer.1)), (1...59).contains(minutes) {
            return plan(raw, "timer.start", OpCall("timer.start", ["seconds":"\((60 + minutes) * 60)","unit":"мин"]),
                        "Таймер · 1 ч \(minutes) мин")
        }
        if let match = s.wholeMatch(of: /(?:поставь |установи |запусти |включи )?(?:мне )?(?:мини-)?таймер (?:минут )?(?:на )?(.+)/),
           let minutes = SpokenReminder.number(String(match.1)), (1...1440).contains(minutes) {
            return plan(raw, "timer.start", OpCall("timer.start", ["seconds":"\(minutes * 60)", "unit":"мин"]),
                        "Таймер · \(minutes) мин")
        }
        // The recognizer sometimes drops the final consonant between two numbers.
        if let m = s.wholeMatch(of: /(?:посчитай|сколько будет) (\d{1,10}) плю (\d{1,10})/) {
            return plan(raw, "calc.eval", OpCall("calc.eval", ["expr":"\(m.1) плюс \(m.2)"]), "Считаю")
        }
        if let event = SpokenReminder.calendarPlan(raw) { return event }
        if let reminder = SpokenReminder.plan(raw) { return reminder }
        if s.wholeMatch(of: /(?:(?:ну|давай|короче|слушай|слышь|чуть|чуть-чуть|чуток|немного|чутка|че|че-то|чет[оь]?|чот|что-то|еще|сделай|звук|на пару делений|пожалуйста) )*(?:громковато|потише|тише|погромче|громче|тиховато)/) != nil {
            let down = s.hasSuffix("громковато") || s.hasSuffix("тише")
            let small = s.contains("чут") || s.contains("немного")
            let delta = (down ? -1 : 1) * (small ? 5 : 10)
            return plan(raw, down ? "vol.down" : "vol.up", OpCall("vol.change", ["delta":"\(delta)"]), down ? "Тише" : "Громче")
        }
        if s.wholeMatch(of: /(?:чет[оь]?|че-то|чот|что-то|чуть|очень) темновато/) != nil {
            return plan(raw, "bright.up", OpCall("bright.change", ["delta":"10"]), "Ярче")
        }
        if let p = schedule(raw) { return p }
        return weather(raw, tables: tables)
    }

    static func schedule(_ raw: String, fallback: String = "today", previousMode: String? = nil) -> ExecutionPlan? {
        let s = clean(raw)
        let words = SpokenDay.tokens(s)
        let dates = words.compactMap { days[$0] }
        guard dates.count <= 1 else { return nil }
        let date = dates.first
        guard date != nil || s.contains("планам") || s.contains("свобод") || s.contains("окна") else { return nil }
        let core = words.filter { days[$0] == nil && !["а","и","на","скажи","покажи","мне","пожалуйста"].contains($0) }.joined(separator: " ")
        let mode: String
        let afternoon = ["после обеда свободен","после обеда свободна","я после обеда свободен","я после обеда свободна","когда я свободен после обеда","после обеда я свободен"].contains(core)
        switch core {
        case _ where afternoon: mode = "free"
        case "что там у меня", "что у меня", "какие у меня встречи", "какие встречи", "какая у меня встреча", "какая встреча", "какое расписание", "какое у меня расписание", "во сколько встреча", "во сколько у меня встреча", "есть у меня встречи", "у меня есть встречи", "что у меня запланировано", "мой график", "мое расписание", "расписание", "что по планам", "что у меня по планам", "какие планы", "планы", "что у меня в планах", "что у меня в календаре", "что в календаре", "по планам", "какие у меня планы":
            mode = "all"
        case "когда у меня есть свободное время", "когда есть свободное время", "есть свободное время", "когда у меня свободное время", "когда я свободен", "когда я свободна", "сколько у меня свободного времени", "сколько свободного времени", "свободное время", "когда свободен", "окна", "когда у меня окна", "какие у меня окна":
            mode = "free"
        case "" where date != nil && previousMode != nil: mode = previousMode ?? "all"
        default: return nil
        }
        let day = date ?? fallback
        var args = ["day":day, "mode":mode]
        if afternoon { args["part"] = "afternoon" }
        return plan(raw, mode == "free" ? "schedule.free_time" : "schedule." + day,
                    OpCall("schedule.read", args), "Расписание")
    }

    static func weather(_ raw: String, tables: LibraryTables, previous: OpCall? = nil) -> ExecutionPlan? {
        let s = clean(raw)
        guard previous != nil || s.contains("погод") || s.contains("дожд") || s.contains("зонт") || s.contains("прогноз") || s.contains("холодно") || s.contains("куртк") else { return nil }
        var words = SpokenDay.tokens(s)
        var city: String?
        if let index = words.firstIndex(where: { $0 == "в" || $0 == "во" }), index + 1 < words.count {
            for length in [2,1] where index + length < words.count {
                let range = (index + 1)...(index + length)
                let name = words[range].joined(separator: " ")
                if let found = FollowUpResolver.resolveCityName(name, tables: tables) {
                    city = found
                    words.removeSubrange(index...range.upperBound)
                    break
                }
            }
        }
        let dates = words.compactMap { days[$0] }
        let periods = words.compactMap { parts[$0] }
        guard dates.count <= 1, periods.count <= 1 else { return nil }
        let core = words.filter { days[$0] == nil && parts[$0] == nil &&
            !["а","и","ну","на","мне","пожалуйста","там","сейчас","ли","то","все-таки"].contains($0) }.joined(separator: " ")
        let focus: String
        switch core {
        case "какая погода", "погода", "погоду", "покажи погоду", "какая будет погода", "какая погода будет", "скажи погоду", "прогноз", "прогноз погоды", "что с погодой", "какой прогноз": focus = "summary"
        case "дождь", "дождь будет", "будет дождь", "осадки", "будут осадки", "снег", "будет снег": focus = "rain"
        case "брать зонт", "нужен зонт", "зонт нужен", "зонт брать", "взять зонт", "зонт", "стоит брать зонт": focus = "umbrella"
        case "куртку брать", "брать куртку", "нужна куртка", "куртка нужна", "куртку надеть", "холодно", "холодно будет", "будет холодно", "тепло", "холодно на улице": focus = "cold"
        case "", "как", "что", "будет":
            guard let previous, city != nil || !dates.isEmpty || !periods.isEmpty else { return nil }
            focus = previous["focus"] ?? "summary"
        default: return nil
        }
        guard previous != nil || !dates.isEmpty || !periods.isEmpty || city != nil || s.contains("куртк") else { return nil }
        let day = dates.first ?? previous?["day"] ?? "today"
        let oldPart = previous?["part"]
        let part = periods.first ?? (oldPart == "now" ? nil : oldPart) ?? (day == "today" && focus == "summary" ? "now" : "all")
        let location = city ?? previous?["city"] ?? ""
        return plan(raw, previous == nil ? "web.weather" : "followup.weather",
                    OpCall("weather.get", ["day":day,"part":part,"city":location,"focus":focus]), "Погода · \(location)")
    }
}
