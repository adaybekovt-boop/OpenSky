import Foundation

/// The engine's own risk table. Data (library JSON, model output) may declare a risk, but only this table decides,
/// and a declared risk can only ever be raised, never lowered.
public enum RiskTable {
    public static func classify(_ call: OpCall) -> RiskClass {
        switch call.name {
        case "msg.send", "app.force_quit", "win.close_all", "fs.toggle_hidden", "br.window.close_all":
            return .requiresConfirmation
        case "power.action":
            return ["restart", "shutdown", "logout"].contains(call.args["what"] ?? "lock") ? .requiresConfirmation : .reversible
        case "wifi.set":
            return call.args["state"] == "off" ? .requiresConfirmation : .reversible
        case "keys.press":
            return dangerousCombos.contains(call.args["combo"] ?? "") ? .requiresConfirmation : .reversible
        case "fs.empty_trash", "fs.delete_permanently", "fs.format":
            return .forbidden
        default:
            return .reversible
        }
    }

    /// Buttons whose label means sending, paying, deleting or giving up unsaved work. Clicking one waits for «да».
    /// Matched on word stems so «Отправить», «Отправка» and «Send message» all hit.
    static let riskyLabelStems: [(stem: String, what: String)] = [
        ("отправ", "Отправить"), ("send", "Отправить"), ("submit", "Отправить"), ("post", "Опубликовать"), ("publish", "Опубликовать"),
        ("опублик", "Опубликовать"), ("запостит", "Опубликовать"), ("share", "Поделиться"), ("поделит", "Поделиться"),
        ("оплат", "Оплатить"), ("pay", "Оплатить"), ("купит", "Купить"), ("buy", "Купить"), ("purchase", "Купить"),
        ("checkout", "Оформить заказ"), ("place order", "Оформить заказ"), ("оформит", "Оформить заказ"), ("заказат", "Оформить заказ"),
        ("перевест", "Перевести деньги"), ("transfer", "Перевести деньги"), ("подтверд", "Подтвердить"), ("confirm", "Подтвердить"),
        ("удалит", "Удалить"), ("delete", "Удалить"), ("remove", "Удалить"), ("erase", "Стереть"), ("стерет", "Стереть"),
        ("очистит", "Очистить"), ("empty trash", "Очистить корзину"), ("don't save", "Не сохранять"), ("не сохран", "Не сохранять"),
        ("discard", "Не сохранять"), ("quit", "Выйти"), ("log out", "Выйти из аккаунта"), ("sign out", "Выйти из аккаунта"),
        ("выйти из", "Выйти из аккаунта"), ("форматир", "Форматировать"), ("format", "Форматировать"),
    ]

    /// A click on a button with a risky label needs confirmation. Returns the request when it does.
    public static func clickRequest(label: String) -> ConfirmationRequest? {
        let l = label.lowercased()
        guard !l.isEmpty else { return nil }
        for (stem, what) in riskyLabelStems where l.contains(stem) {
            return ConfirmationRequest(action: "\(what): «\(label)»")
        }
        return nil
    }

    /// Combos that quit, log out or delete.
    static let dangerousCombos: Set<String> = [
        "cmd+q", "cmd+shift+q", "cmd+option+q", "cmd+delete", "cmd+shift+delete", "cmd+option+shift+q",
    ]

    public static func combined(_ a: RiskClass, _ b: RiskClass?) -> RiskClass {
        guard let b else { return a }
        func rank(_ r: RiskClass) -> Int { r == .reversible ? 0 : (r == .requiresConfirmation ? 1 : 2) }
        return rank(a) >= rank(b) ? a : b
    }
}
