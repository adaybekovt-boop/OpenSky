import Foundation

/// Keep calendar time separate from the title. Resolve relative dates only at execution,
/// since a plan may have been prepared while the user was still talking.
enum SpokenReminder {
    static func number(_ words: String) -> Int? {
        guard !words.contains("%"), !words.contains(":"), !words.contains("."), !words.contains("-") else { return nil }
        let tokens = RuMorph.tokenize(words)
        guard let n = NumberWords.parse(tokens[...]), n.used == tokens.count else { return nil }
        return n.value
    }

    static func clock(_ value: String, period: String?) -> (Int, Int)? {
        let text = value.trimmingCharacters(in: .whitespaces)
        var h: Int
        var m = 0
        if let match = text.wholeMatch(of: /(\d{1,2})[:.](\d{2})/),
           let hour = Int(match.1), let minute = Int(match.2) {
            h = hour
            m = minute
        } else if let half = ["полвосьмого": 7, "полдевятого": 8, "полдесятого": 9, "полодиннадцатого": 10][text] {
            h = half
            m = 30
        } else {
            var parts = text.components(separatedBy: " ")
            guard let first = parts.first, var hour = number(first) else { return nil }
            parts.removeFirst()
            if hour == 20, let next = parts.first, let unit = number(next), (1...3).contains(unit) {
                hour += unit
                parts.removeFirst()
            }
            h = hour
            if !parts.isEmpty {
                guard let minute = number(parts.joined(separator: " ")) else { return nil }
                m = minute
            }
        }
        if ["вечера", "вечером", "дня", "днем"].contains(period ?? ""), (1...11).contains(h) { h += 12 }
        if h == 12 && period == "ночи" { h = 0 }
        guard (0...23).contains(h), (0...59).contains(m) else { return nil }
        return (h, m)
    }

    static func due(_ op: OpCall, now: Date = Date(), calendar: Calendar = .current) -> Date? {
        guard let h = op["hour"].flatMap(Int.init), let m = op["minute"].flatMap(Int.init),
              (0...23).contains(h), (0...59).contains(m) else { return nil }
        let offset = SpokenDay.offset(op["day"] ?? "today", now: now, calendar: calendar)
        guard let day = calendar.date(byAdding: .day, value: offset, to: now),
              let date = calendar.date(bySettingHour: h, minute: m, second: 0, of: day),
              calendar.component(.hour, from: date) == h, calendar.isDate(date, inSameDayAs: day) else { return nil }
        if date > now { return date }
        if let explicit = op["day"] {
            guard SpokenDay.weekdays.contains(explicit) else { return nil }
            return calendar.date(byAdding: .day, value: 7, to: date)
        }
        return calendar.date(byAdding: .day, value: 1, to: date)
    }

    static func isRecall(_ s: String) -> Bool {
        s.firstMatch(of: /^(?:а |ну )?напомни (?:мне )?(?:что|о чем|про что|как|где) (?:я|мы|ты) (?:только что |вчера |раньше )?(?:говорил|сказал|обсуждал|писал|решил|просил|делал|обещал)/) != nil
    }

    // Bound the number vocabulary so a word in the title cannot silently become a minute.
    static let timePattern = SafeRegex.make(pattern: #"(?<!\S)в\s*(\d{1,2}[:.]\d{2}|(?:\d{1,2}|полвосьмого|полдевятого|полдесятого|полодиннадцатого|час|ноль|один|два|три|четыре|пять|шесть|семь|восемь|девять|десять|одиннадцать|двенадцать|тринадцать|четырнадцать|пятнадцать|шестнадцать|семнадцать|восемнадцать|девятнадцать|двадцать)(?:\s+(?:\d{1,2}|ноль|один|два|три|четыре|пять|шесть|семь|восемь|девять|десять|пятнадцать|двадцать|тридцать|сорок|пятьдесят)){0,3})(?=$|[\s,.!?])"#, options: .caseInsensitive)

    static func plan(_ raw: String, inheritedDay: String? = nil) -> ExecutionPlan? {
        guard raw.lowercased().contains("напомни") else { return nil }
        var request = raw
        if let m = raw.wholeMatch(of: /(?i)(\d{1,2}(?:[:.]\d{2})? (?:утра|дня|вечера|ночи))[,\s]+напомни[,\s]+(?:мне[,\s]+)?(.+)/) {
            request = "напомни в \(m.1) \(m.2)"
        }
        if let front = raw.firstMatch(of: /(?i)^\s*((?:(?:сегодня|завтра|послезавтра|утром|вечером|в пятницу) )?в(?: +|(?=\d))[^,]{1,34}?)[,\s]+напомни[ ,]+(?:мне )?(.+)/) {
            request = "напомни " + String(front.1) + " " + String(front.2)
        }
        guard let match = request.firstMatch(of: /(?i)^\s*(?:(?:а|ну|тогда|давай|пожалуйста|короче)[,\s]+)*напомни[,\s]+(?:мне[,\s]+)?(.+)/) else { return nil }
        return timedPlan(raw, body: String(match.1), inheritedDay: inheritedDay)
    }

    /// Use the same time parser for Calendar, both before and after the description.
    /// A missing time is a question. It must never become a meeting one hour from now by accident.
    static func calendarPlan(_ raw: String) -> ExecutionPlan? {
        guard let m = raw.wholeMatch(of: /(?i)\s*(?:(?:а|ну|тогда|давай|пожалуйста|короче)[,\s]+)*(?:создай|добавь|запланируй|назначь|поставь|запиши|занеси|внеси) (?:мне )?(?:(?:новую|новое) )?(встречу|событие|созвон|совещание|мероприятие|в календарь)(?: в календарь)?[,\s]+(.+)/) else { return nil }
        var body = String(m.2).trimmingCharacters(in: CharacterSet(charactersIn: " ,.!?…\n"))
        let s = EverydaySpeech.clean(body)
        if s.contains("через ") || s.contains("спустя ") { return nil }
        if s.firstMatch(of: /(?:^| )(?:следующ\p{L}+|кажд\p{L}+|ежедневно|еженедельно|января|февраля|марта|апреля|мая|июня|июля|августа|сентября|октября|ноября|декабря|числа|число)(?: |$)/) != nil {
            return EverydaySpeech.say(raw, "Уточни дату и время. Например, «В пятницу в десять».")
        }
        body = body.replacingOccurrences(of: #"(?i)\bна (сегодня|завтра|послезавтра)\b"#, with: "$1", options: .regularExpression)
        var duration = "3600"
        if let tail = body.firstMatch(of: /(?i) на ([^,]{1,35})$/) {
            let tokens = RuMorph.tokenize(String(tail.1))
            if let d = SlotResolver.durationCandidates(toks: tokens, start: 0).first, d.length == tokens.count,
               let n = Int(d.binding.value), (60...86400).contains(n) {
                duration = String(n)
                body.removeSubrange(tail.range)
            }
        }
        body = body.replacingOccurrences(of: #"(?i)\bна (?=\d{1,2}(?:[:.]\d{2})?\b|(?:один|два|три|четыре|пять|шесть|семь|восемь|девять|десять|одиннадцать|двенадцать)\b)"#, with: "в ", options: .regularExpression)
        let kind = ["созвон":"Созвон","встречу":"Встреча","совещание":"Совещание","мероприятие":"Мероприятие"][m.1.lowercased()] ?? "Событие"
        return timedPlan(raw, body: body, event: kind, duration: duration)
    }

    private static func timedPlan(_ raw: String, body: String, inheritedDay: String? = nil,
                                  event: String? = nil, duration: String = "3600") -> ExecutionPlan? {
        let trim = CharacterSet(charactersIn: " ,.!?…\n")
        var title = body.trimmingCharacters(in: trim)
        let s = EverydaySpeech.clean(title)
        guard !s.contains("через "), !s.contains("спустя "), !isRecall(EverydaySpeech.clean(raw)) else { return nil }
        var args: [String: String] = [:]
        if let event { args["event"] = event; args["duration"] = duration }
        if let weekday = title.firstMatch(of: /(?i)(?:^|\s)(?:в|во|на) (понедельник|вторник|среду|четверг|пятницу|субботу|воскресенье)\b/) {
            args["day"] = weekday.1.lowercased()
            title.replaceSubrange(weekday.range, with: " ")
        }
        let times = timePattern.matches(in: title, range: NSRange(title.startIndex..., in: title))
        guard times.count <= 1 else { return EverydaySpeech.say(raw, "Назови одно время.") }
        if s.firstMatch(of: /(?:^| )(?:в |во |на )?(?:выходных|выходные)(?: |$)/) != nil {
            return EverydaySpeech.say(raw, "На какой день поставить — субботу или воскресенье?")
        }
        let time = times.first
        let value = time.map { (title as NSString).substring(with: $0.range(at: 1)).lowercased() }
        if let time, let range = Range(time.range, in: title) { title.replaceSubrange(range, with: " ") }
        for word in ["послезавтра","завтра","сегодня","утром","утра","вечером","вечера","дня","днем","ночи","ночью"] {
            let parts = title.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            guard let token = parts.first(where: { $0.lowercased().replacingOccurrences(of: "ё", with: "е") == word }) else { continue }
            if let d = EverydaySpeech.days[word] {
                if args["day"] != nil { return EverydaySpeech.say(raw, "На какой день поставить напоминание?") }
                args["day"] = d
            } else {
                guard value != nil || !["дня","утра","вечера","ночи"].contains(word) else { continue }
                args["period"] = word
            }
            let range = token.startIndex..<token.endIndex
            title.removeSubrange(range)
        }
        guard value != nil || !args.isEmpty else {
            if s.firstMatch(of: /(?:^| )в ?\d/) != nil {
                return EverydaySpeech.say(raw, "Повтори время, например «в 18:30».")
            }
            return nil
        }
        if args["day"] == nil, EverydaySpeech.clean(raw).hasPrefix("тогда "), let inheritedDay, !["week","weekend"].contains(inheritedDay) {
            args["day"] = inheritedDay
        }
        title = title.trimmingCharacters(in: trim).split(whereSeparator: \.isWhitespace).joined(separator: " ")
        if let event {
            if title.isEmpty { title = event }
            else if title.lowercased().hasPrefix("с ") || title.lowercased().hasPrefix("со ") { title = event + " " + title }
        }
        if title.isEmpty {
            if let value, let (h,m) = clock(value == "час" ? "один" : value, period: args["period"]) {
                args["hour"] = String(h)
                args["minute"] = String(m)
            }
            args["pendingSubject"] = "reminders.add"
            args["text"] = "О чём напомнить?"
            return EverydaySpeech.plan(raw, "dialogue.reminderSubject", OpCall("say", args), "О чём напомнить?")
        }
        args["text"] = title
        if let value {
            guard let (hour, minute) = clock(value == "час" ? "один" : value, period: args["period"]) else {
                return ask(raw, args)
            }
            return make(raw, args, hour, minute)
        }
        return ask(raw, args)
    }

    private static func ask(_ raw: String, _ args: [String: String]) -> ExecutionPlan {
        let when = args["period"].map { " \($0)" } ?? ""
        var fields = args
        fields["pendingTitle"] = fields["text"]
        let question = args["event"] != nil ? "Во сколько\(when) поставить «\(args["text"] ?? "")»?" : "Во сколько\(when) напомнить?"
        fields["text"] = question
        return EverydaySpeech.plan(raw, args["event"] == nil ? "dialogue.reminderTime" : "dialogue.eventTime", OpCall("say", fields), question)
    }

    static func answer(_ raw: String, pending: OpCall) -> ExecutionPlan? {
        if pending["pendingSubject"] == "reminders.add" {
            let s = EverydaySpeech.clean(raw)
            if ["отмена","не надо","ничего","отмени","забудь","нет","стоп"].contains(s) {
                return EverydaySpeech.say(raw, "Не сохраняю напоминание.")
            }
            // A fresh command must never be recorded as the answer to the prior question.
            guard !s.isEmpty, s.count <= 220, !raw.contains("?"),
                  s.firstMatch(of: /^(?:давай |мне |а |ну |пожалуйста )*(?:я|напомни|открой|покажи|запусти|поставь|включи|выключи|удали|отправь|прочитай|закрой|сделай|найди|таймер|скажи|что|как|когда|почему|где|сколько|какой|какая|какие|завтра|сегодня|да|нет|в)\b/) == nil
            else { return nil }
            var args = ["text":raw.trimmingCharacters(in: CharacterSet(charactersIn: " .!?…\n"))]
            args["day"] = pending["day"]
            args["period"] = pending["period"]
            if let h = pending["hour"].flatMap(Int.init), let m = pending["minute"].flatMap(Int.init) {
                return make(raw, args, h, m)
            }
            return ask(raw, args)
        }
        guard let title = pending["pendingTitle"] else { return nil }
        var text = EverydaySpeech.clean(raw)
        var day = pending["day"]
        if let date = text.firstMatch(of: /^(?:(?:в|во|на) )?(сегодня|завтра|послезавтра|понедельник|вторник|среду|четверг|пятницу|субботу|воскресенье)\s/) {
            day = EverydaySpeech.days[String(date.1)]
            text.removeSubrange(date.range)
        }
        guard let match = text.wholeMatch(of: /(?:(?:нет|ой|лучше|давай) )*(?:в *)?(.+?)(?: (утра|вечера|дня|ночи|утром|вечером))?/),
              let (h,m) = clock(String(match.1), period: match.2.map(String.init) ?? pending["period"]) else { return nil }
        var args = ["text": title]
        args["day"] = day
        args["event"] = pending["event"]
        args["duration"] = pending["duration"]
        return make(raw, args, h, m)
    }

    private static func make(_ raw: String, _ fields: [String:String], _ hour: Int, _ minute: Int) -> ExecutionPlan {
        var args = fields
        args["hour"] = String(hour)
        args["minute"] = String(minute)
        let time = String(format: "%02d:%02d", hour, minute)
        if let fallback = args.removeValue(forKey: "event") {
            let title = args.removeValue(forKey: "text") ?? fallback
            args["title"] = title
            return EverydaySpeech.plan(raw, "calendar.at", OpCall("calendar.new_event", args), "\(title) · \(time)")
        }
        return EverydaySpeech.plan(raw, "reminders.at", OpCall("reminders.add", args), "Напомнить в \(time) · \(args["text"] ?? "")")
    }
}
