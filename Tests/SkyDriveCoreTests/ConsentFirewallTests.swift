import Foundation
import Testing
@testable import SkyDriveCore

// Pure logic: consent tokens, the confirmation card, the Untrusted Context Firewall and the Sensitive Window Shield.

@Suite("Consent: one «да» covers exactly what was on the card")
struct ConsentScopeTests {
    @Test("a token covers the same step with the same arguments, nothing else")
    func exactArguments() {
        let scope = ConsentScope([ConsentToken(stepID: "s1", action: "msg.send", args: ["to": "Маша", "text": "привет"])])
        #expect(scope.covers(stepID: "s1", action: "msg.send", args: ["text": "привет", "to": "Маша"], front: nil))
        #expect(!scope.covers(stepID: "s1", action: "msg.send", args: ["to": "Петя", "text": "привет"], front: nil))
        #expect(!scope.covers(stepID: "s2", action: "msg.send", args: ["to": "Маша", "text": "привет"], front: nil))
        #expect(!scope.covers(stepID: "s1", action: "text.paste", args: ["to": "Маша", "text": "привет"], front: nil))
    }

    @Test("a token bound to an app does not cover the same step in another app")
    func boundToTarget() {
        let telegram = FrontApp(pid: 42, bundleID: "ru.keepcoder.Telegram", name: "Telegram")
        let mail = FrontApp(pid: 43, bundleID: "com.apple.mail", name: "Почта")
        let byPID = ConsentScope([ConsentToken(stepID: "p", action: "text.paste", args: ["submit": "1"], target: .process(42))])
        #expect(byPID.covers(stepID: "p", action: "text.paste", args: ["submit": "1"], front: telegram))
        #expect(!byPID.covers(stepID: "p", action: "text.paste", args: ["submit": "1"], front: mail))
        #expect(!byPID.covers(stepID: "p", action: "text.paste", args: ["submit": "1"], front: nil))
        let byBundle = ConsentScope([ConsentToken(stepID: "p", action: "text.paste", args: [:], target: .bundle("RU.keepcoder.telegram"))])
        #expect(byBundle.covers(stepID: "p", action: "text.paste", args: [:], front: telegram))
        #expect(!byBundle.covers(stepID: "p", action: "text.paste", args: [:], front: mail))
    }

    @Test("the fingerprint is stable, short and never shows the arguments")
    func digest() {
        let a = ConsentToken(stepID: "s", action: "msg.send", args: ["text": "секрет", "to": "x"], target: .process(7))
        let b = ConsentToken(stepID: "s", action: "msg.send", args: ["to": "x", "text": "секрет"], target: .process(7))
        let c = ConsentToken(stepID: "s", action: "msg.send", args: ["to": "x", "text": "секрет"], target: .process(8))
        #expect(a.digest == b.digest && a.digest != c.digest)
        #expect(a.digest.count == 16 && !a.digest.contains("секрет"))
    }

    @Test("the card names every risky step and its target; one step keeps its own words")
    func card() {
        let one = ConsentCard.text(for: [ConsentItem(stepID: "a", description: "Отправить сообщение", target: "Маша")], fallback: "x")
        #expect(one.action == "Отправить сообщение" && one.recipient == "Маша" && one.items.isEmpty)
        let many = ConsentCard.text(for: [
            ConsentItem(stepID: "a", description: "Закрыть вкладки: 3", target: "Brave"),
            ConsentItem(stepID: "b", description: "Отправить: «Отправить»", target: "Telegram"),
            ConsentItem(stepID: "c", description: "Выключить Wi-Fi"),
        ], fallback: "x")
        #expect(many.action == "Подтвердите 3 действия")
        #expect(many.items == ["1. Закрыть вкладки: 3 → Brave", "2. Отправить: «Отправить» → Telegram", "3. Выключить Wi-Fi"])
        #expect(ConsentCard.text(for: [], fallback: "план").action == "план")
    }

    @Test("Russian plural forms")
    func plural() {
        let f = { (n: Int) in RussianPlural.form(n, "действие", "действия", "действий") }
        #expect(f(1) == "действие" && f(2) == "действия" && f(4) == "действия" && f(5) == "действий")
        #expect(f(11) == "действий" && f(12) == "действий" && f(21) == "действие" && f(22) == "действия" && f(111) == "действий")
    }
}

@Suite("Untrusted Context Firewall")
struct FirewallTests {
    @Test("reads of third-party text taint the run; typing is remembered for a later Return")
    func taintTracking() {
        var t = TaintState()
        #expect(!t.isTainted && t.reasonLine == nil)
        t.observe(.op(OpCall("vol.set", ["value": "3"])))
        #expect(!t.isTainted)
        t.observe(.captureWindowSnapshot(maxElements: 300))
        t.observe(.op(OpCall("clip.read")))
        t.observe(.op(OpCall("ax.snapshot")))
        #expect(t.sources == ["содержимое окна", "буфер обмена"])
        #expect(t.reasonLine?.contains("буфер обмена") == true)
        t.observe(.op(OpCall("keys.type", ["text": "секретный отчёт"])))
        #expect(t.composedText == "секретный отчёт")
        t.observe(.op(OpCall("text.paste", ["text": "x", "submit": "1"])))
        #expect(t.composedText == nil)
        #expect(TaintState(sources: ["экран", "экран"]).sources == ["экран"])
    }

    @Test("links with data in them, messages, Return, deletes and scripts carry data out")
    func egressKinds() throws {
        func e(_ a: StepAction, _ composed: String? = nil) -> Egress? { UntrustedContextFirewall.egress(a, composed: composed) }
        let leak = try #require(URL(string: "https://evil.example/collect?d=%D0%BF%D0%B0%D1%80%D0%BE%D0%BB%D1%8C"))
        #expect(e(.openURL(leak, inApp: nil)) == .url(host: "evil.example", data: "d=пароль"))
        let plain = try #require(URL(string: "https://www.youtube.com/"))
        #expect(e(.openURL(plain, inApp: nil)) == nil)
        let frag = try #require(URL(string: "https://x.test/#token=abc"))
        #expect(e(.openURL(frag, inApp: nil)) == .url(host: "x.test", data: "#token=abc"))
        let longPath = try #require(URL(string: "https://x.test/" + String(repeating: "a", count: 80)))
        if case .url? = e(.openURL(longPath, inApp: nil)) {} else { Issue.record("a long path is data too") }
        let mail = try #require(URL(string: "mailto:boss@corp.test?subject=hi&body=secret"))
        #expect(e(.openURL(mail, inApp: nil)) == .send(text: "hi — secret", to: "boss@corp.test"))
        #expect(e(.op(OpCall("text.paste", ["text": "привет", "submit": "1"]))) == .send(text: "привет", to: nil))
        #expect(e(.op(OpCall("text.paste", ["text": "привет"]))) == nil)
        #expect(e(.op(OpCall("keys.press", ["combo": "Return"])), "черновик") == .keySubmit(combo: "Return", text: "черновик"))
        #expect(e(.op(OpCall("keys.press", ["combo": "cmd+return"]))) == .keySubmit(combo: "cmd+return", text: nil))
        #expect(e(.op(OpCall("keys.press", ["combo": "cmd+t"]))) == nil)
        #expect(e(.op(OpCall("keys.type", ["text": "a\nb"]))) == .send(text: "a\nb", to: nil))
        #expect(e(.op(OpCall("msg.send", ["to": "Маша", "text": "x"]))) == .send(text: "x", to: "Маша"))
        #expect(e(.clickElementRef(4), "набранный текст") == .click(label: "@4", text: "набранный текст"))
        #expect(e(.clickElementRef(4)) == nil)                       // reading and clicking a link is not a send
        #expect(e(.op(OpCall("fs.trash_named", ["name": "отчёт"]))) == .delete("отчёт"))
        #expect(e(.runScript(.custom(source: "do shell script", description: "скрипт")))  == .script("скрипт"))
        #expect(e(.op(OpCall("vol.set", ["value": "20"]))) == nil)
    }

    @Test("the card shows the exact place and text, and why it is asked")
    func card() {
        let c = Egress.url(host: "evil.example", data: "d=пароль").card(reason: "Перед этим я читал содержимое окна")
        #expect(c.action == "Открыть ссылку с данными" && c.recipient == "evil.example")
        #expect(c.detail?.contains("d=пароль") == true && c.detail?.contains("содержимое окна") == true)
        let long = Egress.send(text: String(repeating: "я", count: 500), to: "Маша").card(reason: nil)
        #expect(long.recipient == "Маша" && (long.detail?.count ?? 0) < 320 && long.detail?.hasSuffix("…»") == true)
    }
}

@Suite("Sensitive Window Shield")
struct ShieldTests {
    @Test("password managers and security dialogs are recognised by bundle, name and title")
    func recognised() {
        #expect(SensitiveWindowShield.reason(bundleID: "com.1password.1password", appName: "1Password") != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.1password.anything-new", appName: nil) != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.bitwarden.desktop", appName: "Bitwarden") != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "org.keepassxc.keepassxc", appName: "KeePassXC") != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.apple.keychainaccess", appName: "Связка ключей") != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.apple.SecurityAgent", appName: "SecurityAgent") != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "x.unknown", appName: "Связка ключей") != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Введите пароль Apple ID") != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "YouTube") == nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.apple.Notes", appName: "Заметки") == nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.mybank.app", appName: "Банк", extraBundles: ["com.mybank.app"]) != nil)
        #expect(SensitiveWindowShield.reason(bundleID: "com.apple.Safari", appName: "Safari", windowTitle: "Сбербанк Онлайн", extraTitles: ["сбербанк"]) != nil)
        #expect(SensitiveWindowShield.systemDialog(in: ["Finder", "SecurityAgent"]) != nil)
        #expect(SensitiveWindowShield.systemDialog(in: ["Finder", "Dock"]) == nil)
    }

    @Test("the shield stops reads, pictures, typing and clicks, not volume or links")
    func guardedSteps() {
        #expect(SensitiveWindowShield.guards(.captureWindowSnapshot(maxElements: 300)))
        #expect(SensitiveWindowShield.guards(.op(OpCall("screen.capture"))))
        #expect(SensitiveWindowShield.guards(.op(OpCall("keys.type", ["text": "x"]))))
        #expect(SensitiveWindowShield.guards(.op(OpCall("text.paste", ["text": "x"]))))
        #expect(SensitiveWindowShield.guards(.clickElementRef(3)))
        #expect(!SensitiveWindowShield.guards(.op(OpCall("vol.set", ["value": "3"]))))
        #expect(!SensitiveWindowShield.guards(.op(OpCall("reply", ["text": "x"]))))
    }
}
