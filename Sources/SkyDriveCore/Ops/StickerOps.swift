import Foundation

/// «оставь стикер»: a short note pinned next to something on screen (the weather, a button, a line of text).
/// The agent only shows it; nothing in the app underneath is touched, so it needs no permission.
struct StickerOps: OperationHandler {
    let ops = ["ui.sticker", "ui.stickers_clear", "ui.annotate"]
    static let maxChars = 140

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        if op.name == "ui.annotate" {
            let a = try Self.annotation(op, ax: ctx.hands.ax)
            ctx.markFirst()
            ctx.events?.emit(.annotation(a))
            return HandActionResult(tier: .urlAndWorkspace, summary: a.kind == .arrow ? "Стрелка на экране" : "Отмечено на экране")
        }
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

    /// What to draw, in screen points: an element from the last window read (ref), or pixels of the last screenshot.
    /// A ring or a box takes x, y, width, height; an arrow goes from (x, y) to (to_x, to_y), or ends at the element.
    static func annotation(_ op: OpCall, ax: AccessibilityHand) throws -> Annotation {
        let kind = Annotation.Kind(rawValue: (op.args["shape"] ?? "circle").lowercased()) ?? .circle
        var label = op.args["label"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let l = label, l.isEmpty { label = nil }
        if let l = label, l.count > 60 { label = String(l.prefix(59)) + "…" }
        let element: CGRect? = op.args["ref"].map { $0.replacingOccurrences(of: "@", with: "") }.flatMap { Int($0) }.flatMap { ax.elementFrame(ref: $0) }
        let shot = LastShot.current()
        func num(_ k: String) -> Double? { op.args[k].flatMap { Double($0) } }
        switch kind {
        case .circle, .box:
            if let r = element { return Annotation(kind: kind, from: CGPoint(x: r.minX - 6, y: r.minY - 6), to: CGPoint(x: r.maxX + 6, y: r.maxY + 6), label: label) }
            guard let g = shot, let x = num("x"), let y = num("y"),
                  let r = g.rect(x: x, y: y, width: num("width") ?? 60, height: num("height") ?? 60) else { throw HandError.actionFailed("Не понял, что отметить") }
            return Annotation(kind: kind, from: CGPoint(x: r.minX, y: r.minY), to: CGPoint(x: r.maxX, y: r.maxY), label: label)
        case .arrow:
            let end: CGPoint? = element.map { CGPoint(x: $0.midX, y: $0.midY) } ?? {
                guard let g = shot, let x = num("to_x") ?? num("x"), let y = num("to_y") ?? num("y") else { return nil }
                return g.point(x: x, y: y)
            }()
            guard let end else { throw HandError.actionFailed("Не понял, куда показать") }
            let start: CGPoint = {
                if num("to_x") != nil, let g = shot, let x = num("x"), let y = num("y"), let p = g.point(x: x, y: y) { return p }
                return CGPoint(x: end.x - 120, y: end.y - 90)      // from up and left, the way people point
            }()
            return Annotation(kind: .arrow, from: start, to: end, label: label)
        }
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
