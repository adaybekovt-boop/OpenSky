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
        let pb = NSPasteboard.general
        let saved = Self.save(pb)
        pb.clearContents()
        pb.setString(text, forType: .string)
        // Clipboard managers skip transient content: the prompt does not land in the user's clipboard history.
        pb.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
        let ours = pb.changeCount
        ctx.markFirst()
        Self.press(9, .maskCommand)      // ⌘V
        try? await Task.sleep(for: .milliseconds(350))   // apps read the pasteboard asynchronously
        if pb.changeCount == ours { Self.restore(saved, to: pb) }
        let chars = text.count
        guard op.args["submit"] == "1" else {
            return HandActionResult(tier: .keyEvents, summary: "Вставлено: \(chars) симв.")
        }
        try Task.checkCancellation()
        let probe = String(text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40))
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

    static func focusedValue() -> String? {
        let system = AXUIElementCreateSystemWide()
        guard let el = AXQuick.element(AXQuick.attr(system, kAXFocusedUIElementAttribute as String)) else { return nil }
        return AXQuick.string(el, kAXValueAttribute as String)
    }

    typealias Saved = [[(NSPasteboard.PasteboardType, Data)]]

    static func save(_ pb: NSPasteboard) -> Saved {
        (pb.pasteboardItems ?? []).map { item in item.types.compactMap { t in item.data(forType: t).map { (t, $0) } } }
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
