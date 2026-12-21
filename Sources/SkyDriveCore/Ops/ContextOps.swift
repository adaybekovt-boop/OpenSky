import AppKit
import ApplicationServices
import Foundation

/// selected_context: the text the user has selected in any app — read it, replace it, or add to it.
/// Accessibility first (no clipboard touched); apps that hide the selection (Electron, some web views) get a
/// transient ⌘C / ⌘V, and the user's clipboard comes back whole.
struct SelectionOps: OperationHandler {
    let ops = ["sel.read", "sel.replace", "sel.append", "sel.undo"]

    func tier(of op: OpCall) -> HandTier { op.name == "sel.read" ? .accessibility : .keyEvents }

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        guard op.name != "sel.read" else { return .proceed }
        let text = op.args["text"] ?? ""
        if text.isEmpty { return .refuse("Нечего вставлять") }
        if let why = TypedTextGuard.refusal(for: text) { return .refuse(why) }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        switch op.name {
        case "sel.read":
            ctx.markFirst()
            let text = try await Self.readSelection()
            return HandActionResult(tier: .accessibility, summary: "Выделено: \(text.count) симв.", detail: text)
        case "sel.replace":
            let text = try OpArgs.string(op, "text")
            ctx.markFirst()
            // What was selected is read first: «отмени» puts it back (when the field cannot be read there is nothing to put back).
            let original = Self.axSelectedText()
            let undo = original.map { SelectionUndo.record(title: "Выделение заменено", inserted: text, original: $0) }
            if Self.axReplaceSelection(with: text) {
                return HandActionResult(tier: .accessibility, summary: "Выделение заменено: \(text.count) симв.").withUndo(undo)
            }
            // A paste replaces the selection in every app that has one.
            let pasted = try await PasteOps().perform(OpCall("text.paste", ["text": text]), context: ctx)
            return pasted.undo == nil ? pasted.withUndo(undo) : pasted
        case "sel.append":
            let text = try OpArgs.string(op, "text")
            ctx.markFirst()
            if let sel = Self.axSelectedText(), !sel.isEmpty, Self.axReplaceSelection(with: sel + text) {
                return HandActionResult(tier: .accessibility, summary: "Добавлено после выделения: \(text.count) симв.")
                    .withUndo(SelectionUndo.record(title: "Текст добавлен", inserted: sel + text, original: sel))
            }
            // → moves the caret to the end of the selection without deleting it; then the text goes in there.
            try KeyOps.requirePosting()
            PasteOps.press(124, [])
            try await Task.sleep(for: .milliseconds(40))
            let pasted = try await PasteOps().perform(OpCall("text.paste", ["text": text]), context: ctx)
            return pasted.undo == nil ? pasted.withUndo(SelectionUndo.record(title: "Текст добавлен", inserted: text, original: "")) : pasted
        case "sel.undo":
            // The text that was put in is found in the field again (only when it is there once) and the old text takes its place.
            let inserted = try OpArgs.string(op, "inserted")
            let original = op.args["original"] ?? ""
            ctx.markFirst()
            guard let el = PasteOps.focusedElement(), let value = AXQuick.string(el, kAXValueAttribute as String) else {
                throw HandError.actionFailed("Не вижу поле с этим текстом. Верните его сами: ⌘Z")
            }
            guard let found = SelectionUndo.locate(inserted, in: value) else {
                throw HandError.actionFailed("Вставленный текст в поле не найден или встречается дважды. Верните его сами: ⌘Z")
            }
            var range = CFRange(location: found.location, length: found.length)
            guard let axRange = AXValueCreate(.cfRange, &range),
                  AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, axRange) == .success,
                  AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, original as CFString) == .success else {
                throw HandError.actionFailed("Поле не даёт заменить текст. Верните его сами: ⌘Z")
            }
            return HandActionResult(tier: .accessibility, summary: "Прежний текст возвращён")
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    static func axSelectedText() -> String? {
        guard let el = PasteOps.focusedElement() else { return nil }
        return AXQuick.string(el, kAXSelectedTextAttribute as String)
    }

    /// The selection, by Accessibility or, failing that, by a transient ⌘C.
    static func readSelection() async throws -> String {
        if let t = axSelectedText(), !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return t }
        try KeyOps.requirePosting()
        let pb = NSPasteboard.general
        guard let saved = PasteOps.saveWhole(pb) else {
            throw HandError.actionFailed("Буфер обмена сейчас не сохранить целиком, поэтому выделение не прочитано")
        }
        let before = pb.changeCount
        PasteOps.press(8, .maskCommand)                    // ⌘C
        for _ in 0..<14 where pb.changeCount == before { try await Task.sleep(for: .milliseconds(50)) }
        guard pb.changeCount != before else { throw HandError.actionFailed("Ничего не выделено") }
        let copiedCount = pb.changeCount
        let text = pb.string(forType: .string) ?? ""
        // The person may have copied something of their own in the meantime: that is not ours to overwrite.
        if pb.changeCount == copiedCount { PasteOps.restore(saved, to: pb) }
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw HandError.actionFailed("Ничего не выделено") }
        return text
    }

    /// Writes the selected text through Accessibility. True only when the field took it (or cannot be read back):
    /// an app that accepts the call and changes nothing gets the paste instead.
    static func axReplaceSelection(with text: String) -> Bool {
        guard let el = PasteOps.focusedElement() else { return false }
        var settable: DarwinBoolean = false
        guard AXUIElementIsAttributeSettable(el, kAXSelectedTextAttribute as CFString, &settable) == .success, settable.boolValue else { return false }
        let before = AXQuick.string(el, kAXValueAttribute as String)
        guard AXUIElementSetAttributeValue(el, kAXSelectedTextAttribute as CFString, text as CFString) == .success else { return false }
        guard let after = AXQuick.string(el, kAXValueAttribute as String) else { return true }
        return after != before && PasteOps.fieldHolds(after, text)
    }
}

/// system_context: one short line about where the user is — app, window, page, selection, sound, theme.
/// About a millisecond for the local parts; a browser's URL is one short script.
struct SystemContextOps: OperationHandler {
    let ops = ["sys.context"]

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        let front = NSWorkspace.shared.frontmostApplication
        let name = front?.localizedName ?? front?.bundleIdentifier ?? "неизвестно"
        let bundle = front?.bundleIdentifier ?? ""
        var parts = ["приложение: \(name)" + (bundle.isEmpty ? "" : " (\(bundle))")]
        if SensitiveWindowShield.frontRefusal() != nil {
            parts.append("окно защищено: менеджер паролей или запрос пароля, содержимое не читаю")
            return HandActionResult(tier: .urlAndWorkspace, summary: "Контекст: \(name)", detail: parts.joined(separator: "; "))
        }
        if let pid = front?.processIdentifier, AXIsProcessTrusted() {
            if let w = AXQuick.element(AXQuick.attr(AXUIElementCreateApplication(pid), kAXFocusedWindowAttribute as String)),
               let title = AXQuick.string(w, kAXTitleAttribute as String), !title.isEmpty {
                parts.append("окно: «\(title.prefix(120))»")
            }
            if let sel = SelectionOps.axSelectedText(), !sel.isEmpty { parts.append("выделено \(sel.count) симв.") }
        }
        if let page = await Self.browserPage(bundle: bundle, script: ctx.hands.script) { parts.append(page) }
        if bundle == "com.apple.finder",
           let n = try? await ctx.hands.script.runSource("tell application \"Finder\" to return count of (get selection)"), let c = Int(n), c > 0 {
            parts.append("в Finder выбрано: \(c)")
        }
        if let v = try? await ctx.hands.script.runSource("set s to get volume settings\nreturn ((output volume of s) as text) & \",\" & ((output muted of s) as text)") {
            let f = v.split(separator: ",").map(String.init)
            if f.count == 2 { parts.append("звук: \(f[0])%" + (f[1] == "true" ? ", выключен" : "")) }
        }
        parts.append("тема: \(SystemOps.isDark() ? "тёмная" : "светлая")")
        return HandActionResult(tier: .urlAndWorkspace, summary: "Контекст: \(name)", detail: parts.joined(separator: "; "))
    }

    /// The front tab of a browser in front: URL and title, or nil.
    static func browserPage(bundle: String, script: ScriptHand) async -> String? {
        let src: String
        if SafariBackend.handles(bundle) {
            src = "tell application id \"\(bundle)\" to return ((URL of current tab of front window) as text) & (ASCII character 31) & ((name of current tab of front window) as text)"
        } else if AppEntry.chromiumLike(bundle) {
            src = "tell application id \"\(bundle)\" to return ((URL of active tab of front window) as text) & (ASCII character 31) & ((title of active tab of front window) as text)"
        } else {
            return nil
        }
        guard let raw = try? await script.runSource(src) else { return nil }
        let f = raw.split(separator: Character(UnicodeScalar(31)), omittingEmptySubsequences: false).map(String.init)
        guard let url = f.first, !url.isEmpty else { return nil }
        return "вкладка: \(url)" + (f.count > 1 && !f[1].isEmpty ? " «\(f[1].prefix(100))»" : "")
    }
}

/// spotlight_search: files from the system index in milliseconds, instead of walking folders.
struct SpotlightOps: OperationHandler {
    let ops = ["fs.spotlight"]

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let folder = op.args["folder"].flatMap { $0.isEmpty ? nil : $0 } ?? ctx.options.searchRoots?.first?.path
        guard let args = SpotlightQuery.arguments(query: op.args["query"] ?? "", kind: op.args["kind"], folder: folder,
                                                  recentDays: Int(op.args["recent_days"] ?? ""), home: home) else {
            throw HandError.actionFailed("Что искать? Нужно слово из названия, тип файла или срок")
        }
        ctx.markFirst()
        let out = try await SystemOps.runProcess("/usr/bin/mdfind", args, timeout: 8)
        guard out.status == 0 else { throw HandError.actionFailed("Spotlight не ответил (код \(out.status))") }
        let found = SpotlightQuery.results(out.stdout, home: home)
        if found.isEmpty {
            return HandActionResult(tier: .urlAndWorkspace, summary: "Ничего не нашёл", detail: "(ничего не найдено)")
        }
        return HandActionResult(tier: .urlAndWorkspace, summary: "Найдено файлов: \(found.count)", detail: found.joined(separator: "\n"))
    }
}

extension AppEntry {
    /// Chromium-family bundle ids (the same test as `isChromium`, for an id without a catalog entry).
    static func chromiumLike(_ bundleID: String) -> Bool {
        AppEntry(bundleID: bundleID, englishName: "", localizedName: "", aliases: [], appURL: URL(fileURLWithPath: "/"),
                 urlSchemes: [], hasScriptingDictionary: false).isChromium
    }
}
