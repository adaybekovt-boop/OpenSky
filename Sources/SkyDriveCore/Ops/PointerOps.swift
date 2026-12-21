import AppKit
import ApplicationServices
import Foundation

/// Clicks, drags and scrolls at a point of the last screenshot: for what has no accessible element (canvases, games, web apps
/// that hide their buttons). The element under the point is still asked for its name, and a button that sends, pays or deletes
/// waits for «да» like any other click. The events go straight to the app under the point (as in mac-cua), so the person's
/// own pointer and focus do not move; only when no app owns the point do they go through the system, and the pointer comes back.
struct PointerOps: OperationHandler {
    let ops = ["mouse.click", "mouse.drag", "mouse.scroll"]

    func tier(of op: OpCall) -> HandTier { .keyEvents }

    static let noShot = "Сначала нужен свежий снимок экрана: точки берутся из него"

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        guard let p = try? Self.point(op, "x", "y") else { return .refuse(Self.noShot) }
        guard op.name != "mouse.scroll" else { return .proceed }
        let label = Self.label(at: p)
        if let label, let request = RiskTable.clickRequest(label: label) { return .confirm(request) }
        return .proceed
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        try KeyOps.requirePosting()
        let p = try Self.point(op, "x", "y")
        let home = CGEvent(source: nil)?.location
        ctx.markFirst()
        let target = CGRect(x: p.x - 8, y: p.y - 8, width: 16, height: 16)
        switch op.name {
        case "mouse.click":
            let right = op.args["button"] == "right"
            let count = max(1, min(3, Int(op.args["count"] ?? "1") ?? 1))
            try await Self.click(at: p, right: right, count: count)
            if let home { CGWarpMouseCursorPosition(home) }
            let name = Self.label(at: p).map { " «\($0.prefix(40))»" } ?? ""
            return HandActionResult(tier: .keyEvents, summary: (count == 2 ? "Двойной щелчок" : right ? "Правый щелчок" : "Щелчок") + name,
                                    visibleConfirmed: false, target: target)
        case "mouse.drag":
            let to = try Self.point(op, "to_x", "to_y")
            try await Self.drag(from: p, to: to)
            return HandActionResult(tier: .keyEvents, summary: "Перетащено", visibleConfirmed: false,
                                    target: CGRect(x: to.x - 8, y: to.y - 8, width: 16, height: 16))
        case "mouse.scroll":
            let dy = Int32(max(-3000, min(3000, Int(op.args["dy"] ?? "0") ?? 0)))
            let dx = Int32(max(-3000, min(3000, Int(op.args["dx"] ?? "0") ?? 0)))
            guard dx != 0 || dy != 0 else { throw HandError.actionFailed("Не сказано, куда прокрутить") }
            try await Self.scroll(at: p, dx: dx, dy: dy)
            if let home { CGWarpMouseCursorPosition(home) }
            return HandActionResult(tier: .keyEvents, summary: "Прокрутка", visibleConfirmed: false, target: target)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    /// The screen point of a pixel of the last screenshot.
    static func point(_ op: OpCall, _ xKey: String, _ yKey: String) throws -> CGPoint {
        guard let g = LastShot.current() else { throw HandError.actionFailed(noShot) }
        guard let x = Double(op.args[xKey] ?? ""), let y = Double(op.args[yKey] ?? ""), let p = g.point(x: x, y: y) else {
            throw HandError.actionFailed("Точка вне снимка экрана")
        }
        return p
    }

    /// The name of what is under the point (title, description or value), when Accessibility tells it.
    static func label(at p: CGPoint) -> String? {
        guard AXIsProcessTrusted() else { return nil }
        let system = AXUIElementCreateSystemWide()
        AXUIElementSetMessagingTimeout(system, 0.5)
        var element: AXUIElement?
        guard AXUIElementCopyElementAtPosition(system, Float(p.x), Float(p.y), &element) == .success, let element else { return nil }
        for attribute in [kAXTitleAttribute, kAXDescriptionAttribute, kAXValueAttribute] {
            if let s = AXQuick.string(element, attribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty { return s }
        }
        return nil
    }

    /// The app whose window is under the point (front to back, ordinary windows only), not SkyDrive itself.
    static func owner(at p: CGPoint) -> pid_t? {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] else { return nil }
        let me = ProcessInfo.processInfo.processIdentifier
        for info in list {
            guard (info[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let raw = info[kCGWindowBounds as String] as? [String: Any],
                  let bounds = CGRect(dictionaryRepresentation: raw as CFDictionary), bounds.contains(p),
                  let pid = (info[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value, pid != me else { continue }
            return pid
        }
        return nil
    }

    /// Where the events of the current gesture go: one app, or the system (nil). Set once per gesture.
    nonisolated(unsafe) private static var target: pid_t?

    private static func post(_ type: CGEventType, _ p: CGPoint, _ button: CGMouseButton, clicks: Int = 1) {
        guard let e = CGEvent(mouseEventSource: CGEventSource(stateID: .privateState), mouseType: type, mouseCursorPosition: p, mouseButton: button) else { return }
        e.setIntegerValueField(.mouseEventClickState, value: Int64(clicks))
        SyntheticEvent.tag(e)
        if let pid = target { e.postToPid(pid) } else { e.post(tap: .cghidEventTap) }
    }

    static func click(at p: CGPoint, right: Bool, count: Int) async throws {
        target = owner(at: p)
        let (down, up): (CGEventType, CGEventType) = right ? (.rightMouseDown, .rightMouseUp) : (.leftMouseDown, .leftMouseUp)
        let button: CGMouseButton = right ? .right : .left
        post(.mouseMoved, p, button)
        try await Task.sleep(for: .milliseconds(30))
        for i in 1...count {
            post(down, p, button, clicks: i)
            post(up, p, button, clicks: i)
            if i < count { try await Task.sleep(for: .milliseconds(60)) }
        }
        try await Task.sleep(for: .milliseconds(60))
    }

    static func drag(from a: CGPoint, to b: CGPoint) async throws {
        target = owner(at: a)
        post(.mouseMoved, a, .left)
        try await Task.sleep(for: .milliseconds(30))
        post(.leftMouseDown, a, .left)
        let steps = 12
        for i in 1...steps {
            try Task.checkCancellation()
            let t = Double(i) / Double(steps)
            post(.leftMouseDragged, CGPoint(x: a.x + (b.x - a.x) * t, y: a.y + (b.y - a.y) * t), .left)
            try await Task.sleep(for: .milliseconds(16))
        }
        post(.leftMouseUp, b, .left)
        try await Task.sleep(for: .milliseconds(60))
    }

    static func scroll(at p: CGPoint, dx: Int32, dy: Int32) async throws {
        target = owner(at: p)
        post(.mouseMoved, p, .left)
        try await Task.sleep(for: .milliseconds(30))
        guard let e = CGEvent(scrollWheelEvent2Source: CGEventSource(stateID: .privateState), units: .pixel, wheelCount: 2, wheel1: -dy, wheel2: -dx, wheel3: 0) else { return }
        e.location = p
        SyntheticEvent.tag(e)
        if let pid = target { e.postToPid(pid) } else { e.post(tap: .cghidEventTap) }
        try await Task.sleep(for: .milliseconds(80))
    }
}
