import AppKit
import ApplicationServices
import Foundation

/// Menu bar helpers over Accessibility. Own-process queries work without trust; foreign apps need it.
enum AXMenuTools {
    struct Item {
        let path: [String]
        let element: AXUIElement
        let enabled: Bool
        var title: String { path.last ?? "" }
        var fullPath: String { path.joined(separator: " → ") }
    }

    static func requireTrust(for pid: pid_t) throws {
        if pid != getpid(), !AXIsProcessTrusted() {
            throw HandError.accessibilityPermissionDenied
        }
    }

    private static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as AnyObject?
    }

    static func items(pid: pid_t, maxItems: Int = 800) throws -> [Item] {
        try requireTrust(for: pid)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.6)
        guard let bar = attr(app, kAXMenuBarAttribute as String), CFGetTypeID(bar) == AXUIElementGetTypeID() else { throw HandError.actionFailed("У приложения нет строки меню") }
        var out: [Item] = []
        func walk(_ el: AXUIElement, _ path: [String], depth: Int) {
            guard depth < 5, out.count < maxItems else { return }
            let kids = (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
            for k in kids {
                let role = attr(k, kAXRoleAttribute as String) as? String ?? ""
                let title = (attr(k, kAXTitleAttribute as String) as? String) ?? ""
                if role == "AXMenu" { walk(k, path, depth: depth + 1); continue }
                if title.isEmpty { continue }
                let enabled = (attr(k, kAXEnabledAttribute as String) as? Bool) ?? true
                let p = path + [title]
                let subKids = (attr(k, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
                if role == "AXMenuItem" || role == "AXMenuBarItem" {
                    if subKids.isEmpty { out.append(Item(path: p, element: k, enabled: enabled)) }
                    else { walk(k, p, depth: depth + 1) }
                }
            }
        }
        walk(unsafeBitCast(bar, to: AXUIElement.self), [], depth: 0)
        return out
    }

    /// Finds the best enabled item whose title matches any matcher (case-insensitive substring), clicks it and returns its path.
    @discardableResult
    static func click(pid: pid_t, matching matchers: [String], excluding: [String] = []) throws -> String {
        let all = try items(pid: pid)
        let ms = matchers.map(RuMorph.normalizeWord)
        let ex = excluding.map(RuMorph.normalizeWord)
        let candidates = all.filter { it in
            guard it.enabled else { return false }
            let t = RuMorph.normalizeWord(it.title)
            return ms.contains(where: { t.contains($0) }) && !ex.contains(where: { t.contains($0) })
        }
        guard let best = candidates.min(by: { $0.title.count < $1.title.count }) else {
            throw HandError.elementNotFound(matchers.joined(separator: " / "))
        }
        guard AXUIElementPerformAction(best.element, kAXPressAction as CFString) == .success else {
            throw HandError.actionFailed("Не удалось нажать пункт меню «\(best.fullPath)»")
        }
        return best.fullPath
    }

    /// Fuzzy lookup by spoken name (all words must appear, stems allowed).
    static func find(_ query: String, in items: [Item]) -> Item? {
        let q = RuMorph.tokenize(query)
        guard !q.isEmpty else { return nil }
        var best: (Item, Double)?
        for it in items where it.enabled {
            let t = RuMorph.tokenize(it.title)
            let norm = RuMorph.normalizeWord(it.title)
            var score = 0.0
            if norm == RuMorph.normalizeWord(query) { score = 1.0 }
            else if norm.contains(RuMorph.normalizeWord(query)) { score = 0.85 }
            else if q.allSatisfy({ qt in t.contains(where: { $0.norm == qt.norm || $0.stem == qt.stem || $0.norm.hasPrefix(qt.norm) }) }) { score = 0.7 }
            // allow the parent menu name in the query: «файл экспорт»
            else if q.allSatisfy({ qt in it.path.contains(where: { RuMorph.tokenize($0).contains(where: { $0.norm == qt.norm || $0.stem == qt.stem }) }) }) { score = 0.6 }
            if score > 0, best.map({ score > $0.1 || (score == $0.1 && it.title.count < $0.0.title.count) }) ?? true { best = (it, score) }
        }
        return best?.0
    }
}

struct UIOps: OperationHandler {
    let ops = ["menu.click", "menu.list", "win.action", "win.list", "win.close_all"]

    func tier(of op: OpCall) -> HandTier { .accessibility }

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        if op.name == "menu.click", let item = op.args["item"], let req = RiskTable.clickRequest(label: item, axRole: "AXMenuItem") { return .confirm(req) }
        if op.name == "win.close_all" {
            guard let app = Self.targetApp(op, ctx) else { return .refuse("Нет активного приложения") }
            try AXMenuTools.requireTrust(for: app.processIdentifier)
            let elements = Self.windows(AXUIElementCreateApplication(app.processIdentifier))
            let titles = elements.map(Self.title)
            guard !titles.isEmpty else { return .refuse("Нет доступных окон для закрытия") }
            var review = ConfirmationRequest(action: "Закрыть все окна приложения", recipient: app.localizedName, items: titles)
            review.reviewedTargets = .windows(WindowActionReview(pid: app.processIdentifier, elements: elements, titles: titles))
            return .confirm(review)
        }
        return .proceed
    }

    static func targetApp(_ op: OpCall, _ ctx: ExecContext) -> NSRunningApplication? {
        if let id = op.args["app"], !id.isEmpty, id != "front", id != "auto" {
            // An explicitly named target may have quit. Never move or close a different app's window.
            return NSRunningApplication.runningApplications(withBundleIdentifier: id).first
        }
        if let front = NSWorkspace.shared.frontmostApplication, front.processIdentifier != getpid() { return front }
        if let id = AppActivationTracker.shared.last(), let r = NSRunningApplication.runningApplications(withBundleIdentifier: id).first { return r }
        return nil
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        guard let app = Self.targetApp(op, ctx) else { throw HandError.noActiveWindow }
        let pid = app.processIdentifier
        switch op.name {
        case "menu.list":
            ctx.markFirst()
            let items = try AXMenuTools.items(pid: pid)
            let text = items.prefix(120).map(\.fullPath).joined(separator: "\n")
            return HandActionResult(tier: .accessibility, summary: "Пунктов меню: \(items.count)", reply: text)
        case "menu.click":
            let query = try OpArgs.string(op, "item")
            let items = try AXMenuTools.items(pid: pid)
            guard let hit = AXMenuTools.find(query, in: items) else { throw HandError.elementNotFound("меню «\(query)»") }
            // A fuzzy query might resolve to "Send" or "Delete". Classify the actual
            // target again and never expand a harmless approval to another action.
            let label = hit.title
            if RiskTable.humanOnly(label: label, role: "AXMenuItem", context: ctx.inputTarget?.window ?? "") {
                throw HandError.actionFailed(InputPolicy.human)
            }
            if TelegramIntent.handles(app.bundleIdentifier), InputPolicy.rawSend(label) {
                throw HandError.actionFailed(InputPolicy.manual)
            }
            let sensitive = RiskTable.clickRequest(label: label, axRole: "AXMenuItem") != nil
            if sensitive {
                guard ctx.confirmed, app.isActive, RuMorph.normalizeWord(query) == RuMorph.normalizeWord(label),
                      items.filter({ $0.enabled && $0.title == label }).count == 1 else {
                    throw HandError.actionFailed("Уточни точный пункт меню в активном окне.")
                }
            }
            try Task.checkCancellation()
            try ctx.inputTarget?.validate()
            guard AXQuick.string(hit.element, kAXTitleAttribute as String) == label,
                  (AXQuick.attr(hit.element, kAXEnabledAttribute as String) as? Bool) == true else {
                throw HandError.actionFailed(ObservedWindow.changed)
            }
            ctx.markFirst()
            guard AXUIElementPerformAction(hit.element, kAXPressAction as CFString) == .success else {
                throw HandError.actionFailed("Не удалось нажать «\(hit.fullPath)»")
            }
            if sensitive { throw HandError.actionFailed("Пункт меню нажат. Проверь результат вручную. Повторять не буду.") }
            return HandActionResult(tier: .accessibility, summary: "Меню: \(hit.fullPath)", detail: app.localizedName)
        case "win.list":
            ctx.markFirst()
            try AXMenuTools.requireTrust(for: pid)
            let el = AXUIElementCreateApplication(pid)
            let wins = Self.windows(el)
            let titles = wins.map { Self.title($0) }
            return HandActionResult(tier: .accessibility, summary: "Окон: \(wins.count)", reply: titles.enumerated().map { "\($0.offset + 1). \($0.element)" }.joined(separator: "\n"))
        case "win.close_all":
            try AXMenuTools.requireTrust(for: pid)
            let fresh = Self.windows(AXUIElementCreateApplication(pid))
            guard let confirmedWindows = ctx.confirmedWindows(pid: pid, fresh: fresh) else {
                throw HandError.actionFailed("Список окон изменился. Ничего не закрыто; повторите команду.")
            }
            ctx.markFirst()
            var n = 0
            for w in confirmedWindows {
                try Task.checkCancellation()
                if let b = Self.element(w, kAXCloseButtonAttribute as String), AXUIElementPerformAction(b, kAXPressAction as CFString) == .success { n += 1 }
            }
            return HandActionResult(tier: .accessibility, summary: "Закрыто окон: \(n)")
        case "win.action":
            if op["action"] == "restoreLayout" { return try restoreLayout(op, app: app, context: ctx) }
            if op["layout"] == "pair" {
                try AXMenuTools.requireTrust(for: pid)
                // Activation often precedes the first window. Wait only for the named app.
                let deadline = ContinuousClock.now.advanced(by: .seconds(2))
                while Self.windows(AXUIElementCreateApplication(pid)).isEmpty && ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(75))
                }
                try Task.checkCancellation()
            }
            return try windowAction(op, app, ctx)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    // MARK: window helpers

    private static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var v: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, name as CFString, &v) == .success else { return nil }
        return v as AnyObject?
    }
    static func element(_ el: AXUIElement, _ name: String) -> AXUIElement? { attr(el, name).flatMap { CFGetTypeID($0) == AXUIElementGetTypeID() ? unsafeBitCast($0, to: AXUIElement.self) : nil } }
    static func windows(_ app: AXUIElement) -> [AXUIElement] { (attr(app, kAXWindowsAttribute as String) as? [AXUIElement]) ?? [] }
    static func title(_ w: AXUIElement) -> String { (attr(w, kAXTitleAttribute as String) as? String) ?? "(без названия)" }

    private func frame(_ w: AXUIElement) -> CGRect? {
        guard let p = Self.attr(w, kAXPositionAttribute as String), let s = Self.attr(w, kAXSizeAttribute as String),
              CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID() else { return nil }
        var pt = CGPoint.zero, sz = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(p, to: AXValue.self), .cgPoint, &pt), AXValueGetValue(unsafeBitCast(s, to: AXValue.self), .cgSize, &sz) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    private func setFrame(_ w: AXUIElement, _ r: CGRect) {
        var pt = r.origin, sz = r.size
        if let pv = AXValueCreate(.cgPoint, &pt) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
        if let sv = AXValueCreate(.cgSize, &sz) { AXUIElementSetAttributeValue(w, kAXSizeAttribute as CFString, sv) }
        if let pv = AXValueCreate(.cgPoint, &pt) { AXUIElementSetAttributeValue(w, kAXPositionAttribute as CFString, pv) }
    }

    /// AX uses a top-left origin on the primary display; Cocoa frames are bottom-left.
    private func axRect(fromCocoa r: CGRect) -> CGRect {
        let primaryH = NSScreen.screens.first?.frame.height ?? r.maxY
        return CGRect(x: r.minX, y: primaryH - r.maxY, width: r.width, height: r.height)
    }

    private func screenIndex(containing r: CGRect) -> Int {
        let primaryH = NSScreen.screens.first?.frame.height ?? 0
        let center = CGPoint(x: r.midX, y: primaryH - r.midY)
        return NSScreen.screens.firstIndex(where: { $0.frame.contains(center) }) ?? 0
    }

    // Only a token enters UndoCenter. No window titles or coordinates are persisted in a plan.
    // The retained AX reference identifies one window even if the user switches focus.
    private struct Placement: @unchecked Sendable {
        let token: String
        let pid: pid_t
        let window: AXUIElement
        let before: CGRect
        let after: CGRect
    }
    private static let placements = Guarded<[Placement]>([])

    static func half(_ side: String, inside rect: CGRect) -> CGRect {
        let mid = floor(rect.midX)
        return CGRect(x: side == "left" ? rect.minX : mid, y: rect.minY,
                      width: side == "left" ? mid - rect.minX : rect.maxX - mid, height: rect.height)
    }

    static func closeEnough(_ a: CGRect, _ b: CGRect, tolerance: CGFloat = 8) -> Bool {
        max(abs(a.minX - b.minX), abs(a.minY - b.minY), abs(a.maxX - b.maxX), abs(a.maxY - b.maxY)) <= tolerance
    }

    private func restoreLayout(_ op: OpCall, app: NSRunningApplication, context: ExecContext) throws -> HandActionResult {
        try AXMenuTools.requireTrust(for: app.processIdentifier)
        guard let saved = Self.placements.withLock({ $0.first { $0.token == op["token"] } }),
              saved.pid == app.processIdentifier,
              let current = frame(saved.window), Self.closeEnough(current, saved.after) else {
            // The user already moved or closed it. Leave that change intact and continue undoing other steps.
            return HandActionResult(tier: .accessibility, summary: "Окно уже изменилось, оставил как есть")
        }
        context.markFirst()
        setFrame(saved.window, saved.before)
        guard let actual = frame(saved.window), Self.closeEnough(actual, saved.before) else {
            throw HandError.actionFailed("Не удалось восстановить положение окна")
        }
        Self.placements.withLock { $0.removeAll { $0.token == saved.token } }
        return HandActionResult(tier: .accessibility, summary: "Вернул положение окна", target: actual)
    }

    private func windowAction(_ op: OpCall, _ app: NSRunningApplication, _ ctx: ExecContext) throws -> HandActionResult {
        try AXMenuTools.requireTrust(for: app.processIdentifier)
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        let wins = Self.windows(axApp)
        let win = Self.element(axApp, kAXFocusedWindowAttribute as String) ?? wins.first
        let action = op.args["action"] ?? "zoom"
        guard let w = win else { throw HandError.noActiveWindow }
        ctx.markFirst()
        switch action {
        case "minimize":
            AXUIElementSetAttributeValue(w, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            return HandActionResult(tier: .accessibility, summary: "Окно свёрнуто")
        case "close":
            guard let b = Self.element(w, kAXCloseButtonAttribute as String), AXUIElementPerformAction(b, kAXPressAction as CFString) == .success else { throw HandError.actionFailed("Не удалось закрыть окно") }
            return HandActionResult(tier: .accessibility, summary: "Окно закрыто")
        case "zoom":
            guard let b = Self.element(w, kAXZoomButtonAttribute as String), AXUIElementPerformAction(b, kAXPressAction as CFString) == .success else { throw HandError.actionFailed("Не удалось развернуть окно") }
            return HandActionResult(tier: .accessibility, summary: "Окно развёрнуто")
        case "fullscreen":
            let cur = (Self.attr(w, "AXFullScreen") as? Bool) ?? false
            AXUIElementSetAttributeValue(w, "AXFullScreen" as CFString, (!cur) as CFBoolean)
            return HandActionResult(tier: .accessibility, summary: cur ? "Выход из полного экрана" : "Полный экран")
        case "next_window":
            guard wins.count > 1 else { return HandActionResult(tier: .accessibility, summary: "Другого окна нет") }
            let idx = wins.firstIndex(where: { CFEqual($0, w) }) ?? 0
            let next = wins[(idx + 1) % wins.count]
            AXUIElementPerformAction(next, kAXRaiseAction as CFString)
            return HandActionResult(tier: .accessibility, summary: "Окно: \(Self.title(next))")
        case "left", "right", "center", "maximize", "next_display":
            guard let cur = frame(w) else { throw HandError.actionFailed("Не удалось прочитать размеры окна") }
            let screens = NSScreen.screens
            guard !screens.isEmpty else { throw HandError.actionFailed("Нет экранов") }
            guard (Self.attr(w, "AXFullScreen") as? Bool) != true else {
                throw HandError.actionFailed("Выйди из полноэкранного режима, чтобы переместить окно.")
            }
            var si = op["layout"] == "pair" ? 0 : screenIndex(containing: cur)
            if action == "next_display" {
                guard screens.count > 1 else { return HandActionResult(tier: .accessibility, summary: "Монитор один") }
                si = (si + 1) % screens.count
            }
            let vis = axRect(fromCocoa: screens[si].visibleFrame)
            let target: CGRect
            switch action {
            case "left", "right": target = Self.half(action, inside: vis)
            case "center":
                let size = CGSize(width: min(cur.width, vis.width), height: min(cur.height, vis.height))
                target = CGRect(x: vis.midX - size.width / 2, y: vis.midY - size.height / 2, width: size.width, height: size.height)
            case "maximize": target = vis
            default:
                let size = CGSize(width: min(cur.width, vis.width), height: min(cur.height, vis.height))
                target = CGRect(x: vis.minX + 40, y: vis.minY + 40, width: size.width, height: size.height)
            }
            setFrame(w, target)
            guard let actual = frame(w), Self.closeEnough(actual, target, tolerance: 16) else {
                setFrame(w, cur)
                throw HandError.actionFailed("Не получилось разместить окно. Проверь минимальный размер и режим экрана.")
            }
            var result = HandActionResult(tier: .accessibility, summary: "Окно перемещено", target: actual)
            if !Self.closeEnough(cur, actual), let id = app.bundleIdentifier {
                let saved = Placement(token: UUID().uuidString, pid: app.processIdentifier, window: w, before: cur, after: actual)
                Self.placements.withLock { entries in
                    entries.append(saved)
                    if entries.count > 24 { entries.removeFirst(entries.count - 24) }
                }
                let op = OpCall("win.action", ["action":"restoreLayout", "token":saved.token, "app":id])
                result.undo = UndoRecord(title: "Положение окна", inverse: [op])
            }
            return result
        default:
            throw HandError.unsupported("Неизвестное действие окна: \(action)")
        }
    }
}
