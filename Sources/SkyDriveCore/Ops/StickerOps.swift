import Foundation

/// «оставь стикер»: a short note pinned next to something on screen (the weather, a button, a line of text).
/// The agent only shows it; nothing in the app underneath is touched, so it needs no permission.
struct StickerOps: OperationHandler {
    let ops = ["ui.sticker", "ui.stickers_clear"]
    static let maxChars = 140

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        if op.name == "ui.stickers_clear" {
            ctx.events?.emit(.stickersCleared)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Стикеры убраны")
        }
        var text = try OpArgs.string(op, "text").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw HandError.actionFailed("Пустой стикер") }
        if text.count > Self.maxChars { text = String(text.prefix(Self.maxChars - 1)) + "…" }
        let near = Self.anchor(op, ax: ctx.hands.ax)
        ctx.markFirst()
        ctx.events?.emit(.sticker(text: text, near: near))
        return HandActionResult(tier: .urlAndWorkspace, summary: near == nil ? "Стикер на экране" : "Стикер у элемента")
    }

    /// The element it points at: a ref from the last window read, or an element whose name contains `name`.
    /// Nil: no target, the sticker goes to the top of the screen.
    static func anchor(_ op: OpCall, ax: AccessibilityHand) -> CGRect? {
        if let r = op.args["ref"].map({ $0.replacingOccurrences(of: "@", with: "") }).flatMap({ Int($0) }),
           let frame = ax.elementFrame(ref: r) { return frame }
        if let name = op.args["name"]?.trimmingCharacters(in: .whitespaces).lowercased(), !name.isEmpty,
           let el = ax.snapshotEngine.latestSnapshot()?.elements.first(where: { $0.title.lowercased().contains(name) && $0.frame != nil }) {
            return el.frame
        }
        return nil
    }
}
