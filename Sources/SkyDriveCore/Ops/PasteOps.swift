import AppKit
import ApplicationServices
import Foundation

/// «вставь этот промпт в Gemini и отправь»: the exact text goes in through the pasteboard in one step
/// (typing a long prompt key by key takes seconds), and the user's clipboard comes back afterwards.
/// With submit, read back the entire field before the one Return. Do not infer delivery from the key event.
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
        guard op["submit"] == "1" else { return .proceed }
        let app = NSWorkspace.shared.frontmostApplication
        guard !TelegramIntent.handles(app?.bundleIdentifier) else { return .refuse(InputPolicy.manual) }
        return .confirm(ConfirmationRequest(action: "Вставить текст и нажать Return", recipient: app?.localizedName, detail: text))
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let text = try OpArgs.string(op, "text")
        if let why = TypedTextGuard.refusal(for: text) { throw HandError.actionFailed(why) }
        try KeyOps.requirePosting()
        try ctx.inputTarget?.validate()
        let submit = op["submit"] == "1"
        if let why = InputPolicy.refusal(op, bundle: NSWorkspace.shared.frontmostApplication?.bundleIdentifier, target: ctx.inputTarget) {
            throw HandError.actionFailed(why)
        }
        guard let target = Self.focusTarget(), target.isVerifiable, target.isTextInput, !target.secure,
              let before = Self.focusedValue(), let proof = InsertionEvidence(before: before, selection: target.selection, text: text),
              !submit || (before.isEmpty && ctx.confirmed && ctx.inputTarget != nil &&
                          !TelegramIntent.handles(NSWorkspace.shared.frontmostApplication?.bundleIdentifier))
        else { throw HandError.actionFailed("Проверь поле ввода. Не удалось убедиться, что текст можно вставить безопасно.") }

        let pb = NSPasteboard.general
        if text.contains(where: \.isNewline) {
            try await Self.insertMultiline(text, target: target, proof: proof, context: ctx)
        } else if let saved = Self.saveWhole(pb) {
            let item = NSPasteboardItem()
            item.setString(text, forType: .string)
            item.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            try Task.checkCancellation()
            try ctx.inputTarget?.validate()
            guard target.stillFocused() else { throw HandError.actionFailed(ObservedWindow.changed) }
            pb.clearContents()
            guard pb.writeObjects([item]) else {
                Self.restore(saved, to: pb)
                throw HandError.actionFailed("Не удалось положить текст в буфер обмена")
            }
            let ours = pb.changeCount
            defer { if pb.changeCount == ours { Self.restore(saved, to: pb) } }
            let changed = await Self.valueWait()
            try Task.checkCancellation()
            try ctx.inputTarget?.validate()
            guard pb.changeCount == ours, target.stillFocused(), Self.focusedValue() == before,
                  !TypedTextGuard.focusedElementIsSecure() else { throw HandError.actionFailed(ObservedWindow.changed) }
            ctx.markFirst()
            Self.press(9, .maskCommand)
            if let changed, target.stillFocused(), !proof.matches(Self.focusedValue()) {
                _ = await changed.wait(timeout: .milliseconds(350))
            }
            try await Self.verify(proof, target: target)
        } else {
            _ = try await KeyOps().perform(OpCall("keys.type", ["text": text]), context: ctx)
            try await Self.verify(proof, target: target)
        }
        guard submit else {
            return HandActionResult(tier: .keyEvents, summary: "Вставлено: \(text.count) симв.", visualEvidence: .targetActive)
        }
        // Exactly one Return, never a second attempt via a fuzzy "Send" button.
        try Task.checkCancellation()
        guard target.stillFocused(), !TypedTextGuard.focusedElementIsSecure(),
              InsertionEvidence.canSubmit(value: Self.focusedValue(), text: text), target.stillFocused() else {
            throw HandError.actionFailed("Содержимое поля или окно изменилось. Return не нажат.")
        }
        try Task.checkCancellation()
        Self.press(36, [])
        throw HandError.actionFailed("Нажат Return. Отправку подтвердить не удалось. Проверь результат вручную.")
    }

    /// Shift+Return is a send shortcut in some apps. Insert line breaks
    /// literally into a writable selection. Never fall back to a key event.
    static func insertMultiline(_ text: String, target: FocusTarget, proof: InsertionEvidence, context: ExecContext) async throws {
        let manual = HandError.actionFailed("Не удалось проверить многострочный ввод. Проверь поле вручную.")
        var settable: DarwinBoolean = false
        guard let field = target.element, target.isTextInput, !target.secure,
              AXUIElementIsAttributeSettable(field, kAXSelectedTextAttribute as CFString, &settable) == .success,
              settable.boolValue else { throw manual }
        try context.inputTarget?.validate()
        guard target.stillFocused(), !TypedTextGuard.focusedElementIsSecure() else { throw manual }
        context.markFirst()
        try Task.checkCancellation()
        guard AXUIElementSetAttributeValue(field, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { throw manual }
        try await verify(proof, target: target)
    }

    static func verify(_ proof: InsertionEvidence, target: FocusTarget) async throws {
        for delay in [0, 25, 60, 120, 200] {
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            try Task.checkCancellation()
            guard target.stillFocused(), !TypedTextGuard.focusedElementIsSecure() else {
                throw HandError.actionFailed(ObservedWindow.changed)
            }
            if proof.matches(focusedValue()), target.stillFocused() { return }
        }
        throw HandError.actionFailed("Не удалось подтвердить точный текст в поле. Проверь его вручную.")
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

    // Not Sendable on its own: it holds AXUIElement references (Core Foundation objects the compiler cannot vouch for).
    struct FocusTarget: @unchecked Sendable {
        let pid: pid_t
        let window: AXUIElement?
        let windowTitle: String?
        let document: String?
        let element: AXUIElement?
        let role: String
        let subrole: String
        let label: String

        var isTextInput: Bool { AXRoleMapper.textInputRoles.contains(role) }
        var secure: Bool { role == "AXSecureTextField" || subrole == "AXSecureTextField" }

        var selection: NSRange? {
            guard let element, let v = AXQuick.attr(element, kAXSelectedTextRangeAttribute as String),
                  CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
            let value = unsafeBitCast(v, to: AXValue.self)
            var r = CFRange(location: 0, length: 0)
            guard AXValueGetType(value) == .cfRange, AXValueGetValue(value, .cfRange, &r),
                  r.location >= 0, r.length >= 0 else { return nil }
            return NSRange(location: r.location, length: r.length)
        }

        /// Window and field both known: only then can Return be aimed.
        var isVerifiable: Bool { window != nil && element != nil }

        /// Same process, the same window object with the same title (a browser tab or chat switch changes it), the same field.
        func sameAs(_ other: FocusTarget) -> Bool {
            guard pid == other.pid, windowTitle == other.windowTitle, document == other.document,
                  role == other.role, subrole == other.subrole, label == other.label, !other.secure else { return false }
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
        guard let field = focusedElement() else { return nil }
        var owner: pid_t = 0
        guard AXUIElementGetPid(field, &owner) == .success, owner == pid else { return nil }
        return FocusTarget(pid: pid, window: window, windowTitle: window.flatMap { AXQuick.string($0, kAXTitleAttribute as String) },
                           document: window.flatMap { AXQuick.string($0, kAXDocumentAttribute as String) }, element: field,
                           role: AXQuick.string(field, kAXRoleAttribute as String) ?? "",
                           subrole: AXQuick.string(field, kAXSubroleAttribute as String) ?? "",
                           label: AXQuick.string(field, kAXTitleAttribute as String) ?? AXQuick.string(field, kAXDescriptionAttribute as String) ?? "")
    }

    /// Whitespace-insensitive comparison for previews only. Submission always uses the full UTF-8 payload.
    static func fieldHolds(_ value: String, _ text: String) -> Bool {
        func squash(_ s: String) -> String { s.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
        let v = squash(value), t = squash(text)
        guard !t.isEmpty else { return false }
        return v == t
    }

    static func focusedElement() -> AXUIElement? {
        AXQuick.element(AXQuick.attr(AXUIElementCreateSystemWide(), kAXFocusedUIElementAttribute as String))
    }

    static func focusedValue() -> String? {
        let system = AXUIElementCreateSystemWide()
        guard let el = AXQuick.element(AXQuick.attr(system, kAXFocusedUIElementAttribute as String)) else { return nil }
        guard AXQuick.string(el, kAXSubroleAttribute as String) != "AXSecureTextField",
              AXQuick.string(el, kAXRoleAttribute as String) != "AXSecureTextField" else { return nil }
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

extension SwiftAXSnapshotEngine: InputTargetProviding {
    func inputTarget() throws -> InputTarget {
        guard isAccessibilityTrusted(), let focus = PasteOps.focusTarget(), focus.isVerifiable, !focus.secure else {
            throw HandError.actionFailed("Не удалось проверить активное окно и поле. Проверь Универсальный доступ.")
        }
        let selection = focus.selection
        // Compare locally and only while the operation is pending. Never retain a field's contents.
        let digest = focus.isTextInput ? InputTarget.valueStamp(PasteOps.focusedValue()) : nil
        return InputTarget(window: focus.windowTitle ?? "", label: focus.label, role: focus.role, secure: focus.secure,
                           contentReadable: !focus.isTextInput || digest != nil) {
            guard focus.stillFocused(), selection == focus.selection else { return false }
            return !focus.isTextInput || digest == InputTarget.valueStamp(PasteOps.focusedValue())
        }
    }
}
