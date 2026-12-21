import Foundation

/// The words on the button of a card with a list: «Закрыть 8 вкладок», «Закрыть 1 вкладку», «Закрыть 3 окна».
public enum ConfirmationLabels {
    /// The count and its noun in the form Russian wants after a number: 1 вкладку, 2–4 вкладки, 5+ вкладок.
    public static func counted(_ n: Int, one: String, few: String, many: String) -> String {
        let m10 = n % 10, m100 = n % 100
        let form = (m10 == 1 && m100 != 11) ? one : ((2...4).contains(m10) && !(12...14).contains(m100) ? few : many)
        return "\(n) \(form)"
    }

    /// Verb from the first word of the action («Закрыть вкладки: 9» → «Закрыть»), noun from what the action is about.
    public static func primary(action: String, selected n: Int, total: Int) -> String {
        let first = action.split(whereSeparator: { $0.isWhitespace || $0 == ":" }).first.map(String.init) ?? "Подтвердить"
        let verbs = ["Закрыть", "Удалить", "Отправить", "Открыть", "Показать", "Переместить", "Сохранить"]
        let verb = verbs.contains(first) ? first : "Подтвердить"
        let lower = action.lowercased()
        if lower.contains("вкладк") { return "\(verb) \(counted(n, one: "вкладку", few: "вкладки", many: "вкладок"))" }
        if lower.contains("окн") { return "\(verb) \(counted(n, one: "окно", few: "окна", many: "окон"))" }
        return n == total ? verb : "\(verb): \(n) из \(total)"
    }
}
