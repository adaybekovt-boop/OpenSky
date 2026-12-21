import Foundation

/// Resolves short elliptical follow-ups against the active conversation topic («А завтра?», «А в Алматы?»,
/// «А вечером?», «А зонт нужен?», «А свободное время?»).
/// Deterministic topic continuations run directly in milliseconds (no extra LLM round-trip);
/// open-ended or cross-topic follow-ups return `.deferToModel` so the model continues the conversation with full context.
public enum FollowUpResolver {
    public enum Decision: Sendable {
        /// A deterministic local plan continuing the current topic (e.g. weather tomorrow / another city, schedule tomorrow).
        case plan(ExecutionPlan)
        /// Must go to the model with `<recent_conversation>` (never hijacked by an unrelated local template).
        case deferToModel
        /// Not a follow-up — proceed through ordinary intent routing.
        case none
    }

    private static let conversationalCorrectionRx = SafeRegex.make(
        pattern: #"^(?:не[т]?,?\s+я\s+(?:про\s+другое|не\s+про\s+то|имел|имела|хотел|хотела)|мне\s+это\s+(?:больше\s+)?не\s+нужно|сделай\s+как\s+вчера|а\s+переведи\s+это|переведи\s+это|а\s+объясни|объясни\s+это|тогда\s+)"#,
        options: .caseInsensitive
    )

    public static func resolve(
        _ raw: String,
        topic: ConversationTopic?,
        tables: LibraryTables,
        hasModel: Bool
    ) -> Decision {
        resolve(raw, topic: topic, tables: tables, hasModel: hasModel, last: nil)
    }

    static func resolve(_ raw: String, topic: ConversationTopic?, tables: LibraryTables,
                        hasModel: Bool, last: ConversationMemory.Turn?) -> Decision {
        let s = EverydaySpeech.clean(raw)
        guard !s.isEmpty else { return .none }
        if EverydaySpeech.nonAction(s) { return .plan(EverydaySpeech.say(raw, "Понял, ничего не меняю.")) }
        if SpokenReminder.isRecall(s) { return hasModel ? .deferToModel : .none }
        let recent = last.flatMap { Date().timeIntervalSince($0.at) <= 90 ? $0 : nil }
        if let op = recent?.operation {
            switch op.name {
            case "say":
                if let p = SpokenReminder.answer(raw, pending: op) { return .plan(p) }
            case "vol.change", "bright.change":
                if ["еще","еще раз","еще немного","еще чуть-чуть","еще чуть чуть","еще чуток","чуть-чуть","еще капельку","еще чутка"].contains(s),
                   let delta = op["delta"].flatMap(Int.init) {
                    let step = s == "еще" || s == "еще раз" ? delta : delta.signum() * 5
                    return .plan(EverydaySpeech.plan(raw, "followup.level", OpCall(op.name, ["delta":"\(step)"]), "Ещё на \(abs(step))%"))
                }
            case "timer.start", "timer.adjust":
                if let id = recent?.timerID,
                   let m = s.wholeMatch(of: /(?:добавь|продли|увеличь|накинь|еще|плюс)(?: таймер| его| к таймеру)?(?: еще)? (?:на )?(.+)/) {
                    let quantity = String(m.1)
                    let tokens = RuMorph.tokenize(quantity)
                    let increment: Int?
                    if let d = SlotResolver.durationCandidates(toks: tokens, start: 0).first, d.length == tokens.count {
                        increment = Int(d.binding.value)
                    } else if let n = SpokenReminder.number(quantity), (1...1440).contains(n) {
                        increment = n * 60
                    } else { return .none }
                    if let extra = increment, (1...86400).contains(extra) {
                        let args = ["seconds":"\(extra)", "id":"\(id)", "extend":"1"]
                        return .plan(EverydaySpeech.plan(raw, "followup.timer", OpCall("timer.adjust", args), "Продлить таймер"))
                    }
                }
                if let m = s.wholeMatch(of: /(?:нет |ой |лучше |давай |точнее |поменяй )+(?:лучше )?(?:на )?(.+?)(?: (минуты?|минут|секунды?|секунд|часа?|часов))?/),
                   let n = SpokenReminder.number(String(m.1)), (1...10000).contains(n), let id = recent?.timerID {
                    let unit = m.2.map(String.init) ?? op["unit"] ?? recent?.user.lowercased() ?? ""
                    let scale = unit.contains("сек") ? 1 : unit.contains("час") && !unit.contains("полчас") ? 3600 : 60
                    let args = ["seconds":"\(n * scale)", "id":"\(id)", "unit": scale == 1 ? "сек" : scale == 60 ? "мин" : "час"]
                    return .plan(EverydaySpeech.plan(raw, "followup.timer", OpCall("timer.adjust", args), "Изменить таймер"))
                }
            case "fs.recent":
                if let m = s.wholeMatch(of: /(?:а )?открой (?:мне )?(?:номер )?(\S+)(?: файл| документ)?/),
                   let index = SpokenReminder.number(String(m.1)), let files = recent?.files {
                    guard index > 0, index <= files.count else { return .plan(EverydaySpeech.say(raw, "Такого номера в списке нет.")) }
                    let url = files[index - 1]
                    return .plan(EverydaySpeech.plan(raw, "followup.file", OpCall("fs.open_result", ["path":url.path]), "Открыть \(url.lastPathComponent)"))
                }
            default: break
            }
        }
        let day: Int?
        switch topic {
        case .weather(_, let d), .schedule(let d): day = d
        default: day = nil
        }
        if let p = SpokenReminder.plan(raw, inheritedDay: last?.operation?["day"] ?? day.map(dayString)) { return .plan(p) }
        if conversationalCorrectionRx.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil {
            return hasModel ? .deferToModel : .none
        }
        switch topic {
        case .weather(let city, let d):
            if let p = EverydaySpeech.schedule(raw, fallback: dayString(d)) { return .plan(p) }
            var prev = last?.operation ?? OpCall("weather.get")
            prev.args["city"] = city
            if prev["day"] == nil { prev.args["day"] = dayString(d) }
            if let p = EverydaySpeech.weather(raw, tables: tables, previous: prev) { return .plan(p) }
            if s.hasPrefix("а в ") || s.hasPrefix("а на ") {
                return hasModel ? .deferToModel : .plan(EverydaySpeech.say(raw, "Уточни город или время прогноза."))
            }
        case .schedule(let d):
            if let p = EverydaySpeech.schedule(raw, fallback: last?.operation?["day"] ?? dayString(d),
                                               previousMode: last?.operation?["mode"] ?? "all") { return .plan(p) }
        default: break
        }
        return .none
    }

    static func dayString(_ offset: Int) -> String {
        switch offset {
        case 1: return "tomorrow"
        case 2: return "day_after"
        case -1: return "week"
        default: return "today"
        }
    }

    // A preposition is not evidence of a city. Unknown names can be clarified by the model.
    static func resolveCityName(_ raw: String, tables: LibraryTables) -> String? {
        let norm = raw.lowercased().replacingOccurrences(of: "ё", with: "е").trimmingCharacters(in: .whitespaces)
        guard !norm.isEmpty else { return nil }
        for city in tables.cities {
            if city.display.lowercased().replacingOccurrences(of: "ё", with: "е") == norm
                || city.names.contains(where: { $0.lowercased().replacingOccurrences(of: "ё", with: "е") == norm }) {
                return city.display
            }
        }
        return WeatherLocation.known(raw)?.display
    }
}
