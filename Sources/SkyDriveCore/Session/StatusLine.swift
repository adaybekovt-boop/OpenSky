import Foundation

/// The status line in plain words: «Готово», «Громкость 30%», «Не понял — попробуйте так: …». Timings stay in the trace.
public enum StatusLine {
    /// Example phrases offered after a miss, with the words they are about.
    public static let examples: [(phrase: String, about: String)] = [
        ("открой Заметки", "открой запусти приложение программу заметки"),
        ("громкость 30", "громкость звук громче тише громко музыка"),
        ("яркость 50", "яркость экран ярче темнее"),
        ("включи тёмную тему", "тема тёмная темная светлая оформление"),
        ("закрой вкладки про YouTube", "вкладки вкладку браузер закрой сайт"),
        ("найди файл договор", "файл документ найди папку"),
        ("найди в Википедии Swift", "найди поиск википедия гугл интернет"),
        ("сделай скриншот", "скриншот снимок экрана"),
        ("поставь таймер на 10 минут", "таймер минут напомни будильник"),
        ("выключи Wi-Fi", "wifi вайфай интернет сеть"),
        ("скопируй ссылку на вкладку", "ссылку ссылка скопируй буфер"),
        ("отмени", "отмени верни назад было"),
    ]

    /// Two phrases that are close to what was said, or the two most common ones.
    public static func suggestions(for text: String, k: Int = 2) -> [String] {
        let commands = examples.map { PromptSlicer.Command(id: $0.phrase, title: $0.phrase, phrases: [$0.about]) }
        var out = PromptSlicer.topCommands(for: text, in: commands, k: k).filter { id in examples.contains { $0.phrase == id } }
        for e in examples where out.count < k && !out.contains(e.phrase) { out.append(e.phrase) }
        return Array(out.prefix(k))
    }

    /// The line for a finished command.
    public static func text(for trace: CommandTrace) -> String {
        switch trace.status {
        case .succeeded:
            let s = (trace.outputSummary ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            return s.isEmpty || s.count > 120 ? "Готово" : s
        case .requiresConfirmation:
            return "Нужно ваше «да»" + (trace.outputSummary.map { ": \($0)" } ?? "")
        case .cancelled:
            let s = trace.outputSummary ?? ""
            if s.hasPrefix("Не подтверждено") { return "Не стал: вы не подтвердили" }
            if s == "Команда отменена" { return "Отменено" }
            return "Остановлено"
        case .failed, .running:
            let raw = trace.errorMessage ?? ""
            if raw.hasPrefix("Не понял команду") {
                let tips = suggestions(for: trace.inputText).map { "«\($0)»" }.joined(separator: " или ")
                return "Не понял — попробуйте так: \(tips)"
            }
            return UserMessage.error(raw)
        }
    }
}
