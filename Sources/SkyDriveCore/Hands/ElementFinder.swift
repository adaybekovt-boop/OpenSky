import Foundation

/// «нажми Отправить», click_element(query, role): which element of the window is meant. Decided locally, in one go;
/// the model is asked again only when two or more elements fit equally well.
public enum ElementFinder {
    public enum Decision: Sendable, Equatable {
        case unique(Int)
        /// Several fit about as well: their refs, best first. The live snapshot holds them, so `click(@N)` works next.
        case ambiguous([Int])
        case none
    }

    /// Lowercased, ё → е, punctuation to spaces, single spaces.
    public static func normalize(_ s: String) -> String {
        let lowered = s.lowercased().replacingOccurrences(of: "ё", with: "е")
        let cleaned = String(lowered.map { $0.isLetter || $0.isNumber ? $0 : " " })
        return cleaned.split(separator: " ").joined(separator: " ")
    }

    /// How well a title fits the query, 0…1.
    public static func score(query: String, title: String) -> Double {
        let q = normalize(query), t = normalize(title)
        guard !q.isEmpty, !t.isEmpty else { return 0 }
        if q == t { return 1 }
        let qw = q.split(separator: " ").map(String.init), tw = t.split(separator: " ").map(String.init)
        if t.hasPrefix(q + " ") || t.hasSuffix(" " + q) || t.contains(" " + q + " ") { return 0.92 }
        if t.hasPrefix(q) { return 0.88 }
        if t.contains(q) { return 0.84 }
        // Every query word starts some title word («отпр сообщ» → «Отправить сообщение»), with Russian endings cut.
        func stem(_ w: String) -> String { w.count > 5 ? String(w.prefix(w.count - 2)) : w }
        let hits = qw.filter { w in tw.contains { $0.hasPrefix(stem(w)) || stem($0) == stem(w) } }
        if !qw.isEmpty, hits.count == qw.count { return 0.8 - 0.02 * Double(max(0, tw.count - qw.count)) }
        if hits.count > 0 { return 0.5 * Double(hits.count) / Double(qw.count) }
        return 0
    }

    /// AX roles that a spoken role word stands for.
    static let roleWords: [(words: [String], roles: Set<String>)] = [
        (["button", "кнопка", "кнопку", "кнопке"], ["AXButton", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle"]),
        (["field", "поле", "input", "textfield", "search", "поиск", "строка"], ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField"]),
        (["link", "ссылка", "ссылку"], ["AXLink"]),
        (["tab", "вкладка", "вкладку"], ["AXTab", "AXRadioButton"]),
        (["checkbox", "флажок", "галочка", "галочку", "switch", "переключатель"], ["AXCheckBox", "AXSwitch", "AXToggle"]),
        (["menu", "меню", "пункт"], ["AXMenuItem", "AXMenuBarItem", "AXMenuButton"]),
        (["row", "строку", "item", "элемент"], ["AXRow", "AXCell", "AXStaticText"]),
    ]

    static func roles(for word: String) -> Set<String>? {
        let w = normalize(word)
        guard !w.isEmpty else { return nil }
        return roleWords.first { $0.words.contains(w) }?.roles
    }

    /// Clicks land on controls before plain text: with no role named, a button beats a label that says the same.
    static func rolePrior(_ axRole: String) -> Double {
        switch axRole {
        case "AXButton", "AXLink", "AXMenuItem", "AXCheckBox", "AXRadioButton", "AXTab", "AXPopUpButton", "AXMenuButton": return 0.05
        case "AXTextField", "AXTextArea", "AXComboBox": return 0.025
        default: return 0
        }
    }

    public static func decide(_ query: String, role: String? = nil, in elements: [SnapshotElement]) -> Decision {
        let wanted = role.flatMap(roles(for:))
        var scored: [(ref: Int, score: Double)] = []
        for e in elements {
            var s = score(query: query, title: e.title)
            guard s >= 0.72 else { continue }
            if let role, !role.isEmpty {
                let fits = wanted?.contains(e.axRole) ?? false || normalize(e.russianRole).contains(normalize(role))
                s += fits ? 0.06 : -0.04
            } else {
                s += rolePrior(e.axRole)
            }
            if e.states.contains(where: { ["недоступна", "недоступно", "disabled", "неактивна"].contains($0.lowercased()) }) { s -= 0.1 }
            scored.append((e.ref, s))
        }
        scored.sort { $0.score != $1.score ? $0.score > $1.score : $0.ref < $1.ref }
        guard let best = scored.first else { return .none }
        let close = scored.filter { best.score - $0.score < 0.02 }
        if close.count == 1 { return .unique(best.ref) }
        return .ambiguous(Array(close.prefix(8).map(\.ref)))
    }
}
