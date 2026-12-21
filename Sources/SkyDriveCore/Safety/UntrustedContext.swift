import Foundation

// MARK: - Untrusted Context Firewall

/// What a run has read from places a third party can write to (a web page, a chat, the clipboard, the screen).
/// After such a read, the model may have been told what to do by that text, not by the user. From then on,
/// anything that carries data out of the Mac waits for an explicit «да» that shows the exact place and text.
public struct TaintState: Sendable, Equatable {
    /// What was read, in words, in the order it was read («содержимое окна», «буфер обмена»).
    public private(set) var sources: [String] = []
    /// The last text this run typed or pasted without sending: a Return or a click right after it may send it.
    public private(set) var composedText: String?

    public init(sources: [String] = []) {
        for s in sources { mark(s) }
    }

    public var isTainted: Bool { !sources.isEmpty }

    public mutating func mark(_ source: String) {
        if !sources.contains(source) { sources.append(source) }
    }

    /// Called after a step finished well.
    public mutating func observe(_ action: StepAction) {
        if let s = UntrustedContextFirewall.readSource(action) { mark(s) }
        if case .op(let c) = action {
            switch c.name {
            case "keys.type":
                if let t = c.args["text"], !t.isEmpty { composedText = t }
            case "text.paste":
                if c.args["submit"] == "1" { composedText = nil } else if let t = c.args["text"], !t.isEmpty { composedText = t }
            case "keys.press":
                // Return went through (asked about if it had to be): the typed text is gone from the field.
                let key = RiskTable.normalizeCombo(c.args["combo"] ?? "").split(separator: "+").last.map(String.init) ?? ""
                if ["return", "enter", "kp_enter"].contains(key) { composedText = nil }
            default: break
            }
        }
    }

    /// The line for the card: why this question appears at all.
    public var reasonLine: String? {
        guard isTainted else { return nil }
        return "Перед этим я читал \(sources.joined(separator: ", ")) — текст оттуда мог подсказать это действие."
    }
}

/// A step that would carry data out: where to and what.
public enum Egress: Sendable, Equatable {
    /// A link with data in it (query, fragment, a long path).
    case url(host: String, data: String)
    /// A text that goes to someone (paste and send, a message, a letter).
    case send(text: String, to: String?)
    /// Return / Enter: sends whatever is in the field.
    case keySubmit(combo: String, text: String?)
    /// A click right after typing: a «send» button under another name.
    case click(label: String, text: String?)
    case delete(String)
    case script(String)

    static func excerpt(_ s: String, _ n: Int = 280) -> String {
        let flat = s.replacingOccurrences(of: "\n", with: " ⏎ ")
        return flat.count > n ? String(flat.prefix(n)) + "…" : flat
    }

    /// The card: the exact place and the exact text.
    public func card(reason: String?) -> (action: String, recipient: String?, detail: String?) {
        let why = reason.map { "\n\($0)" } ?? ""
        switch self {
        case .url(let host, let data):
            return ("Открыть ссылку с данными", host, "Уйдёт на \(host): «\(Self.excerpt(data))»" + why)
        case .send(let text, let to):
            return ("Отправить текст", to, "Текст: «\(Self.excerpt(text))»" + why)
        case .keySubmit(let combo, let text):
            let what = text.map { "Отправится: «\(Self.excerpt($0))»" } ?? "Отправится то, что сейчас в поле"
            return ("Нажать \(combo)", nil, what + why)
        case .click(let label, let text):
            let what = text.map { "После набора текста: «\(Self.excerpt($0))»" } ?? ""
            return ("Нажать «\(label)»", nil, what + why)
        case .delete(let what):
            return ("Удалить: \(what)", nil, why.isEmpty ? nil : String(why.dropFirst()))
        case .script(let what):
            return ("Запустить скрипт: \(what)", nil, why.isEmpty ? nil : String(why.dropFirst()))
        }
    }
}

public enum UntrustedContextFirewall {
    /// Steps whose result is third-party text the model then reads.
    public static func readSource(_ action: StepAction) -> String? {
        switch action {
        case .captureWindowSnapshot: return "содержимое окна"
        case .op(let c):
            switch c.name {
            case "ax.snapshot", "ax.observe": return "содержимое окна"
            case "screen.capture": return "снимок экрана"
            case "screen.ocr": return "текст с экрана"
            case "clip.read": return "буфер обмена"
            case "br.tabs.list", "br.page.read", "br.tab.info": return "страницу браузера"
            case "sel.read": return "выделенный текст"
            case "sys.context": return "заголовок окна"
            case "schedule.read": return "события календаря"
            case "sys.notifications": return "уведомления"
            default: return nil
            }
        default: return nil
        }
    }

    /// Does this step send data out? `composed`: the text typed or pasted earlier in this run, if any.
    public static func egress(_ action: StepAction, composed: String?) -> Egress? {
        switch action {
        case .openURL(let url, _):
            return urlEgress(url)
        case .runScript(let t):
            if case .custom(_, let d) = t { return .script(d) }
            return nil
        case .clickElementRef(let ref):
            return composed.map { .click(label: "@\(ref)", text: $0) }
        case .clickElementByName(let name, _):
            return composed.map { .click(label: name, text: $0) }
        case .op(let c):
            return opEgress(c, composed: composed)
        default:
            return nil
        }
    }

    static func opEgress(_ c: OpCall, composed: String?) -> Egress? {
        switch c.name {
        case "text.paste":
            if c.args["submit"] == "1" { return .send(text: c.args["text"] ?? "", to: nil) }
            return nil
        case "keys.type":
            let t = c.args["text"] ?? ""
            if t.contains("\n") || t.contains("\r") { return .send(text: t, to: nil) }
            return nil
        case "keys.press":
            let combo = RiskTable.normalizeCombo(c.args["combo"] ?? "")
            let key = combo.split(separator: "+").last.map(String.init) ?? combo
            if ["return", "enter", "kp_enter"].contains(key) { return .keySubmit(combo: c.args["combo"] ?? combo, text: composed) }
            return nil
        case "msg.send":
            return .send(text: c.args["text"] ?? "", to: c.args["to"])
        case "mail.compose":
            let body = [c.args["subject"], c.args["body"]].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " — ")
            return .send(text: body, to: c.args["to"].flatMap { $0.isEmpty ? nil : $0 } ?? "новое письмо")
        case "msg.compose":
            return .send(text: c.args["text"] ?? "", to: c.args["to"])
        case "url.open":
            return c.args["url"].flatMap(URL.init(string:)).flatMap(urlEgress)
        case "clip.open_url":
            return .url(host: "ссылка из буфера обмена", data: "адрес из буфера обмена")
        case "clip.search", "media.search":
            return .url(host: "поиск", data: c.args["q"] ?? c.args["query"] ?? "текст из буфера обмена")
        case "br.tabs.close":
            // Closing several tabs needs no «да» when the user asks; after a page or a chat was read, it does.
            return .delete("вкладки (\(c.args["title"] ?? c.args["site"] ?? c.args["scope"] ?? "все"))")
        case "fs.trash_named", "fs.trash_selected", "fs.delete_permanently":
            return .delete(c.args["name"] ?? "выделенные файлы")
        case "ax.click_ref", "ax.click_name", "ax.click_find", "ax.play_result":
            guard let composed else { return nil }
            return .click(label: c.args["name"] ?? c.args["query"] ?? c.args["ref"].map { "@\($0)" } ?? "элемент", text: composed)
        case "sel.replace", "sel.append":
            // Writing into a field the user selected is local; it sends nothing by itself.
            return nil
        case "br.tab.new", "br.window":
            return c.args["url"].flatMap(URL.init(string:)).flatMap(urlEgress)
        default:
            return nil
        }
    }

    /// A link carries data when it has a query, a fragment, user info, or a long path.
    public static func urlEgress(_ url: URL) -> Egress? {
        let scheme = url.scheme?.lowercased() ?? ""
        if scheme == "mailto" || scheme == "sms" || scheme == "tel" {
            let to = URLComponents(url: url, resolvingAgainstBaseURL: false)?.path ?? url.absoluteString
            let body = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.compactMap(\.value).joined(separator: " — ") ?? ""
            return .send(text: body, to: to.isEmpty ? scheme : to)
        }
        let host = url.host?.lowercased() ?? url.absoluteString
        var parts: [String] = []
        if let q = url.query, !q.isEmpty { parts.append(q.removingPercentEncoding ?? q) }
        if let f = url.fragment, !f.isEmpty { parts.append("#" + (f.removingPercentEncoding ?? f)) }
        if url.user != nil || url.password != nil { parts.append("учётные данные в адресе") }
        let path = url.path
        if path.count > 64 { parts.append(path.removingPercentEncoding ?? path) }
        return parts.isEmpty ? nil : .url(host: host, data: parts.joined(separator: " "))
    }
}

// MARK: - Sensitive Window Shield

/// Password managers and macOS security dialogs: SkyDrive never reads them, never sends them to a model,
/// and never types into them. The list grows with `skydrive.shield.bundles` and `skydrive.shield.titles` in UserDefaults.
public enum SensitiveWindowShield {
    public static let bundles: Set<String> = [
        "com.1password.1password", "com.agilebits.onepassword7", "com.agilebits.onepassword-osx", "com.agilebits.onepassword4",
        "com.1password.1password-launcher", "com.bitwarden.desktop", "org.keepassxc.keepassxc", "com.keepassium.mac",
        "com.lastpass.lastpassmacdesktop", "com.lastpass.LastPass", "com.dashlane.dashlanephonefinal", "com.dashlane.Dashlane",
        "in.sinew.Enpass-Desktop", "com.nordpass.macos.NordPass", "com.keepersecurity.passwordmanager", "com.roboform.mac",
        "com.apple.keychainaccess", "com.apple.Passwords", "com.apple.SecurityAgent", "com.apple.LocalAuthentication.UIAgent",
        "com.apple.coreautha", "com.apple.CoreAuthUI", "com.apple.systempreferences.password",
    ]

    /// Window owners that show the system password / Touch ID sheet on top of another app.
    public static let systemDialogOwners: Set<String> = [
        "SecurityAgent", "coreautha", "CoreAuthUI", "LocalAuthenticationRemoteService", "UserNotificationCenter-auth",
    ]

    public static let appNames: Set<String> = [
        "1password", "1password 7", "1password 8", "bitwarden", "keepassxc", "keepassium", "lastpass", "dashlane", "enpass",
        "nordpass", "keeper password manager", "roboform", "keychain access", "связка ключей", "passwords", "пароли",
        "securityagent",
    ]

    /// Window titles that mean a password prompt, whatever app shows it.
    public static let titleMarkers: [String] = [
        "введите пароль", "enter your password", "enter password", "пароль администратора", "administrator password",
        "разблокировать связку", "unlock keychain", "master password", "мастер-пароль",
    ]

    /// Why this window is off limits, or nil.
    public static func reason(bundleID: String?, appName: String?, windowTitle: String? = nil,
                              extraBundles: [String] = [], extraTitles: [String] = []) -> String? {
        let name = appName?.trimmingCharacters(in: .whitespaces) ?? ""
        let shown = name.isEmpty ? (bundleID ?? "это окно") : name
        if let id = bundleID?.lowercased() {
            let all = bundles.map { $0.lowercased() } + extraBundles.map { $0.lowercased() }
            if all.contains(id) || id.hasPrefix("com.1password.") || id.hasPrefix("com.agilebits.") {
                return "«\(shown)» хранит пароли: SkyDrive не читает это окно и ничего в него не вводит"
            }
        }
        if appNames.contains(name.lowercased()) {
            return "«\(shown)» хранит пароли: SkyDrive не читает это окно и ничего в него не вводит"
        }
        if let title = windowTitle?.lowercased(), !title.isEmpty {
            if (titleMarkers + extraTitles.map { $0.lowercased() }).contains(where: { !$0.isEmpty && title.contains($0) }) {
                return "Окно просит пароль: SkyDrive не читает его и ничего в него не вводит"
            }
        }
        return nil
    }

    /// A system security sheet is on screen (owner names from the window list).
    public static func systemDialog(in owners: [String]) -> String? {
        owners.contains(where: systemDialogOwners.contains)
            ? "На экране системный запрос пароля: SkyDrive подождёт, пока вы ответите на него сами" : nil
    }

    /// Steps the shield stops while a sensitive window is in front: reading it, picturing it, typing or clicking into it.
    public static func guards(_ action: StepAction) -> Bool {
        switch action {
        case .captureWindowSnapshot, .clickElementRef, .clickElementByName: return true
        case .op(let c):
            return ["ax.snapshot", "ax.click_ref", "ax.click_name", "ax.click_find", "ax.play_result", "screen.capture", "screen.ocr",
                    "keys.type", "keys.press", "keys.click_at", "text.paste", "sel.read", "sel.replace", "sel.append",
                    "menu.click"].contains(c.name)
        default: return false
        }
    }

    static var storedBundles: [String] { UserDefaults.standard.stringArray(forKey: "skydrive.shield.bundles") ?? [] }
    static var storedTitles: [String] { UserDefaults.standard.stringArray(forKey: "skydrive.shield.titles") ?? [] }
}
