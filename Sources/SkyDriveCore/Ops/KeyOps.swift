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
        if op.name == "keys.type", let text = op.args["text"] {
            if let why = TypedTextGuard.refusal(for: text) { return .refuse(why) }
        }
        if let refusal = InputPolicy.refusal(op, bundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                                             target: ctx.inputTarget) { return .refuse(refusal) }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        // Reject before reading/activating any target, requesting posting access or touching input.
        if op.name == "keys.click_at" { throw HandError.actionFailed(Self.manualClick) }
        if op.name == "keys.scroll" { return try Self.scrollFocusedArea(op, context: ctx) }
        if let id = op.args["app"], !id.isEmpty, id != "front", NSWorkspace.shared.frontmostApplication?.bundleIdentifier != id {
            guard ctx.inputTarget == nil, RiskTable.classify(op) == .reversible,
                  let r = NSRunningApplication.runningApplications(withBundleIdentifier: id).first else {
                throw HandError.actionFailed(ObservedWindow.changed)
            }
            r.activate(options: [])
            try await Task.sleep(for: .milliseconds(120))
            guard r.isActive else { throw HandError.actionFailed(ObservedWindow.changed) }
        }
        try Task.checkCancellation()
        try Self.requirePosting()
        try ctx.inputTarget?.validate()
        guard let target = PasteOps.focusTarget(), target.isVerifiable, !target.secure else {
            throw HandError.actionFailed(ObservedWindow.changed)
        }
        if let reason = InputPolicy.refusal(op, bundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, target: ctx.inputTarget) {
            throw HandError.actionFailed(reason)
        }
        if RiskTable.classify(op) != .reversible, !ctx.confirmed {
            throw HandError.actionFailed("Для этого сочетания нужно подтверждение.")
        }
        let src = CGEventSource(stateID: .privateState)
        switch op.name {
        case "keys.press":
            let combo = try OpArgs.string(op, "combo")
            guard let (code, flags) = Self.parse(combo) else { throw HandError.actionFailed("Не знаю такую комбинацию: \(combo)") }
            let canonical = RiskTable.normalizeCombo(combo)
            let selected = canonical == "cmd+c" ? target.element.flatMap { AXQuick.string($0, kAXSelectedTextAttribute as String) } : nil
            let clipboard = canonical == "cmd+c" ? NSPasteboard.general.changeCount : nil
            // AXEffectProbe arms its observer on a dispatch queue. That queue does not
            // inherit Task.isCancelled, so cancellation crosses the boundary explicitly.
            let cancelled = Guarded(false), posted = Guarded(false)
            let post: @Sendable () -> Void = {
                guard !cancelled.withLock({ $0 }), target.stillFocused(), ctx.inputTarget?.current() != false,
                      !TypedTextGuard.focusedElementIsSecure(), !cancelled.withLock({ $0 }) else { return }
                let source = CGEventSource(stateID: .privateState)
                ctx.markFirst()
                posted.withLock { $0 = true }
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: source, virtualKey: code, keyDown: down) else { continue }
                    e.flags = flags
                    SyntheticEvent.tag(e)
                    e.post(tap: .cghidEventTap)
                }
            }
            // Tier 4 sends keys blind; the app's accessibility notifications say whether it reacted.
            let effect = await withTaskCancellationHandler {
                await AXEffectProbe.observe(pid: target.pid, during: post)
            } onCancel: {
                cancelled.withLock { $0 = true }
            }
            try Task.checkCancellation()
            guard posted.withLock({ $0 }) else { throw HandError.actionFailed(ObservedWindow.changed) }
            if let clipboard {
                guard target.stillFocused(), NSPasteboard.general.changeCount != clipboard,
                      SelectionEvidence.copied(selected, before: clipboard, after: NSPasteboard.general.changeCount,
                                               value: NSPasteboard.general.string(forType: .string)) else {
                    throw HandError.actionFailed("Не удалось подтвердить копирование выделения.")
                }
                return HandActionResult(tier: .keyEvents, summary: "Выделение скопировано.", visualEvidence: .targetActive)
            }
            if canonical == "cmd+a", target.isTextInput {
                guard target.stillFocused(), SelectionEvidence.all(PasteOps.focusedValue(), range: target.selection) else {
                    throw HandError.actionFailed("Не удалось подтвердить выделение всего текста.")
                }
                return HandActionResult(tier: .keyEvents, summary: "Весь текст выделен.", visualEvidence: .targetActive)
            }
            guard !InputPolicy.isSubmission(op) else {
                throw HandError.actionFailed("Клавиша нажата. Проверь результат вручную. Повторять не буду.")
            }
            let pretty = SlotResolver.prettyCombo(combo)
            switch effect {
            case .confirmed: return HandActionResult(tier: .keyEvents, summary: "Нажато: \(pretty)", visibleConfirmed: true, visualEvidence: .accessibilityEvent)
            case .noEffect: return HandActionResult(tier: .keyEvents, summary: "Нажато: \(pretty) · приложение не ответило", visibleConfirmed: false)
            case .unverifiable: return HandActionResult(tier: .keyEvents, summary: "Нажато: \(pretty)", visibleConfirmed: false)
            }
        case "keys.type":
            let text = try OpArgs.string(op, "text")
            if let why = TypedTextGuard.refusal(for: text) { throw HandError.actionFailed(why) }
            guard target.isTextInput, let before = PasteOps.focusedValue(),
                  let proof = InsertionEvidence(before: before, selection: target.selection, text: text) else {
                throw HandError.actionFailed("Не удалось проверить поле ввода.")
            }
            try ctx.inputTarget?.validate()
            var count = 0
            for ch in text {
                try Task.checkCancellation()
                guard target.stillFocused(), !TypedTextGuard.focusedElementIsSecure() else {
                    throw HandError.actionFailed(ObservedWindow.changed)
                }
                if count == 0 { ctx.markFirst() }
                count += 1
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
            }
            try await PasteOps.verify(proof, target: target)
            return HandActionResult(tier: .keyEvents, summary: "Напечатано: \(count) симв.", visualEvidence: .targetActive)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }
    static let manualClick = "У элемента нет доступного действия. Нажмите его вручную."
    static let manualScroll = "Не удалось подтвердить прокрутку. Прокрутите вручную."

    /// Only a focused scroll container or its own ancestor may receive the operation.
    private static func scrollFocusedArea(_ op: OpCall, context ctx: ExecContext) throws -> HandActionResult {
        let dir = op.args["dir"] ?? "down"
        let names = ["up": "AXScrollUpByPage", "down": "AXScrollDownByPage", "left": "AXScrollLeftByPage", "right": "AXScrollRightByPage"]
        let page = op["unit"] == "page" || op["amount"] == nil
        let amount = Double(op["amount"] ?? "1") ?? 0
        guard let name = names[dir], amount.isFinite, amount > 0, amount <= 100,
              let app = NSWorkspace.shared.frontmostApplication, app.processIdentifier != getpid(),
              op["app"]?.isEmpty != false || op["app"] == app.bundleIdentifier else { throw HandError.actionFailed(manualScroll) }
        let pid = app.processIdentifier
        try AXMenuTools.requireTrust(for: pid)
        let axApp = AXUIElementCreateApplication(pid)
        func focused(_ key: String) -> AXUIElement? { AXQuick.element(AXQuick.attr(axApp, key)) }
        guard let window = focused(kAXFocusedWindowAttribute as String),
              AXQuick.string(window, kAXSubroleAttribute as String) == "AXStandardWindow",
              let focus = focused(kAXFocusedUIElementAttribute as String),
              AXQuick.string(focus, kAXSubroleAttribute as String) != "AXSecureTextField" else {
            throw HandError.actionFailed(manualScroll)
        }
        func revalidate(_ element: AXUIElement) throws {
            try Task.checkCancellation()
            var owner: pid_t = 0
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  AXUIElementGetPid(element, &owner) == .success, owner == pid,
                  let stillFocused = focused(kAXFocusedWindowAttribute as String), CFEqual(window, stillFocused),
                  let current = focused(kAXFocusedUIElementAttribute as String), CFEqual(focus, current),
                  AXQuick.string(current, kAXSubroleAttribute as String) != "AXSecureTextField"
            else { throw HandError.actionFailed(manualScroll) }
        }
        var node: AXUIElement? = focus
        var areas: [AXUIElement] = []
        for _ in 0..<24 {
            guard let n = node, !CFEqual(n, window) else { break }
            if ["AXScrollArea", "AXWebArea"].contains(AXQuick.string(n, kAXRoleAttribute as String) ?? "") { areas.append(n) }
            node = AXQuick.element(AXQuick.attr(n, kAXParentAttribute as String))
        }
        guard let node, CFEqual(node, window) else { throw HandError.actionFailed(manualScroll) }
        let vertical = dir == "up" || dir == "down"
        let sign: Double = (dir == "down" || dir == "right") ? 1 : -1
        for candidate in areas {
            var actions: CFArray?
            let barKey = vertical ? kAXVerticalScrollBarAttribute : kAXHorizontalScrollBarAttribute
            let bar = AXQuick.element(AXQuick.attr(candidate, barKey as String))
            let value = bar.flatMap { AXQuick.attr($0, kAXValueAttribute as String) as? Double }
            if page, AXUIElementCopyActionNames(candidate, &actions) == .success,
               (actions as? [String])?.contains(name) == true {
                try revalidate(candidate)
                ctx.markFirst()
                guard AXUIElementPerformAction(candidate, name as CFString) == .success else { throw HandError.actionFailed(manualScroll) }
            } else if let bar, let value {
                let next = max(0, min(1, value + sign * 0.18 * amount))
                guard next != value else { throw HandError.actionFailed(manualScroll) }
                try revalidate(bar)
                ctx.markFirst()
                guard AXUIElementSetAttributeValue(bar, kAXValueAttribute as CFString, next as CFNumber) == .success else {
                    throw HandError.actionFailed(manualScroll)
                }
            } else { continue }
            try revalidate(candidate)
            guard let bar, let value, let after = AXQuick.attr(bar, kAXValueAttribute as String) as? Double,
                  sign * (after - value) > 0 else { throw HandError.actionFailed(manualScroll) }
            return HandActionResult(tier: .accessibility, summary: "Прокрутка", visualEvidence: .targetActive)
        }
        throw HandError.actionFailed(manualScroll)
    }

    static func frame(_ el: AXUIElement) -> CGRect? {
        var p = CGPoint.zero, sz = CGSize.zero
        guard let pv = AXQuick.attr(el, kAXPositionAttribute as String), let sv = AXQuick.attr(el, kAXSizeAttribute as String),
              CFGetTypeID(pv) == AXValueGetTypeID(), CFGetTypeID(sv) == AXValueGetTypeID() else { return nil }
        AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        AXValueGetValue(sv as! AXValue, .cgSize, &sz)
        return CGRect(origin: p, size: sz)
    }
}

/// The agent never types card numbers or into password fields.
enum TypedTextGuard {
    static func refusal(for text: String) -> String? {
        if focusedElementIsSecure() { return "Агент не вводит текст в поле пароля" }
        return payloadRefusal(for: text)
    }

    static func payloadRefusal(for text: String) -> String? {
        let digits = text.filter(\.isNumber)
        let compact = text.filter { $0.isNumber || $0 == " " || $0 == "-" }
        if digits.count >= 13, digits.count <= 19, compact.count == text.count, luhn(digits) {
            return "Агент не вводит номера банковских карт"
        }
        if mentionsSecret(text) || Secrets.redact(text) != text { return "Агент не вводит пароли, коды и данные карт" }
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
