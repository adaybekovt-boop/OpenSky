import Foundation

/// A local calendar day. A cached route keeps the weekday, never a timestamp.
enum SpokenDay {
    static let weekdays = ["воскресенье", "понедельник", "вторник", "среду", "четверг", "пятницу", "субботу"]
    static let names = ["В воскресенье", "В понедельник", "Во вторник", "В среду", "В четверг", "В пятницу", "В субботу"]

    static func offset(_ day: String, now: Date, calendar: Calendar) -> Int {
        if let index = weekdays.firstIndex(of: day) {
            return (index + 8 - calendar.component(.weekday, from: now)) % 7
        }
        switch day {
        case "tomorrow": return 1
        case "day_after": return 2
        default: return 0
        }
    }

    static func label(_ day: String) -> String {
        if let index = weekdays.firstIndex(of: day) { return names[index] }
        return ["tomorrow":"Завтра", "day_after":"Послезавтра", "week":"На ближайшую неделю", "weekend":"На выходных"][day] ?? "Сегодня"
    }

    /// Preserve prepositions in the rest of the phrase, including a city or an app.
    static func tokens(_ text: String) -> [String] {
        var words = text.replacingOccurrences(of: "на этой неделе", with: "на неделю")
            .replacingOccurrences(of: "на эту неделю", with: "на неделю")
            .split(separator: " ").map(String.init)
        while let first = words.first, ["слушай","скажи-ка","короче","слышь","подскажи"].contains(first) {
            words.removeFirst()
        }
        for i in words.indices.reversed() where i > 0 && weekdays.contains(words[i]) && ["в","во"].contains(words[i-1]) {
            words.remove(at: i-1)
        }
        return words
    }
}
