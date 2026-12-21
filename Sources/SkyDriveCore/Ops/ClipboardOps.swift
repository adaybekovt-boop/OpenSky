import AppKit
import Foundation

struct ClipboardOps: OperationHandler {
    let ops = ["clip.read", "clip.set", "clip.clear", "clip.open_url", "clip.search", "clip.restore"]

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let pb = NSPasteboard.general
        ctx.markFirst()
        switch op.name {
        case "clip.read":
            guard let s = pb.string(forType: .string), !s.isEmpty else {
                return HandActionResult(tier: .urlAndWorkspace, summary: "Буфер пуст", reply: "Буфер обмена пуст")
            }
            let shown = s.count > 400 ? String(s.prefix(400)) + "…" : s
            return HandActionResult(tier: .urlAndWorkspace, summary: "В буфере: \(s.count) симв.", reply: shown)
        case "clip.set":
            let t = try OpArgs.string(op, "text")
            let back = Self.undoRecord(previous: pb.string(forType: .string), title: "Скопировано в буфер")
            pb.clearContents()
            pb.setString(t, forType: .string)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Скопировано в буфер: \(t.count) симв.").withUndo(back)
        case "clip.clear":
            let back = Self.undoRecord(previous: pb.string(forType: .string), title: "Буфер очищен")
            pb.clearContents()
            return HandActionResult(tier: .urlAndWorkspace, summary: "Буфер очищен").withUndo(back)
        case "clip.restore":
            // Undo of clip.set / clip.clear: the earlier text comes back (or the clipboard is emptied, as it was).
            pb.clearContents()
            if op.args["empty"] != "1", let t = op.args["text"] { pb.setString(t, forType: .string) }
            return HandActionResult(tier: .urlAndWorkspace, summary: "Буфер обмена возвращён")
        case "clip.open_url":
            let raw = (pb.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = Self.extractURL(raw) else { throw HandError.actionFailed("В буфере нет ссылки") }
            let r = try await ctx.hands.url.openURL(url, inApp: nil, activates: true, onFirstAction: nil)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Открыто: \(url.absoluteString)", visibleConfirmed: r.visibleConfirmed, visualEvidence: r.visualEvidence)
        case "clip.search":
            // «переведи его на русский»: copy what is selected first, wait until the pasteboard really changed.
            if op.args["copy_selection"] == "1" {
                let before = pb.changeCount
                let src = CGEventSource(stateID: .combinedSessionState)
                for down in [true, false] {
                    guard let e = CGEvent(keyboardEventSource: src, virtualKey: 8, keyDown: down) else { continue }
                    e.flags = .maskCommand
                    SyntheticEvent.tag(e)
                    e.post(tap: .cghidEventTap)
                }
                for _ in 0..<14 where pb.changeCount == before { try await Task.sleep(for: .milliseconds(50)) }
                guard pb.changeCount != before else { throw HandError.actionFailed("Ничего не выделено") }
            }
            let text = (pb.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { throw HandError.actionFailed("Буфер пуст") }
            let tpl = op.args["template"].flatMap { $0.isEmpty ? nil : $0 } ?? "https://www.google.com/search?q={q}"
            let q = CommandLibrary.percentEncode(String(text.prefix(300)))
            guard let url = URL(string: tpl.replacingOccurrences(of: "{q}", with: q).replacingOccurrences(of: "@Q@", with: q)) else { throw HandError.invalidURL(tpl) }
            let r = try await ctx.hands.url.openURL(url, inApp: nil, activates: true, onFirstAction: nil)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Поиск: \(text.prefix(40))", visibleConfirmed: r.visibleConfirmed, visualEvidence: r.visualEvidence)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    /// The clipboard text as it was, to put back. Only plain text is kept (a picture or files are not copied around).
    static func undoRecord(previous: String?, title: String) -> UndoRecord {
        if let previous { return UndoRecord(title: title, inverse: [OpCall("clip.restore", ["text": previous])]) }
        return UndoRecord(title: title, inverse: [OpCall("clip.restore", ["empty": "1"])])
    }

    static func extractURL(_ s: String) -> URL? {
        if s.hasPrefix("http://") || s.hasPrefix("https://"), let u = URL(string: s) { return u }
        let first = s.split(whereSeparator: { $0.isWhitespace }).first.map(String.init) ?? s
        if first.contains("."), !first.hasPrefix("."), !first.hasSuffix("."), let tld = first.split(separator: ".").last, tld.count >= 2, tld.allSatisfy({ $0.isLetter }) {
            return URL(string: "https://\(first)")
        }
        return nil
    }
}
