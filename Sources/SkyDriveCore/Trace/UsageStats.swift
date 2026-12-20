import Foundation

/// «Сегодня: 42 команды · 36 на Mac · 6 через Groq»: how much of the day ran locally and how much went to a service.
/// Counted per day in the user defaults; no command text is kept, only numbers.
public struct UsageDay: Sendable, Equatable, Codable {
    public var local = 0
    /// Commands that needed a model, by service name.
    public var viaModel: [String: Int] = [:]
    public init() {}

    public var total: Int { local + viaModel.values.reduce(0, +) }
}

public enum UsageStats {
    static func key(_ day: Date, calendar: Calendar = .current) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: day)
        return String(format: "skydrive.usage.%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    public static func today(defaults d: UserDefaults = .standard, now: Date = Date()) -> UsageDay {
        guard let data = d.data(forKey: key(now)), let day = try? JSONDecoder().decode(UsageDay.self, from: data) else { return UsageDay() }
        return day
    }

    /// One finished command. `service` is the name of the service the model call went to, nil for a local one.
    public static func record(service: String?, defaults d: UserDefaults = .standard, now: Date = Date()) {
        var day = today(defaults: d, now: now)
        if let service, !service.isEmpty { day.viaModel[service, default: 0] += 1 } else { day.local += 1 }
        if let data = try? JSONEncoder().encode(day) { d.set(data, forKey: key(now)) }
        // Older days are not needed: keep a week.
        for back in 8...12 {
            if let old = Calendar.current.date(byAdding: .day, value: -back, to: now) { d.removeObject(forKey: key(old)) }
        }
    }

    /// The service name inside a model-call trace line: «turn 1 Groq meta-llama/llama-4-scout fast» → «Groq».
    public static func serviceName(fromModelCallDetail detail: String) -> String? {
        let words = detail.split(separator: " ").map(String.init)
        guard words.count >= 4, words[0] == "turn" else { return nil }
        let name = words[2..<(words.count - 2)].joined(separator: " ")
        return name.isEmpty ? nil : name
    }

    /// «Сегодня: 42 команды · 36 на Mac · 6 через Groq». nil when nothing ran yet.
    public static func summary(_ day: UsageDay) -> String? {
        guard day.total > 0 else { return nil }
        func plural(_ n: Int) -> String {
            let m10 = n % 10, m100 = n % 100
            if m10 == 1, m100 != 11 { return "команда" }
            if (2...4).contains(m10), !(12...14).contains(m100) { return "команды" }
            return "команд"
        }
        var parts = ["Сегодня: \(day.total) \(plural(day.total))"]
        if day.local > 0 { parts.append("\(day.local) на Mac") }
        for (name, n) in day.viaModel.sorted(by: { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }) {
            parts.append("\(n) через \(name)")
        }
        return parts.joined(separator: " · ")
    }
}
