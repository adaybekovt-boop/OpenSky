import Foundation

/// The engine's own risk table. Data (library JSON, model output) may declare a risk, but only this table decides,
/// and a declared risk can only ever be raised, never lowered.
public enum RiskTable {
    public static func classify(_ call: OpCall) -> RiskClass {
        switch call.name {
        case "msg.send", "telegram.send", "fs.trash_selected", "fs.trash_named", "app.force_quit", "win.close_all", "fs.toggle_hidden", "br.window.close":
            return .requiresConfirmation
        case "power.action":
            return ["restart", "shutdown", "logout"].contains(call.args["what"] ?? "lock") ? .requiresConfirmation : .reversible
        case "wifi.set":
            return call.args["state"] == "off" ? .requiresConfirmation : .reversible
        case "text.paste":
            // A draft is reversible. A submit needs the actual focused field,
            // so InputPolicy reviews it at execution time, after navigation.
            return .reversible
        case "keys.press":
            let raw = call.args["combo"] ?? ""
            return deletes(raw) || InputPolicy.isSubmission(call) || dangerousCombos.contains(normalizeCombo(raw))
                ? .requiresConfirmation : .reversible
        case "menu.click":
            let item = call["item"] ?? ""
            if humanOnly(label: item, role: "AXMenuItem", context: "") { return .forbidden }
            return clickRequest(label: item, axRole: "AXMenuItem") == nil ? .reversible : .requiresConfirmation
        case "fs.empty_trash", "fs.delete_permanently", "fs.format":
            return .forbidden
        default:
            return .reversible
        }
    }

    /// Canonicalizes modifier order and casing so «shift+cmd+q» and «CMD+Q» match the risk table reliably.
    public static func normalizeCombo(_ raw: String) -> String {
        let parts = KeyComboAliases.canonical(combo: raw)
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

    static func deletes(_ combo: String) -> Bool {
        guard let key = normalizeCombo(combo).split(separator: "+").last else { return false }
        return key == "delete" || key == "forwarddelete"
    }

    /// Buttons whose label means sending, paying, deleting or giving up unsaved work. Clicking one waits for «да».
    /// Matched on whole words, not substrings: «Отправить» and «Send message» hit, «Отправленные», «Information»,
    /// «Shared with me», «Posts» and «Payments» do not. Each entry is a run of words that must follow each other.
    static let riskyWords: [(words: [String], what: String)] = {
        func many(_ forms: [String], _ what: String) -> [([String], String)] {
            forms.map { ($0.split(separator: " ").map(String.init), what) }
        }
        var entries = many(["отправить", "отправь", "отправьте", "send", "submit"], "Отправить")
        entries += many(["опубликовать", "опубликуй", "опубликуйте", "запостить", "запости", "post", "publish", "repost", "tweet"], "Опубликовать")
        entries += many(["поделиться", "поделись", "поделитесь", "share"], "Поделиться")
        entries += many(["оплатить", "оплати", "оплатите", "pay"], "Оплатить")
        entries += many(["купить", "купи", "купите", "buy", "purchase"], "Купить")
        entries += many(["оформить", "оформи", "заказать", "закажи", "закажите", "checkout", "check out", "place order", "order now"], "Оформить заказ")
        entries += many(["transfer"], "Перевести деньги")
        entries += many(["подтвердить", "подтверди", "подтвердите", "confirm"], "Подтвердить")
        entries += many(["удалить", "удали", "удалите", "delete", "erase", "стереть", "сотри", "сотрите"], "Удалить")
        entries += many(["empty trash", "очистить корзину"], "Очистить корзину")
        entries += many(["не сохранять", "не сохраняй", "don't save", "dont save", "discard", "discard changes"], "Не сохранять")
        entries += many(["quit", "log out", "logout", "sign out", "выйти из"], "Выйти")
        entries += many(["форматировать", "отформатировать", "отформатируй"], "Форматировать")
        return entries
    }()

    /// Words that are dangerous only without a harmless object: «Remove» deletes, «Remove filter» only clears a filter.
    static let clearingWords: Set<String> = ["remove", "очистить", "очисти"]
    static let harmlessObjects: Set<String> = [
        "filter", "filters", "search", "tag", "tags", "highlight", "highlighting", "formatting", "query",
        "фильтр", "фильтры", "фильтра", "поиск", "поиска", "тег", "теги", "метку", "метки", "форматирование", "запрос",
    ]

    /// «Перевести страницу», «перевести на английский» translate; any other «Перевести» (a bank's last button,
    /// «Перевести Анне») may move money and asks.
    static let translateWords: Set<String> = [
        "страницу", "текст", "сайт", "язык", "английский", "русский", "казахский", "немецкий", "французский", "испанский",
        "китайский", "турецкий", "английском", "русском", "translate", "translation",
    ]
    /// Words for money; kept for the card wording and older callers.
    static let transferWords: Set<String> = ["перевести", "переведи", "переведите", "перевод", "перевода"]
    static let moneyWords: Set<String> = [
        "деньги", "денег", "средства", "средств", "сумму", "руб", "рублей", "рубля", "тенге", "доллар", "долларов", "евро",
        "карту", "карты", "счет", "счета", "money", "funds", "bank", "card", "account",
    ]
    static let moneyMarks: [Character] = ["₽", "₸", "$", "€", "£"]

    /// «Format» is the Format menu or a text style unless a disk is named.
    static let diskWords: Set<String> = ["disk", "drive", "volume", "usb", "partition", "диск", "диска", "флешку", "флешка", "том"]

    /// Roles that show or switch a view and never send anything: a tab called «Отправленные», a row in a list, a header.
    /// Groups, plain text and images stay checked: web apps make buttons out of them.
    static let viewRoles: Set<String> = [
        "AXTab", "AXTabGroup", "AXRadioButton", "AXHeading", "AXRow", "AXOutline", "AXToolbar",
        "AXTextField", "AXTextArea", "AXSearchField", "AXDisclosureTriangle",
    ]

    /// Lowercased words of a label: letters and digits, «ё» read as «е», apostrophes kept inside a word («don't»).
    static func words(_ label: String) -> [String] {
        var out: [String] = []
        var cur = ""
        for ch in label.lowercased().replacingOccurrences(of: "ё", with: "е").replacingOccurrences(of: "’", with: "'") {
            if ch.isLetter || ch.isNumber || (ch == "'" && !cur.isEmpty) { cur.append(ch) } else if !cur.isEmpty { out.append(cur); cur = "" }
        }
        if !cur.isEmpty { out.append(cur) }
        return out.map { $0.hasSuffix("'") ? String($0.dropLast()) : $0 }
    }

    /// Everything after `verb` is a harmless thing to clear («Remove filter», «Очистить поиск»);
    /// «Delete search history» has a real object after the harmless word and asks.
    static func clearsOnly(_ verb: String, _ ws: [String]) -> Bool {
        guard let i = ws.firstIndex(of: verb), i + 1 < ws.count else { return false }
        let rest = ws[(i + 1)...]
        // «Удалить всё», "Delete all" have no harmless object at all: they ask.
        return rest.contains(where: harmlessObjects.contains)
            && rest.allSatisfy { harmlessObjects.contains($0) || ["all", "все", "всё", "the"].contains($0) }
    }

    static func contains(_ seq: [String], in ws: [String]) -> Bool {
        guard !seq.isEmpty, ws.count >= seq.count else { return false }
        return (0...(ws.count - seq.count)).contains { Array(ws[$0..<($0 + seq.count)]) == seq }
    }

    static let privateWindowRequired = "Не могу подтвердить приватный режим. Открой адрес в приватном окне вручную."

    static func requestsPrivateWindow(_ text: String) -> Bool {
        privateNavigation(words(EverydaySpeech.clean(text))[...])
    }

    /// A private navigation request must stay local until the browser can
    /// establish the requested mode. Quoted message content is not navigation.
    private static func privateNavigation(_ words: ArraySlice<String>) -> Bool {
        let tokens = words.drop { SimpleCommand.fillers.contains($0) || ["можешь", "хочу", "можно", "прошу"].contains($0) }
        guard let first = tokens.first, ["открой", "открыть", "запусти", "покажи", "перейди", "зайди",
            "создай", "включи", "найди", "в", "инкогнито", "open", "go", "visit", "launch", "new",
            "browse", "search", "private", "incognito"].contains(first) || first.hasPrefix("приватн") else { return false }
        var previous = ""
        for word in tokens {
            if ["напиши", "отправь", "набери", "скажи", "write", "send", "type"].contains(word) { break }
            if ["инкогнито", "incognito"].contains(word) { return true }
            if previous.hasPrefix("приватн") || previous.hasPrefix("анонимн") || previous == "private" {
                if word.hasPrefix("окн") || word.hasPrefix("вкладк") || word.hasPrefix("режим") ||
                    ["window", "tab", "mode", "browsing", "browser"].contains(word) { return true }
            }
            previous = word
        }
        return false
    }

    /// Check the person's request independently of a fuzzy match or a model tool.
    /// Only an instruction at the start is authoritative. A title, a quoted message
    /// or a reminder to buy something is not an instruction to make a payment.
    package static func requestRefusal(_ raw: String, action: StepAction? = nil) -> String? {
        if Secrets.redact(raw) != raw || SecretText.mentionsSecret(raw) { return InputPolicy.human }
        let clean = EverydaySpeech.clean(raw)
        let tokens = words(clean).drop(while: { SimpleCommand.fillers.contains($0) || ["можешь", "сейчас", "прошу"].contains($0) })
        guard let head = tokens.first else { return nil }
        if riskyWords.contains(where: { sequence, kind in
            ["Купить", "Оплатить", "Перевести деньги"].contains(kind) && tokens.starts(with: sequence)
        }) || ["заплати", "заплатить", "закажи", "заказать", "checkout"].contains(head) {
            return InputPolicy.human
        }
        if ["внеси", "проведи", "сделай", "оформи", "подтверди", "place"].contains(head),
           tokens.prefix(5).contains(where: { ["платеж", "оплату", "перевод", "заказ", "покупку", "order"].contains($0) }) {
            return InputPolicy.human
        }
        if transferWords.contains(head) || ["спиши", "перечисли"].contains(head) {
            let amount = tokens.contains { $0.first?.isNumber == true } || raw.contains(where: moneyMarks.contains)
            let specifiesLanguage = tokens.contains(where: translateWords.contains)
            if !specifiesLanguage && (tokens.contains(where: moneyWords.contains) || amount) { return InputPolicy.human }
        }
        if let action, privateNavigation(tokens) {
            guard case .op(let op) = action, op.name == "br.window", op["private"] == "1" else {
                return privateWindowRequired
            }
            // Creating an empty window cannot fulfill an instruction to open a destination.
            if (op["url"] ?? "").isEmpty, raw.contains("://") || tokens.contains(where: {
                ["ссылку", "ссылке", "сайт", "адрес", "буфера", "link", "url", "site", "clipboard"].contains($0)
            }) { return privateWindowRequired }
        }
        if case .op(let op) = action, op.name == "power.action",
           clean.firstMatch(of: /(?:^| )(?:через|после|завтра|когда|позже|если|в|at|after|in)\b/) != nil {
            return "Эта команда срабатывает сразу. Отложенное действие не выполнено."
        }
        return nil
    }

    /// A payment or credential action stays with the person even when an approval
    /// provider is configured. A button can be exposed as a web link or group.
    static func humanOnly(label: String, role: String, context: String) -> Bool {
        let ws = words(label)
        if ws.contains(where: { ["пароль", "пароля", "password", "passkey", "pin", "cvv", "cvc", "otp"].contains($0) }) { return true }
        if ["AXTab", "AXTabGroup", "AXHeading"].contains(role) { return false }
        if riskyWords.contains(where: { seq, action in
            ["Купить", "Оплатить", "Оформить заказ", "Перевести деньги"].contains(action) && contains(seq, in: ws)
        }) { return true }
        let money = moneyWords.union(["платеж", "оплата", "оплаты", "банк", "банка", "payment", "checkout", "transfer"])
        let cash = (words(context) + ws).contains(where: money.contains) || (label + context).contains(where: moneyMarks.contains)
        return cash && (ws.contains(where: transferWords.contains) || clickRequest(label: label) != nil)
    }

    /// A click on a button with a risky label needs confirmation. Returns the request when it does.
    /// `axRole` is the element's role when it is known; a tab, a row or a heading never asks.
    public static func clickRequest(label: String, axRole: String? = nil) -> ConfirmationRequest? {
        if let axRole, viewRoles.contains(axRole) { return nil }
        let ws = words(label)
        guard !ws.isEmpty else { return nil }
        func ask(_ what: String) -> ConfirmationRequest { ConfirmationRequest(action: "\(what): «\(label)»") }
        for (seq, what) in riskyWords where contains(seq, in: ws) {
            // «Удалить фильтр» clears a filter; «Удалить историю поиска» still deletes: only the word right after counts.
            if seq.count == 1, ["удалить", "удали", "удалите", "delete"].contains(seq[0]), clearsOnly(seq[0], ws) { continue }
            return ask(what)
        }
        if let verb = ws.first(where: clearingWords.contains), !clearsOnly(verb, ws) { return ask("Удалить") }
        if ws.contains(where: transferWords.contains), !ws.contains(where: translateWords.contains)
            || ws.contains(where: { moneyWords.contains($0) || $0.first?.isNumber == true }) || label.contains(where: moneyMarks.contains) {
            return ask("Перевести деньги")
        }
        if ws.contains("format"), ws.contains(where: diskWords.contains) { return ask("Форматировать") }
        return nil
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
