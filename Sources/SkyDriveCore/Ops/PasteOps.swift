import AppKit
import ApplicationServices
import Foundation

/// «вставь этот промпт в Gemini и отправь»: the exact text goes in through the pasteboard in one step
/// (typing a long prompt key by key takes seconds), and the user's clipboard comes back afterwards.
/// With submit, Return is pressed once and the field is read again: if the text is still there, it says so and never sends twice.
struct PasteOps: OperationHandler {
    let ops = ["text.paste"]

    func tier(of op: OpCall) -> HandTier { .keyEvents }

    /// Apps where Return sends a message to a person: that waits for «да», like msg.send.
    static let messengers: Set<String> = [
        "ru.keepcoder.Telegram", "com.tdesktop.Telegram", "com.apple.MobileSMS", "com.apple.mail", "net.whatsapp.WhatsApp",
        "desktop.WhatsApp", "com.tinyspeck.slackmacgap", "com.hnc.Discord", "com.viber.osx", "com.microsoft.teams2",
        "com.facebook.archon", "org.whispersystems.signal-desktop", "com.microsoft.Outlook", "com.vk.messenger",
    ]

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        let text = op.args["text"] ?? ""
        if text.isEmpty { return .refuse("Нечего вставлять") }
        if let why = TypedTextGuard.refusal(for: text) { return .refuse(why) }
        guard op.args["submit"] == "1" else { return .proceed }
        // «да» is asked for this window and field: the paste checks they are still the same after the answer.
        let front = NSWorkspace.shared.frontmostApplication
        let app = front?.localizedName ?? front?.bundleIdentifier ?? "активное окно"
        let target = Self.focusTarget()
        Self.confirmedTarget.set(target, for: text)
        let place = target?.windowTitle.map { "\(app) — «\($0.prefix(60))»" } ?? app
        if let id = front?.bundleIdentifier, Self.messengers.contains(id) {
            return .confirm(ConfirmationRequest(action: "Отправить сообщение в \(place)"))
        }
        // A prompt to ChatGPT, Gemini, a search box: the user asked for it, nobody else reads it. No question.
        _ = Self.confirmedTarget.take(for: text)
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let text = try OpArgs.string(op, "text")
        if let why = TypedTextGuard.refusal(for: text) { throw HandError.actionFailed(why) }
        try KeyOps.requirePosting()
        let probe = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        // Where the text goes: the front app, its window (title = the browser tab) and the focused field.
        // Return is pressed only if they are still the same.
        let target = Self.focusTarget()
        if op.args["submit"] == "1", let asked = Self.confirmedTarget.take(for: text), let asked {
            guard let target, target.sameAs(asked) else {
                throw HandError.actionFailed("После «да» окно или поле сменилось. Текст не вставлен и не отправлен.")
            }
        }
        let pb = NSPasteboard.general
        // The user's clipboard is kept whole or not touched: if any part of it cannot be read, the text is typed instead.
        guard let saved = Self.saveWhole(pb) else {
            ctx.markFirst()
            _ = try await KeyOps().perform(OpCall("keys.type", ["text": text]), context: ctx)
            return try await submitIfAsked(op, text: text, probe: probe, target: target, how: "напечатано")
        }
        let item = NSPasteboardItem()
        item.setString(text, forType: .string)
        // Clipboard managers skip transient content: the prompt does not land in the user's clipboard history.
        item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        pb.clearContents()
        guard pb.writeObjects([item]) else {
            Self.restore(saved, to: pb)
            throw HandError.actionFailed("Не удалось положить текст в буфер обмена")
        }
        let ours = pb.changeCount
        Self.recentPaste.mark()
        // Armed before ⌘V: the step goes on the moment the field changes, not after a fixed pause.
        let changed = await Self.valueWait()
        ctx.markFirst()
        Self.press(9, .maskCommand)      // ⌘V
        // Apps read the pasteboard asynchronously: wait until the field shows the text (or at most ~600 ms), then give the clipboard back.
        if let changed { _ = await changed.wait(timeout: .milliseconds(600)) } else { try? await Task.sleep(for: .milliseconds(120)) }
        for _ in 0..<12 {
            if let v = Self.focusedValue(), Self.fieldHolds(v, text) { break }
            try? await Task.sleep(for: .milliseconds(35))
        }
        if pb.changeCount == ours { Self.restore(saved, to: pb) }
        return try await submitIfAsked(op, text: text, probe: probe, target: target, how: "вставлено")
    }

    private func submitIfAsked(_ op: OpCall, text: String, probe: String, target: FocusTarget?, how: String) async throws -> HandActionResult {
        let chars = text.count
        guard op.args["submit"] == "1" else {
            return HandActionResult(tier: .keyEvents, summary: "\(how.capitalized): \(chars) симв.")
        }
        try Task.checkCancellation()
        // Return only into a field we can see: same app, window, tab and field, holding exactly this text.
        // Otherwise it may go to another chat or send something else. Not sent; the user sends it.
        guard let target, target.isVerifiable, target.stillFocused() else {
            return HandActionResult(tier: .keyEvents, summary: "\(how.capitalized), но не отправлено: фокус сменился или поле не читается", visibleConfirmed: false,
                                    reply: "Текст \(how), но я не смог убедиться, что это нужное поле, поэтому не отправил. Проверьте и отправьте сами.")
        }
        guard let before = Self.focusedValue(), Self.fieldHolds(before, text) else {
            return HandActionResult(tier: .keyEvents, summary: "\(how.capitalized), но не отправлено: текста не видно в поле", visibleConfirmed: false,
                                    reply: "Текст \(how), но в поле я его не вижу целиком, поэтому не отправил. Проверьте поле и отправьте сами.")
        }
        let sent = await Self.valueWait()
        Self.press(36, [])               // Return, once
        // A sent message empties the field: go on when it does, or look after 700 ms at most.
        if let sent { _ = await sent.wait(timeout: .milliseconds(700)); try? await Task.sleep(for: .milliseconds(60)) }
        else { try? await Task.sleep(for: .milliseconds(700)) }
        let after = Self.focusedValue()
        // Readable field that still holds the text: the send did not happen. Never press again on our own.
        if let after, !probe.isEmpty, after.contains(probe) {
            // Return made a new line (some chats send on ⌘Return or only by the button): press the Send button once.
            if Self.pressSendButton(pid: target.pid) {
                try? await Task.sleep(for: .milliseconds(500))
                if let now = Self.focusedValue(), now.contains(probe) {} else {
                    return HandActionResult(tier: .keyEvents, summary: "Вставлено и отправлено кнопкой: \(chars) симв.", visibleConfirmed: false)
                }
            }
            return HandActionResult(tier: .keyEvents, summary: "Вставлено, но не отправлено: текст остался в поле", visibleConfirmed: false,
                                    reply: "Вставил, но отправить не вышло.")
        }
        // An emptied field is a hint, not proof of delivery: the result says what was done, not that it arrived.
        return HandActionResult(tier: .keyEvents, summary: "Вставлено, нажат Return: \(chars) симв.", visibleConfirmed: false)
    }

    /// Presses the enabled «Отправить» / "Send" button of the front window (ChatGPT, Gemini, Claude …). Searches the AX tree.
    static func pressSendButton(pid: pid_t) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let window = AXQuick.element(AXQuick.attr(app, kAXFocusedWindowAttribute as String)) else { return false }
        let names = ["отправить", "send", "send message", "отправить сообщение", "submit", "отправить запрос", "send prompt"]
        var queue: [AXUIElement] = [window]
        var seen = 0
        while !queue.isEmpty, seen < 4000 {
            let el = queue.removeFirst(); seen += 1
            let role = AXQuick.string(el, kAXRoleAttribute as String) ?? ""
            if role == "AXButton" {
                let label = [kAXTitleAttribute, kAXDescriptionAttribute, kAXHelpAttribute]
                    .compactMap { AXQuick.string(el, $0 as String)?.lowercased() }.joined(separator: " ")
                let enabled = (AXQuick.attr(el, kAXEnabledAttribute as String) as? Bool) ?? true
                if enabled, names.contains(where: { label.contains($0) }), !label.contains("отправленн") {
                    return AXUIElementPerformAction(el, kAXPressAction as CFString) == .success
                }
            }
            if let kids = AXQuick.attr(el, kAXChildrenAttribute as String) as? [AXUIElement] { queue.append(contentsOf: kids) }
        }
        return false
    }

    /// A wait for the focused field's value to change, armed now; nil when the app cannot be observed.
    static func valueWait() async -> AXNotificationWait? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier, let field = focusedElement() else { return nil }
        return await AXNotificationWait.armed([kAXValueChangedNotification as String], element: field, pid: pid)
    }

    static func press(_ code: CGKeyCode, _ flags: CGEventFlags) {
        let src = CGEventSource(stateID: .privateState)
        for down in [true, false] {
            guard let e = CGEvent(keyboardEventSource: src, virtualKey: code, keyDown: down) else { continue }
            e.flags = flags
            SyntheticEvent.tag(e)
            e.post(tap: .cghidEventTap)
        }
    }

    /// Time of the last paste: a bare Return soon after it sends that text, so it waits for «да» too (KeyOps).
    static let recentPaste = RecentMark()

    // Not Sendable on its own: it holds AXUIElement references (Core Foundation objects the compiler cannot vouch for).
    struct FocusTarget: @unchecked Sendable {
        let pid: pid_t
        let window: AXUIElement?
        let windowTitle: String?
        let element: AXUIElement?

        /// Window and field both known: only then can Return be aimed.
        var isVerifiable: Bool { window != nil && element != nil }

        /// Same process, the same window object with the same title (a browser tab or chat switch changes it), the same field.
        func sameAs(_ other: FocusTarget) -> Bool {
            guard pid == other.pid, windowTitle == other.windowTitle else { return false }
            guard let w = window, let ow = other.window, CFEqual(w, ow) else { return false }
            guard let e = element, let oe = other.element, CFEqual(e, oe) else { return false }
            return true
        }

        func stillFocused() -> Bool {
            guard let now = PasteOps.focusTarget() else { return false }
            return now.sameAs(self)
        }
    }

    static func focusTarget() -> FocusTarget? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        let window = AXQuick.element(AXQuick.attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as String))
        return FocusTarget(pid: pid, window: window, windowTitle: window.flatMap { AXQuick.string($0, kAXTitleAttribute as String) },
                           element: focusedElement())
    }

    /// The field shows this exact text: whole when short, head and tail when long (two prompts may start alike).
    static func fieldHolds(_ value: String, _ text: String) -> Bool {
        func squash(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let v = squash(value), t = squash(text)
        guard !t.isEmpty else { return false }
        if t.count <= 400 { return v.contains(t) }
        return v.contains(String(t.prefix(80))) && v.contains(String(t.suffix(80)))
    }

    /// The window and field the user said «да» to, by text; taken once by the paste.
    static let confirmedTarget = PendingTargets()

    static func focusedElement() -> AXUIElement? {
        AXQuick.element(AXQuick.attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as String))
    }

    static func focusedValue() -> String? {
        let system = AXUIElementCreateSystemWide()
        guard let el = AXQuick.element(AXQuick.attr(system, kAXFocusedUIElementAttribute as String)) else { return nil }
        return AXQuick.string(el, kAXValueAttribute as String)
    }

    typealias Saved = [[(NSPasteboard.PasteboardType, Data)]]

    /// Every type of every item, read while nobody changed the clipboard; nil when a part cannot be read.
    static func saveWhole(_ pb: NSPasteboard) -> Saved? {
        for _ in 0..<2 {
            let start = pb.changeCount
            var out: Saved = []
            var complete = true
            for item in pb.pasteboardItems ?? [] {
                var pairs: [(NSPasteboard.PasteboardType, Data)] = []
                for t in item.types {
                    guard let d = item.data(forType: t) else { complete = false; break }
                    pairs.append((t, d))
                }
                if !complete { break }
                out.append(pairs)
            }
            if !complete { return nil }
            if pb.changeCount == start { return out }
        }
        return nil
    }

    static func restore(_ saved: Saved, to pb: NSPasteboard) {
        pb.clearContents()
        guard !saved.isEmpty else { return }
        let items: [NSPasteboardItem] = saved.map { pairs in
            let item = NSPasteboardItem()
            for (t, d) in pairs { item.setData(d, forType: t) }
            return item
        }
        pb.writeObjects(items)
    }
}

/// The paste target captured when «да» was asked, per text. Old entries expire after 2 minutes.
final class PendingTargets: Sendable {
    private let byText = Guarded<[Int: (PasteOps.FocusTarget?, Date)]>([:])
    func set(_ target: PasteOps.FocusTarget?, for text: String) {
        byText.withLock { table in
            table = table.filter { Date().timeIntervalSince($0.value.1) < 120 }
            table[text.hashValue] = (target, Date())
        }
    }
    /// nil: nothing was asked for this text. .some(nil): asked, but the target could not be read then.
    func take(for text: String) -> PasteOps.FocusTarget?? {
        byText.withLock { table in
            guard let e = table.removeValue(forKey: text.hashValue), Date().timeIntervalSince(e.1) < 120 else { return nil }
            return .some(e.0)
        }
    }
}

/// A moment, shared between ops.
final class RecentMark: Sendable {
    private let at = Guarded<Date?>(nil)
    func mark() { at.withLock { $0 = Date() } }
    func within(_ seconds: TimeInterval) -> Bool { at.withLock { moment in moment.map { Date().timeIntervalSince($0) < seconds } ?? false } }
}
