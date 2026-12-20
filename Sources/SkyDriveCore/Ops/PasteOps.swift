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
        if op.args["submit"] == "1", let front = NSWorkspace.shared.frontmostApplication, let id = front.bundleIdentifier, Self.messengers.contains(id) {
            return .confirm(ConfirmationRequest(action: "Отправить сообщение в \(front.localizedName ?? id)"))
        }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let text = try OpArgs.string(op, "text")
        if let why = TypedTextGuard.refusal(for: text) { throw HandError.actionFailed(why) }
        try KeyOps.requirePosting()
        let probe = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
        // Where the text goes: the front app and its focused element. Return is pressed only if they are still the same.
        let target = Self.focusTarget()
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
        ctx.markFirst()
        Self.press(9, .maskCommand)      // ⌘V
        // Apps read the pasteboard asynchronously: wait until the field shows the text (or at most 600 ms), then give the clipboard back.
        try? await Task.sleep(for: .milliseconds(120))
        for _ in 0..<10 {
            if let v = Self.focusedValue(), !probe.isEmpty, v.contains(probe) { break }
            try? await Task.sleep(for: .milliseconds(50))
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
        // Focus moved to another app or field while pasting: Return would go to someone else. Not sent.
        if let target, !target.stillFocused() {
            return HandActionResult(tier: .keyEvents, summary: "\(how.capitalized), но не отправлено: фокус сменился", visibleConfirmed: false,
                                    reply: "Текст \(how), но фокус ушёл в другое место, поэтому я не отправил. Проверьте поле и отправьте сами.")
        }
        let before = Self.focusedValue()
        Self.press(36, [])               // Return, once
        try? await Task.sleep(for: .milliseconds(700))
        let after = Self.focusedValue()
        // Readable field that still holds the text: the send did not happen. Never press again on our own.
        if let after, !probe.isEmpty, after.contains(probe) {
            return HandActionResult(tier: .keyEvents, summary: "Вставлено, но не отправлено: текст остался в поле", visibleConfirmed: false,
                                    reply: "Текст вставлен, но отправка не прошла. Нажмите «Отправить» сами.")
        }
        let verified = before?.contains(probe) == true && after != nil
        return HandActionResult(tier: .keyEvents, summary: verified ? "Вставлено и отправлено: \(chars) симв." : "Вставлено, нажат Return: \(chars) симв.",
                                visibleConfirmed: verified, visualEvidence: verified ? .accessibilityEvent : nil)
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

    struct FocusTarget {
        let pid: pid_t
        let element: AXUIElement?
        func stillFocused() -> Bool {
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return false }
            guard let element else { return true }        // unreadable field: the app is the best we can check
            guard let now = PasteOps.focusedElement() else { return true }
            return CFEqual(now, element)
        }
    }

    static func focusTarget() -> FocusTarget? {
        guard let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier else { return nil }
        return FocusTarget(pid: pid, element: focusedElement())
    }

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

/// A moment, shared between ops.
final class RecentMark: @unchecked Sendable {
    private let lock = NSLock()
    private var at: Date?
    func mark() { lock.withLock { at = Date() } }
    func within(_ seconds: TimeInterval) -> Bool { lock.withLock { at.map { Date().timeIntervalSince($0) < seconds } ?? false } }
}
