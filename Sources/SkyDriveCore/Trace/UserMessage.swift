import Foundation

/// What the user reads when something did not work: plain words, no timings, element numbers,
/// operation ids or internal stage names.
public enum UserMessage {
    public static func error(_ raw: String?) -> String {
        var s = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return "Не получилось" }
        if s.contains("Универсальн") && (s.contains("доступ") || s.contains("Accessibility")) {
            return "Нужен Универсальный доступ. Откройте SkyDrive в Dock и разрешите"
        }
        if s.hasPrefix("Выполнение остановлено") { return "Остановлено" }
        if let m = s.range(of: #"не распознана локальным роутером: «([^»]*)»"#, options: .regularExpression) {
            let phrase = s[m].split(separator: "«").last.map { String($0.dropLast()) } ?? ""
            return "Не понял «\(phrase)». Для таких команд нужен ключ Claude"
        }
        let drop = [
            #"\s*\[[^\]]*мс[^\]]*\]"#,                 // timings: [итого 812 мс = VAD 450 + …]
            #"\s*\((?:этап|stage)[^)]*\)"#,           // (этап Brain/ИИ отключён)
            #"@\d+"#,                                  // element refs
            #"\bAX[A-Za-z]+\b"#,                       // AX roles and attributes
            #"\b[a-z]+\.[a-z_]+(?:\.[a-z_]+)*\b"#,     // op ids: keys.click_at, br.tabs.list
            #"\(?\s*-?\d+(?:\.\d+)?\s*[,;×x]\s*-?\d+(?:\.\d+)?\s*\)?"#,  // coordinates and sizes
            #"^(?:Не удалось выполнить действие|HandError|EngineError)[:.]\s*"#,
        ]
        for p in drop { s = s.replacingOccurrences(of: p, with: "", options: .regularExpression) }
        s = s.replacingOccurrences(of: #"\(\s*\)"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\s{2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: " :;,—-").union(.whitespacesAndNewlines))
        guard !s.isEmpty else { return "Не получилось" }
        if s.count > 120 { s = String(s.prefix(118)) + "…" }
        return s.prefix(1).uppercased() + s.dropFirst()
    }
}
