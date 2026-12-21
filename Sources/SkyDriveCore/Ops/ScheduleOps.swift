import Foundation

// MARK: - Schedule data models & pure analyzer

public struct ScheduleEvent: Sendable, Equatable {
    public let title: String
    public let start: Date
    public let end: Date
    public let isAllDay: Bool
    public let calendar: String

    public init(title: String, start: Date, end: Date, isAllDay: Bool = false, calendar: String = "") {
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
        self.calendar = calendar
    }
}

public struct ScheduleReminder: Sendable, Equatable {
    public let title: String
    public let due: Date?

    public init(title: String, due: Date? = nil) {
        self.title = title
        self.due = due
    }
}

public enum ScheduleAnalyzer {
    /// Summarizes events and reminders for `day` (`today`, `tomorrow`, `week`) in natural Russian.
    public static func summarize(
        events: [ScheduleEvent],
        reminders: [ScheduleReminder],
        day: String,
        mode: String,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> String {
        if mode == "free" {
            return freeTimeSummary(events: events, day: day, now: now, calendar: calendar)
        }
        let sorted = events.sorted { $0.start < $1.start }
        let label = SpokenDay.label(day)

        if mode == "reminders" {
            if reminders.isEmpty { return "Активных напоминаний нет." }
            let list = reminders.prefix(6).map(\.title).joined(separator: "; ")
            let more = reminders.count > 6 ? " и ещё \(reminders.count - 6)" : ""
            return "Напоминания (\(reminders.count)): \(list)\(more)."
        }

        var parts: [String] = []
        if sorted.isEmpty {
            parts.append("\(label) в календаре пусто.")
        } else {
            let tf = DateFormatter()
            tf.locale = Locale(identifier: "ru_RU")
            tf.timeZone = calendar.timeZone
            tf.dateFormat = ["week","weekend"].contains(day) ? "EEE HH:mm" : "HH:mm"
            let items = sorted.prefix(6).map { ev -> String in
                if ev.isAllDay { return "\(ev.title) (весь день)" }
                return "\(tf.string(from: ev.start)) \(ev.title)"
            }
            let more = sorted.count > 6 ? " и ещё \(sorted.count - 6)" : ""
            parts.append("\(label) \(countWord(sorted.count, one: "событие", few: "события", many: "событий")): \(items.joined(separator: ", "))\(more).")
        }
        if !reminders.isEmpty {
            let rItems = reminders.prefix(4).map(\.title).joined(separator: ", ")
            let rMore = reminders.count > 4 ? " и ещё \(reminders.count - 4)" : ""
            parts.append("Напоминания: \(rItems)\(rMore).")
        }
        return parts.joined(separator: " ")
    }

    static func range(for day: String, now: Date, calendar: Calendar) -> (offset: Int, length: Int) {
        switch day {
        case "tomorrow": return (1,1)
        case "day_after": return (2,1)
        case "week": return (0,7)
        case "weekend":
            let weekday = calendar.component(.weekday, from: now)
            return weekday == 1 ? (0,1) : (7 - weekday,2)
        default: return (SpokenDay.offset(day, now: now, calendar: calendar),1)
        }
    }

    /// Computes free time slots and total free duration between active hours (default 09:00–21:00, starting from `now` for today).
    public static func freeTimeSummary(
        events: [ScheduleEvent],
        day: String,
        now: Date = Date(),
        calendar: Calendar = .current,
        dayStartHour: Int = 9,
        dayEndHour: Int = 21
    ) -> String {
        let period = range(for: day, now: now, calendar: calendar)
        if period.length > 1 || day == "weekend" {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "ru_RU")
            formatter.calendar = calendar
            formatter.timeZone = calendar.timeZone
            formatter.dateFormat = "EEE d MMM"
            return (period.offset..<(period.offset + period.length)).compactMap { delta -> String? in
                guard let date = calendar.date(byAdding: .day, value: delta, to: now) else { return nil }
                let start = delta == 0 ? now : calendar.startOfDay(for: date)
                let line = freeTimeSummary(events: events, day: "today", now: start, calendar: calendar,
                                           dayStartHour: dayStartHour, dayEndHour: dayEndHour)
                return line.replacingOccurrences(of: "Сегодня", with: formatter.string(from: date))
            }.joined(separator: "\n")
        }
        let targetDate = calendar.date(byAdding: .day, value: period.offset, to: now) ?? now
        let startOfDay = calendar.startOfDay(for: targetDate)
        guard let windowStartBase = calendar.date(bySettingHour: dayStartHour, minute: 0, second: 0, of: startOfDay),
              let windowEnd = calendar.date(bySettingHour: dayEndHour, minute: 0, second: 0, of: startOfDay) else {
            return "Не удалось посчитать свободное время."
        }
        let windowStart = period.offset == 0 ? max(windowStartBase, now) : windowStartBase
        let label = SpokenDay.label(day)
        guard windowStart < windowEnd else {
            return "\(label) период до \(dayEndHour):00 уже закончился."
        }

        // Merge busy intervals clipped to [windowStart, windowEnd]
        let busy = events
            .filter { $0.end > windowStart && $0.start < windowEnd }
            .map { (max($0.start, windowStart), min($0.end, windowEnd)) }
            .sorted { $0.0 < $1.0 }

        var merged: [(Date, Date)] = []
        for interval in busy {
            if let last = merged.last, interval.0 <= last.1 {
                merged[merged.count - 1] = (last.0, max(last.1, interval.1))
            } else {
                merged.append(interval)
            }
        }

        var free: [(Date, Date)] = []
        var cursor = windowStart
        for b in merged {
            if b.0.timeIntervalSince(cursor) >= 15 * 60 { free.append((cursor, b.0)) }
            cursor = max(cursor, b.1)
        }
        if windowEnd.timeIntervalSince(cursor) >= 15 * 60 { free.append((cursor, windowEnd)) }

        let totalSec = Int(free.reduce(0.0) { $0 + $1.1.timeIntervalSince($1.0) })
        if totalSec < 15 * 60 {
            return "\(label) плотный график — заметных свободных окон до \(dayEndHour):00 нет."
        }
        let tf = DateFormatter()
        tf.locale = Locale(identifier: "ru_RU")
        tf.timeZone = calendar.timeZone
        tf.dateFormat = "HH:mm"
        let slots = free.prefix(4).map { "\(tf.string(from: $0.0))–\(tf.string(from: $0.1))" }.joined(separator: ", ")
        return "\(label) свободно \(formatHoursMinutes(totalSec)): \(slots)."
    }

    public static func modelDetail(events: [ScheduleEvent], reminders: [ScheduleReminder], day: String, calendar: Calendar = .current) -> String {
        let tf = DateFormatter()
        tf.locale = Locale(identifier: "ru_RU")
        tf.timeZone = calendar.timeZone
        tf.dateFormat = "yyyy-MM-dd HH:mm"
        var lines: [String] = ["Период: \(day)"]
        if events.isEmpty {
            lines.append("События: нет")
        } else {
            lines.append("События:")
            for e in events.sorted(by: { $0.start < $1.start }).prefix(20) {
                let time = e.isAllDay ? "весь день" : "\(tf.string(from: e.start))–\(tf.string(from: e.end))"
                lines.append("- \(time): \(e.title)" + (e.calendar.isEmpty ? "" : " [\(e.calendar)]"))
            }
        }
        if !reminders.isEmpty {
            lines.append("Напоминания:")
            for r in reminders.prefix(15) {
                let due = r.due.map { " (до \(tf.string(from: $0)))" } ?? ""
                lines.append("- \(r.title)\(due)")
            }
        }
        return lines.joined(separator: "\n")
    }

    /// Parses delimited lines emitted by our AppleScript reader.
    static func parseEvents(_ raw: String) -> [ScheduleEvent] {
        let us = Character(UnicodeScalar(31))
        var out: [ScheduleEvent] = []
        for line in raw.split(separator: "\n") {
            let cols = line.split(separator: us, omittingEmptySubsequences: false).map(String.init)
            guard cols.count >= 4,
                  let sSec = Double(cols[1].trimmingCharacters(in: .whitespaces)),
                  let eSec = Double(cols[2].trimmingCharacters(in: .whitespaces)) else { continue }
            let title = cols[0].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let allDay = cols[3].trimmingCharacters(in: .whitespaces).lowercased() == "true"
            let cal = cols.count > 4 ? cols[4].trimmingCharacters(in: .whitespacesAndNewlines) : ""
            out.append(ScheduleEvent(
                title: title,
                start: Date(timeIntervalSince1970: sSec),
                end: Date(timeIntervalSince1970: max(sSec, eSec)),
                isAllDay: allDay,
                calendar: cal
            ))
        }
        return out
    }

    static func parseReminders(_ raw: String) -> [ScheduleReminder] {
        let us = Character(UnicodeScalar(31))
        var out: [ScheduleReminder] = []
        for line in raw.split(separator: "\n") {
            let cols = line.split(separator: us, omittingEmptySubsequences: false).map(String.init)
            guard let first = cols.first else { continue }
            let title = first.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let due = cols.count > 1 ? Double(cols[1].trimmingCharacters(in: .whitespaces)).map { Date(timeIntervalSince1970: $0) } : nil
            out.append(ScheduleReminder(title: title, due: due))
        }
        return out
    }

    private static func formatHoursMinutes(_ seconds: Int) -> String {
        let mins = seconds / 60
        let h = mins / 60
        let m = mins % 60
        if h > 0 && m > 0 { return "\(h) ч \(m) мин" }
        if h > 0 { return "\(h) ч" }
        return "\(m) мин"
    }

    private static func countWord(_ n: Int, one: String, few: String, many: String) -> String {
        let m100 = n % 100, m10 = n % 10
        if (11...19).contains(m100) { return "\(n) \(many)" }
        if m10 == 1 { return "\(n) \(one)" }
        if (2...4).contains(m10) { return "\(n) \(few)" }
        return "\(n) \(many)"
    }
}

// MARK: - ScheduleOps handler

struct ScheduleOps: OperationHandler {
    let ops = ["schedule.read"]

    func tier(of op: OpCall) -> HandTier { .appScript }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        let day = (op.args["day"] ?? "today").lowercased()
        let mode = (op.args["mode"] ?? "all").lowercased()
        let now = Date()
        let calendar = Calendar.current
        let (offsetDays, spanDays) = ScheduleAnalyzer.range(for: day, now: now, calendar: calendar)
        let midnight = calendar.startOfDay(for: now)
        guard let start = calendar.date(byAdding: .day, value: offsetDays, to: midnight),
              let end = calendar.date(byAdding: .day, value: spanDays, to: start) else {
            throw HandError.actionFailed("Не удалось определить даты.")
        }
        // AppleScript dates are local. Avoid locale-specific date literals and epoch offsets.
        let interval = """
        set baseDate to current date
        set time of baseDate to 0
        set startDay to baseDate + \(Int(start.timeIntervalSince(midnight)))
        set endDay to baseDate + \(Int(end.timeIntervalSince(midnight)))
        set baseSeconds to \(Int(midnight.timeIntervalSince1970))
        """

        var events: [ScheduleEvent] = []
        var reminders: [ScheduleReminder] = []
        var accessIssues: [String] = []

        if mode != "reminders" {
            let calScript = """
            \(interval)
            set us to ASCII character 31
            set out to ""
            tell application "Calendar"
              repeat with c in calendars
                set calName to name of c
                try
                  set evs to (every event of c whose end date > startDay and start date < endDay)
                  repeat with e in evs
                    set sVal to (baseSeconds + ((start date of e) - baseDate)) as integer
                    set eVal to (baseSeconds + ((end date of e) - baseDate)) as integer
                    set ad to allday event of e
                    set out to out & (summary of e) & us & sVal & us & eVal & us & ad & us & calName & linefeed
                  end repeat
                end try
              end repeat
            end tell
            return out
            """
            do {
                let raw = try await ctx.hands.script.runSource(calScript, onFirstAction: nil)
                events = ScheduleAnalyzer.parseEvents(raw)
            } catch {
                accessIssues.append("Календарь")
            }
        }

        if mode != "free" {
            let remScript = """
            \(interval)
            set us to ASCII character 31
            set out to ""
            tell application "Reminders"
              set itemsList to (reminders whose completed is false\(mode == "reminders" ? "" : " and due date >= startDay and due date < endDay"))
              set lim to 0
              repeat with r in itemsList
                set lim to lim + 1
                if lim > 15 then exit repeat
                set dStr to ""
                try
                  set dd to due date of r
                  if dd is not missing value then set dStr to (((baseSeconds + (dd - baseDate)) as integer) as text)
                end try
                set out to out & (name of r) & us & dStr & linefeed
              end repeat
            end tell
            return out
            """
            do {
                let raw = try await ctx.hands.script.runSource(remScript, onFirstAction: nil)
                reminders = ScheduleAnalyzer.parseReminders(raw)
            } catch {
                accessIssues.append("Напоминания")
            }
        }

        if events.isEmpty && reminders.isEmpty && !accessIssues.isEmpty {
            let msg = "Нет доступа к \(accessIssues.joined(separator: " и ")). Разрешите доступ в Системных настройках → Конфиденциальность → Автоматизация."
            var res = HandActionResult(tier: .appScript, summary: msg, detail: msg, reply: msg)
            res.keepNote = true
            return res
        }

        var reply = ScheduleAnalyzer.summarize(events: events, reminders: reminders, day: day,
                                               mode: accessIssues.contains("Календарь") ? "reminders" : mode, now: now)
        if mode == "free", op["part"] == "afternoon" {
            reply = ScheduleAnalyzer.freeTimeSummary(events: events, day: day, now: now, dayStartHour: 13)
        }
        if !accessIssues.isEmpty { reply += " Нет доступа: " + accessIssues.joined(separator: ", ") + "." }
        let detail = ScheduleAnalyzer.modelDetail(events: events, reminders: reminders, day: day)
        var res = HandActionResult(tier: .appScript, summary: reply, detail: detail, reply: reply)
        res.keepNote = true
        return res
    }
}
