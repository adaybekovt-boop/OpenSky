import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Marks every event SkyDrive posts so the stop monitor never mistakes it for the user.
public enum SyntheticEvent {
    public static let marker: Int64 = 0x534B4452 // 'SKDR'

    public static func isOurs(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == marker
    }

    static func tag(_ e: CGEvent) { e.setIntegerValueField(.eventSourceUserData, value: marker) }
}

/// Tier 4: keyboard / scroll events. Requires the event-posting (Accessibility) permission.
struct KeyOps: OperationHandler {
    let ops = ["keys.press", "keys.type", "keys.scroll", "keys.click_at"]

    func tier(of op: OpCall) -> HandTier { op.name == "keys.scroll" ? .accessibility : .keyEvents }

    static let keyCodes: [String: CGKeyCode] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "equal": 24, "9": 25, "7": 26, "minus": 27, "8": 28,
        "0": 29, "rbracket": 30, "o": 31, "u": 32, "lbracket": 33, "i": 34, "p": 35, "return": 36, "l": 37, "j": 38, "quote": 39,
        "k": 40, "semicolon": 41, "backslash": 42, "comma": 43, "slash": 44, "n": 45, "m": 46, "period": 47, "tab": 48, "space": 49,
        "backquote": 50, "delete": 51, "escape": 53, "left": 123, "right": 124, "down": 125, "up": 126,
        "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100, "f9": 101, "f10": 109, "f11": 103, "f12": 111,
        "home": 115, "end": 119, "pageup": 116, "pagedown": 121, "forwarddelete": 117,
    ]

    static func parse(_ combo: String) -> (CGKeyCode, CGEventFlags)? {
        var flags: CGEventFlags = []
        var key: CGKeyCode?
        for part in combo.split(separator: "+").map({ KeyComboAliases.canonical(String($0)) }) {
            switch part {
            case "cmd": flags.insert(.maskCommand)
            case "shift": flags.insert(.maskShift)
            case "option": flags.insert(.maskAlternate)
            case "ctrl": flags.insert(.maskControl)
            default: key = keyCodes[part]
            }
        }
        guard let k = key else { return nil }
        return (k, flags)
    }

    static func requirePosting() throws {
        guard CGPreflightPostEventAccess() else { throw HandError.permissionRequired("Универсальный доступ (отправка нажатий клавиш)") }
    }

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        if op.name == "keys.click_at" { return .refuse(Self.manualClick) }
        if op.name == "keys.scroll", op.args["unit"] != "page" { return .refuse(Self.manualScroll) }
        if op.name == "keys.type", let text = op.args["text"] {
            if let why = TypedTextGuard.refusal(for: text) { return .refuse(why) }
        }
        // paste_text without submit, then a bare Return: that is a send as well, and waits for «да» like one.
        if op.name == "keys.press", ["return", "enter"].contains(RiskTable.normalizeCombo(op.args["combo"] ?? "")), PasteOps.recentPaste.within(20) {
            return .confirm(ConfirmationRequest(action: "Отправить вставленный текст"))
        }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        // Reject before reading/activating any target, requesting posting access or touching input.
        if op.name == "keys.click_at" { throw HandError.actionFailed(Self.manualClick) }
        if op.name == "keys.scroll" { return try Self.scrollFocusedArea(op, context: ctx) }
        if let id = op.args["app"], !id.isEmpty, let r = NSRunningApplication.runningApplications(withBundleIdentifier: id).first, !r.isActive {
            r.activate(options: [])
            try await Task.sleep(for: .milliseconds(120))
        }
        try Self.requirePosting()
        let src = CGEventSource(stateID: .privateState)
        switch op.name {
        case "keys.press":
            let combo = try OpArgs.string(op, "combo")
            guard let (code, flags) = Self.parse(combo) else { throw HandError.actionFailed("Не знаю такую комбинацию: \(combo)") }
            ctx.markFirst()
            let post: @Sendable () -> Void = {
                let source = CGEventSource(stateID: .privateState)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
                    e.flags = flags
                    SyntheticEvent.tag(e)
                    e.post(tap: .cghidEventTap)
                }
            }
            // Tier 4 sends keys blind; the app's accessibility notifications say whether it reacted.
            let effect = await AXEffectProbe.observe(pid: AXEffectProbe.targetPID(op), during: post)
            let pretty = SlotResolver.prettyCombo(combo)
            switch effect {
            case .confirmed: return HandActionResult(tier: .keyEvents, summary: "Нажато: \(pretty)", visibleConfirmed: true, visualEvidence: .accessibilityEvent)
            case .noEffect: return HandActionResult(tier: .keyEvents, summary: "Нажато: \(pretty) · приложение не ответило", visibleConfirmed: false)
            case .unverifiable: return HandActionResult(tier: .keyEvents, summary: "Нажато: \(pretty)", visibleConfirmed: false)
            }
        case "keys.type":
            let text = try OpArgs.string(op, "text")
            if let why = TypedTextGuard.refusal(for: text) { throw HandError.actionFailed(why) }
            ctx.markFirst()
            var count = 0
            for ch in text {
                try Task.checkCancellation()   // «Стоп» also ends typing in the middle of a text
                if ch == "\n" {
                    // Shift+Return: a new line in an editor and in a chat, where a bare Return would send the message half-typed.
                    for down in [true, false] {
                        if let e = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: down) {
                            e.flags = .maskShift
                            SyntheticEvent.tag(e)
                            e.post(tap: .cghidEventTap)
                        }
                    }
                    continue
                }
                var units = Array(String(ch).utf16)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: down) else { continue }
                    e.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
                    SyntheticEvent.tag(e)
                    e.post(tap: .cghidEventTap)
                }
                count += 1
            }
            return HandActionResult(tier: .keyEvents, summary: "Напечатано: \(count) симв.")
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }
    static let manualClick = "У элемента нет доступного действия. Нажмите его вручную: SKYNT не перемещает вашу мышь."
    static let manualScroll = "Эту прокрутку нельзя выполнить без вашей мыши. Прокрутите вручную."

    /// Only an advertised page-scroll on the focused accessibility hierarchy.
    /// No pointer hit-test, no synthetic wheel, no application activation.
    private static func scrollFocusedArea(_ op: OpCall, context ctx: ExecContext) throws -> HandActionResult {
        let names = ["up": "AXScrollUpByPage", "down": "AXScrollDownByPage",
                     "left": "AXScrollLeftByPage", "right": "AXScrollRightByPage"]
        guard op.args["unit"] == "page", let name = names[op.args["dir"] ?? "down"],
              let app = NSWorkspace.shared.frontmostApplication, let id = app.bundleIdentifier,
              app.processIdentifier != getpid(), op.args["app"].map({ $0 == "front" || $0 == id }) ?? true else {
            throw HandError.actionFailed(manualScroll)
        }
        let pid = app.processIdentifier
        try AXMenuTools.requireTrust(for: pid)
        let axApp = AXUIElementCreateApplication(pid)
        func attribute(_ element: AXUIElement, _ key: CFString) -> CFTypeRef? {
            var out: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, key, &out) == .success ? out : nil
        }
        func element(_ value: CFTypeRef?) -> AXUIElement? {
            guard let value, CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
            return unsafeBitCast(value, to: AXUIElement.self)
        }
        guard let window = element(attribute(axApp, kAXFocusedWindowAttribute as CFString)),
              attribute(window, kAXSubroleAttribute as CFString) as? String == "AXStandardWindow",
              var node = element(attribute(axApp, kAXFocusedUIElementAttribute as CFString)) else {
            throw HandError.actionFailed(manualScroll)
        }
        var candidate: AXUIElement?
        var reachedWindow = false
        for _ in 0..<24 {
            var owner: pid_t = 0
            guard AXUIElementGetPid(node, &owner) == .success, owner == pid,
                  let role = attribute(node, kAXRoleAttribute as CFString) as? String else { break }
            let subrole = attribute(node, kAXSubroleAttribute as CFString) as? String
            if subrole == "AXSecureTextField" || ["AXSheet","AXDialog"].contains(role) { break }
            if CFEqual(node, window) { reachedWindow = true; break }
            if candidate == nil, ["AXScrollArea", "AXWebArea"].contains(role) {
                var actions: CFArray?
                if AXUIElementCopyActionNames(node, &actions) == .success,
                   (actions as? [String])?.contains(name) == true { candidate = node }
            }
            guard let next = element(attribute(node, kAXParentAttribute as CFString)) else { break }
            node = next
        }
        try Task.checkCancellation()
        guard reachedWindow, let candidate,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
              let stillFocused = element(attribute(axApp, kAXFocusedWindowAttribute as CFString)), CFEqual(window, stillFocused)
        else { throw HandError.actionFailed(manualScroll) }
        ctx.markFirst()
        guard AXUIElementPerformAction(candidate, name as CFString) == .success else {
            throw HandError.actionFailed(manualScroll)
        }
        return HandActionResult(tier: .accessibility, summary: "Прокрутка на страницу")
    }

}

/// The agent never types card numbers or into password fields.
enum TypedTextGuard {
    static func refusal(for text: String) -> String? {
        let digits = text.filter(\.isNumber)
        let compact = text.filter { $0.isNumber || $0 == " " || $0 == "-" }
        if digits.count >= 13, digits.count <= 19, compact.count == text.count, luhn(digits) {
            return "Агент не вводит номера банковских карт"
        }
        if focusedElementIsSecure() { return "Агент не вводит текст в поле пароля" }
        if mentionsSecret(text) { return "Агент не вводит пароли и данные карт" }
        return nil
    }

    /// «мой пароль от вайфая», «номер карты», «cvv»: the text is about a secret, so it is not typed.
    static func mentionsSecret(_ text: String) -> Bool { SecretText.mentionsSecret(text) }

    static func luhn(_ digits: String) -> Bool {
        var sum = 0
        for (i, ch) in digits.reversed().enumerated() {
            guard var d = ch.wholeNumberValue else { return false }
            if i % 2 == 1 { d *= 2; if d > 9 { d -= 9 } }
            sum += d
        }
        return sum % 10 == 0
    }

    static func focusedElementIsSecure() -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let sys = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focused) == .success, let f = focused, CFGetTypeID(f) == AXUIElementGetTypeID() else { return false }
        var sub: CFTypeRef?
        AXUIElementCopyAttributeValue(unsafeBitCast(f, to: AXUIElement.self), kAXSubroleAttribute as CFString, &sub)
        return (sub as? String) == "AXSecureTextField"
    }
}
