import Foundation

/// The engine's own risk table. Data (library JSON, model output) may declare a risk, but only this table decides,
/// and a declared risk can only ever be raised, never lowered.
public enum RiskTable {
    public static func classify(_ call: OpCall) -> RiskClass {
        switch call.name {
        case "msg.send", "app.force_quit", "win.close_all", "fs.toggle_hidden", "br.window.close":
            return .requiresConfirmation
        case "power.action":
            return ["restart", "shutdown", "logout"].contains(call.args["what"] ?? "lock") ? .requiresConfirmation : .reversible
        case "wifi.set":
            return call.args["state"] == "off" ? .requiresConfirmation : .reversible
        case "text.paste":
            // Pasting is reversible; pressing Return after it sends the text somewhere.
            return call.args["submit"] == "1" ? .requiresConfirmation : .reversible
        case "keys.press":
            return dangerousCombos.contains(normalizeCombo(call.args["combo"] ?? "")) ? .requiresConfirmation : .reversible
        case "fs.empty_trash", "fs.delete_permanently", "fs.format":
            return .forbidden
        default:
            return .reversible
        }
    }

    /// Canonicalizes modifier order and casing so «shift+cmd+q» and «CMD+Q» match the risk table reliably.
    public static func normalizeCombo(_ raw: String) -> String {
        let parts = raw.lowercased()
            .split(separator: "+")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        var mods: Set<String> = []
        var key = ""
        for p in parts {
            switch p {
            case "cmd", "command", "⌘": mods.insert("cmd")
            case "ctrl", "control", "⌃": mods.insert("ctrl")
            case "option", "opt", "alt", "⌥": mods.insert("option")
            case "shift", "⇧": mods.insert("shift")
            case "backspace": key = "delete"
            case "esc": key = "escape"
            default: key = p
            }
        }
        let order = ["ctrl", "option", "shift", "cmd"].filter { mods.contains($0) }
        return (order + (key.isEmpty ? [] : [key])).joined(separator: "+")
    }

    /// Buttons whose label means sending, paying, deleting or giving up unsaved work. Clicking one waits for «да» (or, without
    /// confirmations, for a short pause). Whole words only: «Information» is not «format», «Shared with me» is not «share»,
    /// «Отправленные» (a folder) is not «Отправить», and «Перевести» alone means «translate».
    static let riskyWords: [String: String] = [
        // English: the verb itself.
        "send": "Отправить", "submit": "Отправить", "post": "Опубликовать", "publish": "Опубликовать", "share": "Поделиться",
        "pay": "Оплатить", "buy": "Купить", "purchase": "Купить", "checkout": "Оформить заказ", "transfer": "Перевести деньги",
        "confirm": "Подтвердить", "delete": "Удалить", "remove": "Удалить", "erase": "Стереть", "discard": "Не сохранять",
        "quit": "Выйти", "format": "Форматировать",
        // Russian: the verb and its imperative forms, and the action noun.
        "отправить": "Отправить", "отправь": "Отправить", "отправьте": "Отправить", "отправка": "Отправить", "отправлять": "Отправить",
        "опубликовать": "Опубликовать", "опубликуй": "Опубликовать", "опубликуйте": "Опубликовать", "публикация": "Опубликовать",
        "запостить": "Опубликовать", "запости": "Опубликовать",
        "поделиться": "Поделиться", "поделись": "Поделиться", "поделитесь": "Поделиться",
        "оплатить": "Оплатить", "оплати": "Оплатить", "оплатите": "Оплатить", "оплата": "Оплатить",
        "купить": "Купить", "купи": "Купить", "купите": "Купить", "покупка": "Купить",
        "заказать": "Оформить заказ", "закажи": "Оформить заказ", "закажите": "Оформить заказ",
        "подтвердить": "Подтвердить", "подтверди": "Подтвердить", "подтвердите": "Подтвердить",
        "удалить": "Удалить", "удали": "Удалить", "удалите": "Удалить", "удаление": "Удалить",
        "стереть": "Стереть", "сотри": "Стереть", "сотрите": "Стереть",
        "очистить": "Очистить", "очисти": "Очистить", "очистите": "Очистить",
        "форматировать": "Форматировать", "отформатировать": "Форматировать",
    ]
    static let riskyPhrases: [(phrase: String, what: String)] = [
        ("place order", "Оформить заказ"), ("empty trash", "Очистить корзину"), ("don't save", "Не сохранять"), ("dont save", "Не сохранять"),
        ("log out", "Выйти из аккаунта"), ("sign out", "Выйти из аккаунта"), ("не сохранять", "Не сохранять"),
        ("выйти из", "Выйти из аккаунта"), ("оформить заказ", "Оформить заказ"),
    ]
    /// «Перевести» means money only next to money; alone it is «translate».
    static let moneyWords: Set<String> = ["деньги", "денег", "средства", "сумму", "руб", "рублей", "₽", "$", "тенге", "money", "funds"]

    static func words(_ text: String) -> [String] {
        text.lowercased().split { !($0.isLetter || $0.isNumber || $0 == "'" || $0 == "₽" || $0 == "$") }.map(String.init)
    }

    /// The risk a button label names, in plain words («Отправить»), or nil for a harmless one.
    public static func riskyMeaning(of label: String) -> String? {
        let w = words(label)
        guard !w.isEmpty else { return nil }
        if let hit = w.lazy.compactMap({ riskyWords[$0] }).first { return hit }
        let joined = " " + w.joined(separator: " ") + " "
        if let p = riskyPhrases.first(where: { joined.contains(" " + $0.phrase + " ") || label.lowercased().contains($0.phrase) }) { return p.what }
        if w.contains(where: { $0.hasPrefix("перевест") || $0.hasPrefix("переведи") }), w.contains(where: { moneyWords.contains($0) }) { return "Перевести деньги" }
        return nil
    }

    /// How a question is handled when the person turned confirmations off (the brief's levels):
    /// money is always the person's own decision; sending, publishing and irreversible removal wait a short visible pause that
    /// «Стоп» / Esc cancels; everything else simply goes on.
    public enum AutoLevel: Sendable, Equatable { case go, pause, human }

    public static func autoLevel(for request: ConfirmationRequest) -> AutoLevel {
        let text = ([request.action, request.recipient ?? "", request.detail ?? ""] + request.items).joined(separator: " ").lowercased()
        let human = ["оплат", "купит", "купи ", "оформить заказ", "перевести деньги", "pay", "buy", "purchase", "checkout", "transfer"]
        if human.contains(where: { text.contains($0) }) { return .human }
        let pause = ["отправ", "опублик", "поделит", "удалит", "стерет", "форматир", "не сохран", "send", "post", "publish", "share",
                     "delete", "erase", "format", "уходит наружу", "сообщени", "письм"]
        if pause.contains(where: { text.contains($0) }) { return .pause }
        return .go
    }

    /// A click on a button with a risky label needs confirmation. Returns the request when it does.
    public static func clickRequest(label: String) -> ConfirmationRequest? {
        guard let what = riskyMeaning(of: label) else { return nil }
        return ConfirmationRequest(action: "\(what): «\(label)»")
    }

    /// Canonicalized combos (`ctrl`, `option`, `shift`, `cmd` order) that quit, force-quit, lock, log out or delete.
    static let dangerousCombos: Set<String> = [
        "cmd+q", "shift+cmd+q", "option+cmd+q", "option+shift+cmd+q",
        "ctrl+cmd+q", "option+cmd+escape",
        "cmd+delete", "shift+cmd+delete", "option+shift+cmd+delete",
        // Finder's «Delete Immediately»: no Trash, no way back.
        "option+cmd+delete",
    ]

    public static func combined(_ a: RiskClass, _ b: RiskClass?) -> RiskClass {
        guard let b else { return a }
        func rank(_ r: RiskClass) -> Int { r == .reversible ? 0 : (r == .requiresConfirmation ? 1 : 2) }
        return rank(a) >= rank(b) ? a : b
    }
}
