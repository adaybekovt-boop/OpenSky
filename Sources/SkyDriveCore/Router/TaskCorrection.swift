import Foundation

/// «Открой браузер, найди билеты в Алматы» … then, as a new phrase, «хотя нет, лучше в Астану»: the new words change the task
/// that is running, they are not a task of their own. The two become one request for the model: the task and its correction.
public enum TaskCorrection {
    /// How long after a task a correction still refers to it.
    public static let window: TimeInterval = 120

    static let markers = ["хотя нет", "нет, лучше", "нет лучше", "а лучше", "лучше всё-таки", "лучше все-таки", "вернее", "точнее",
                          "не, лучше", "ой, лучше", "стоп, лучше", "я передумал", "я передумала", "передумал", "передумала",
                          "поправка", "исправь:", "actually", "no, better", "no wait"]

    /// The words after the correction marker, when `text` starts with one (nil otherwise, or when nothing follows it).
    public static func correction(in text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = t.lowercased()
        for m in markers.sorted(by: { $0.count > $1.count }) where lower.hasPrefix(m) {
            let rest = String(t.dropFirst(m.count)).trimmingCharacters(in: CharacterSet(charactersIn: " ,.:;—–-…!").union(.whitespacesAndNewlines))
            return rest.isEmpty ? nil : rest
        }
        return nil
    }

    /// The task with its correction, for a correction said within `window` of the task; nil when `text` is a task of its own.
    public static func merge(previous: String?, at: Date?, new text: String, now: Date = Date()) -> String? {
        guard let previous, let at, now.timeIntervalSince(at) < window, let fix = correction(in: text) else { return nil }
        let base = previous.trimmingCharacters(in: CharacterSet(charactersIn: " .!?…").union(.whitespacesAndNewlines))
        guard !base.isEmpty else { return nil }
        return "\(base). Поправка пользователя: \(fix)"
    }
}
