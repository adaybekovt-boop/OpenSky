import AppKit
import Foundation

struct ChromiumOps: OperationHandler {
    var closedTabs: ClosedTabStack = .shared
    let ops = [
        "br.window", "br.window.close", "br.tab.new", "br.tab.close", "br.tabs.close", "br.tab.goto", "br.tab.step",
        "br.tab.pin", "br.tab.restore", "br.tab.nav", "br.tab.duplicate", "br.tab.copy_url", "br.tabs.list",
        "br.tabs.reopen", "br.page.read", "br.tab.info", "br.tabs.save_links",
    ]

    func tier(of op: OpCall) -> HandTier {
        op.name == "br.tab.pin" ? .accessibility : .appScript
    }

    // MARK: resolving

    /// Safari speaks its own dictionary; every Chromium browser the same one. Tests bring their own backend.
    private func backend(_ ctx: ExecContext, _ app: AppEntry) -> any ChromiumBackend {
        if let be = ctx.options.chromiumBackend { return be }
        if SafariBackend.handles(app.bundleID) { return SafariBackend(script: ctx.hands.script) }
        return AppleScriptChromiumBackend(script: ctx.hands.script)
    }

    /// A browser whose tabs SkyDrive can work with: any Chromium one, or Safari.
    static func scriptable(_ a: AppEntry) -> Bool { a.isChromium || SafariBackend.handles(a.bundleID) }

    /// The browser named, the one in front, then one that is running, then one that is installed.
    func resolveBrowser(_ op: OpCall, _ ctx: ExecContext) throws -> AppEntry {
        let arg = op.args["browser"] ?? "auto"
        if arg != "auto", !arg.isEmpty {
            guard let a = ctx.catalog.app(bundleID: arg) ?? ctx.catalog.bestMatch(for: arg, threshold: 0.94)?.app,
                  Self.scriptable(a) || ctx.options.chromiumBackend != nil else { throw HandError.appNotFound(arg) }
            return a
        }
        if let pref = ctx.options.browserScope.browser, let a = ctx.catalog.app(bundleID: pref) { return a }
        if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier, let a = ctx.catalog.app(bundleID: front), Self.scriptable(a) { return a }
        for r in NSWorkspace.shared.runningApplications where !r.isTerminated {
            if let id = r.bundleIdentifier, let a = ctx.catalog.app(bundleID: id), Self.scriptable(a) { return a }
        }
        if let brave = ctx.catalog.entries.first(where: { $0.bundleID.lowercased().contains("brave") }) { return brave }
        if let any = ctx.catalog.entries.first(where: \.isChromium) { return any }
        if let safari = ctx.catalog.entries.first(where: { SafariBackend.handles($0.bundleID) }) { return safari }
        throw HandError.appNotFound("браузер")
    }

    private func requireRunning(_ app: AppEntry, _ ctx: ExecContext) throws {
        if ctx.options.chromiumBackend != nil { return }
        guard NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).contains(where: { !$0.isTerminated }) else {
            throw HandError.actionFailed("\(app.displayName) не запущен")
        }
    }

    /// Tabs inside the allowed windows. `frontOnly` narrows to the front window.
    private func visibleTabs(_ all: [TabInfo], _ ctx: ExecContext, frontOnly: Bool) -> [TabInfo] {
        var tabs = all
        if let ids = ctx.options.browserScope.windowIDs { tabs = tabs.filter { ids.contains($0.windowID) } }
        if frontOnly, let front = tabs.map(\.windowIndex).min() { tabs = tabs.filter { $0.windowIndex == front } }
        return tabs
    }

    private func selectTargets(_ op: OpCall, _ ctx: ExecContext, all: [TabInfo]) throws -> [TabInfo] {
        let scope = op.args["scope"] ?? "all"
        switch scope {
        case "all":
            return visibleTabs(all, ctx, frontOnly: true)
        case "others":
            return visibleTabs(all, ctx, frontOnly: true).filter { !$0.active }
        case "duplicates":
            // One tab of every page stays, the first one (front window first); the same address without its anchor and tracking marks.
            let tabs = visibleTabs(all, ctx, frontOnly: false).sorted { ($0.windowIndex, $0.index) < ($1.windowIndex, $1.index) }
            return TabURL.duplicateIndices(tabs.map(\.url)).map { tabs[$0] }
        default:
            let title = op.args["title"] ?? ""
            let site = op.args["site"] ?? ""
            return visibleTabs(all, ctx, frontOnly: false).filter { t in
                (!title.isEmpty && Self.titleMatches(t, word: title, tables: ctx.tables))
                    || (!site.isEmpty && Self.siteMatches(t, site: site, tables: ctx.tables))
            }
        }
    }

    /// The registrable label of a site's home host: ru.wikipedia.org → wikipedia, www.youtube.com → youtube.
    static func hostKey(_ s: SiteDef) -> String {
        let host = URL(string: s.home)?.host?.lowercased() ?? s.id
        let parts = host.split(separator: ".").map(String.init)
        if parts.count >= 2 { return parts[parts.count - 2] }
        return parts.first ?? s.id
    }

    static func siteMatches(_ t: TabInfo, site: String, tables: LibraryTables) -> Bool {
        let key = site.lowercased()
        if let def = tables.sites.first(where: { $0.id == key }) {
            return t.host.contains(hostKey(def)) || t.host.contains(def.id)
        }
        return t.host.contains(key.replacingOccurrences(of: "www.", with: ""))
    }

    static func titleMatches(_ t: TabInfo, word: String, tables: LibraryTables) -> Bool {
        let w = RuMorph.normalizeWord(word).trimmingCharacters(in: .whitespaces)
        guard !w.isEmpty else { return false }
        let hay = RuMorph.normalizeWord(t.title) + " " + t.url.lowercased()
        if hay.contains(w) { return true }
        let qStems = RuMorph.tokenize(word).map { RuMorph.caseStem($0.norm) }.filter { $0.count >= 3 }
        let titleStems = RuMorph.tokenize(t.title).map { RuMorph.caseStem($0.norm) }
        if !qStems.isEmpty, qStems.allSatisfy({ q in titleStems.contains(where: { $0.hasPrefix(q) || (q.hasPrefix($0) && $0.count >= 4) }) }) { return true }
        // «ютуб» → host contains "youtube"
        let wTokens = RuMorph.tokenize(word)
        for def in tables.sites {
            let names = (def.names + [def.title]).map(RuMorph.normalizeWord)
            let matched = names.contains(w) || names.contains(where: { RuMorph.caseStem($0) == RuMorph.caseStem(w) && w.count >= 4 })
                || (wTokens.count == 1 && names.contains(where: { RuMorph.caseStem($0) == RuMorph.caseStem(wTokens[0].norm) && wTokens[0].norm.count >= 4 }))
            if matched, t.host.contains(hostKey(def)) { return true }
        }
        return false
    }

    // MARK: preflight

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        switch op.name {
        case "br.tabs.close":
            let app = try resolveBrowser(op, ctx)
            try requireRunning(app, ctx)
            let tabs = try await backend(ctx, app).listTabs(bundleID: app.bundleID)
            let targets = try selectTargets(op, ctx, all: tabs)
            if targets.isEmpty { return .refuse("Нет подходящих вкладок") }
            // Closed tabs come back with «Отменить» on the card, so closing them asks nothing first.
            return .proceed
        case "br.window.close":
            let app = try resolveBrowser(op, ctx)
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await backend(ctx, app).listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard !tabs.isEmpty else { return .refuse("Нет открытых вкладок") }
            var review = ConfirmationRequest(action: "Закрыть окно с вкладками: \(tabs.count)", recipient: app.displayName, items: tabs.map(\.title))
            review.reviewedTargets = .tabs(app.bundleID, tabs)
            return .confirm(review)
        default:
            return .proceed
        }
    }

    /// Page text for the model: blank lines and runs of spaces squeezed, cut at `limit` characters.
    static func condense(_ raw: String, limit: Int) -> String {
        let lines = raw.split(whereSeparator: \.isNewline)
            .map { $0.split(whereSeparator: { $0 == " " || $0 == "\t" }).joined(separator: " ") }
            .filter { !$0.isEmpty }
        let joined = lines.joined(separator: "\n")
        return joined.count > limit ? String(joined.prefix(limit)) + "…" : joined
    }

    /// Opens exactly these tabs again, in the same browser.
    static func reopenRecord(_ app: AppEntry, _ tabs: [TabInfo], title: String) -> UndoRecord? {
        let urls = tabs.map(\.url).filter { !$0.isEmpty && $0 != "about:blank" }
        guard !urls.isEmpty else { return nil }
        return UndoRecord(title: title, inverse: [OpCall("br.tabs.reopen", ["browser": app.bundleID, "urls": urls.joined(separator: "\n")])])
    }

    /// Opening a tab is not idempotent. Repeat only the read. An unacknowledged write
    /// must never be replayed as a new URL action.
    private func openVerifiedTab(_ url: String?, in app: AppEntry, via be: any ChromiumBackend,
                                 context ctx: ExecContext) async throws -> HandActionResult {
        if let url, !TabDestination.allowed(url) {
            throw HandError.actionFailed("Нужен обычный адрес сайта без учётных данных.")
        }
        let id = app.bundleID
        let cold = ctx.options.chromiumBackend == nil &&
            !NSRunningApplication.runningApplications(withBundleIdentifier: id).contains { !$0.isTerminated }
        let before = cold ? [] : try await be.listTabs(bundleID: id)
        let scoped = visibleTabs(before, ctx, frontOnly: true)
        let window = scoped.first?.windowID
        if ctx.options.browserScope.windowIDs != nil, window == nil {
            throw HandError.actionFailed("Выбранное окно браузера больше недоступно.")
        }
        try Task.checkCancellation()
        if cold {
            // Launch once, with the target. Launching first, then making a tab creates a blank.
            if let url, let target = URL(string: url) {
                _ = try await ctx.hands.url.openURL(target, inApp: app, onFirstAction: ctx.onFirstAction)
            } else {
                _ = try await ctx.hands.url.openApp(app, activates: true, onFirstAction: ctx.onFirstAction)
            }
        } else {
            ctx.markFirst()
            try await be.openTab(bundleID: id, url: url, windowID: window)
        }
        for delay in [0, 40, 100, 200, 360] {
            try Task.checkCancellation()
            if delay > 0 { try await Task.sleep(for: .milliseconds(delay)) }
            let after = try await be.listTabs(bundleID: id)
            try Task.checkCancellation()
            let front = visibleTabs(after, ctx, frontOnly: true)
            guard front.count <= scoped.count + 1, window == nil || front.allSatisfy({ $0.windowID == window }) else { break }
            guard front.count == scoped.count + 1, let active = front.first(where: \.active),
                  front.filter(\.active).count == 1, TabDestination.matches(active.url, requested: url) else { continue }
            let others = front.filter { $0.tabID != active.tabID }
            // Safari's IDs are indices. Its existing URLs must survive in the same order.
            if SafariBackend.handles(id) {
                guard others.map(\.url) == scoped.map(\.url) else { break }
            } else {
                guard !scoped.contains(where: { $0.tabID == active.tabID }),
                      Set(others.map(\.tabID)) == Set(scoped.map(\.tabID)) else { break }
            }
            if ctx.options.chromiumBackend == nil, NSWorkspace.shared.frontmostApplication?.bundleIdentifier != id { continue }
            return HandActionResult(tier: .appScript, summary: "Новая вкладка в \(app.displayName)", visualEvidence: .targetActive)
        }
        throw HandError.actionFailed("Не удалось подтвердить новую вкладку. Проверь окно браузера.")
    }

    // MARK: perform

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let app = try resolveBrowser(op, ctx)
        let be = backend(ctx, app)
        switch op.name {
        case "br.window":
            let incognito = op.args["private"] == "1"
            let url = op.args["url"].flatMap { $0.isEmpty ? nil : $0 }
            if let url, !TabDestination.allowed(url) { throw HandError.actionFailed("Проверь адрес сайта.") }
            if incognito && !(be is AppleScriptChromiumBackend) {
                throw HandError.unsupported(RiskTable.privateWindowRequired)
            }
            if ctx.options.chromiumBackend == nil,
               !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).contains(where: { !$0.isTerminated }) {
                _ = try await ctx.hands.url.openApp(app, activates: true, onFirstAction: ctx.onFirstAction)
            }
            ctx.markFirst()
            try await be.newWindow(bundleID: app.bundleID, url: url, incognito: incognito)
            return HandActionResult(tier: .appScript, summary: incognito ? "Открыто приватное окно в \(app.displayName)" : "Новое окно: \(app.displayName)",
                                    visualEvidence: incognito ? .targetActive : nil)

        case "br.tab.new":
            let url = op.args["url"].flatMap { $0.isEmpty ? nil : $0 }
            return try await openVerifiedTab(url, in: app, via: be, context: ctx)

        case "br.tab.close":
            try requireRunning(app, ctx)
            ctx.markFirst()
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard let active = tabs.first(where: \.active) ?? tabs.last else { throw HandError.actionFailed("Нет открытых вкладок") }
            try await be.closeTabs(bundleID: app.bundleID, tabs: [active])
            closedTabs.push([active], browser: app.bundleID)
            return HandActionResult(tier: .appScript, summary: "Закрыта вкладка: \(active.title.prefix(50))")
                .withUndo(Self.reopenRecord(app, [active], title: "Закрыта вкладка: \(active.title.prefix(40))"))

        case "br.tabs.close":
            try requireRunning(app, ctx)
            ctx.markFirst()
            let tabs = try await be.listTabs(bundleID: app.bundleID)
            let targets = try selectTargets(op, ctx, all: tabs)
            if targets.isEmpty { throw HandError.actionFailed("Нет подходящих вкладок") }
            // With a list on the card (a plan-wide «да»), exactly the ticked tabs are closed, never one more.
            var closing = targets
            if ctx.reviewedTargets != nil {
                guard let confirmed = ctx.confirmedTabs(bundleID: app.bundleID, fresh: targets) else {
                    throw HandError.actionFailed("Список вкладок изменился. Ничего не закрыто; повторите команду.")
                }
                closing = confirmed
            }
            try await be.closeTabs(bundleID: app.bundleID, tabs: closing)
            closedTabs.push(closing, browser: app.bundleID)
            return HandActionResult(tier: .appScript, summary: "Закрыто вкладок: \(closing.count)", detail: closing.map(\.title).joined(separator: " | "))
                .withUndo(Self.reopenRecord(app, closing, title: "Закрыто вкладок: \(closing.count)"))

        case "br.tab.goto":
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: false)
            var target: TabInfo?
            if let idx = op.args["index"].flatMap(Int.init) {
                let front = visibleTabs(tabs, ctx, frontOnly: true)
                target = front.first(where: { $0.index == idx })
            } else if let title = op.args["title"], !title.isEmpty {
                let m = tabs.filter { Self.titleMatches($0, word: title, tables: ctx.tables) }
                target = m.first(where: \.active) ?? m.first
            }
            guard let t = target else { throw HandError.actionFailed("Не нашёл такую вкладку") }
            ctx.markFirst()
            try await be.activate(bundleID: app.bundleID, tab: t)
            return HandActionResult(tier: .appScript, summary: "Вкладка: \(t.title.prefix(50))")

        case "br.tab.step":
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard let active = tabs.first(where: \.active), !tabs.isEmpty else { throw HandError.actionFailed("Нет открытых вкладок") }
            let sorted = tabs.sorted { $0.index < $1.index }
            let pos = sorted.firstIndex(where: { $0.tabID == active.tabID }) ?? 0
            let next = (op.args["dir"] ?? "next") == "prev" ? (pos - 1 + sorted.count) % sorted.count : (pos + 1) % sorted.count
            ctx.markFirst()
            try await be.activate(bundleID: app.bundleID, tab: sorted[next])
            return HandActionResult(tier: .appScript, summary: "Вкладка: \(sorted[next].title.prefix(50))")

        case "br.tab.nav":
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard let active = tabs.first(where: \.active) else { throw HandError.actionFailed("Нет открытых вкладок") }
            let action = TabNavigation(rawValue: op.args["action"] ?? "reload") ?? .reload
            ctx.markFirst()
            try await be.navigate(bundleID: app.bundleID, tab: active, action: action)
            let label = ["reload": "Обновлено", "back": "Назад", "forward": "Вперёд"][action.rawValue] ?? action.rawValue
            return HandActionResult(tier: .appScript, summary: "\(label): \(active.title.prefix(40))")

        case "br.tab.duplicate":
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard let active = tabs.first(where: \.active) else { throw HandError.actionFailed("Нет открытых вкладок") }
            ctx.markFirst()
            try await be.openTab(bundleID: app.bundleID, url: active.url, windowID: active.windowID == "cdp" ? nil : active.windowID)
            return HandActionResult(tier: .appScript, summary: "Вкладка продублирована")

        case "br.tab.copy_url":
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard let active = tabs.first(where: \.active) else { throw HandError.actionFailed("Нет открытых вкладок") }
            ctx.markFirst()
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(active.url, forType: .string)
            return HandActionResult(tier: .appScript, summary: "Ссылка скопирована", reply: active.url)

        case "br.tab.info":
            // The page in front, for the model: data, not an answer for the panel.
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard let active = tabs.first(where: \.active) else { throw HandError.actionFailed("Нет открытых вкладок") }
            ctx.markFirst()
            return HandActionResult(tier: .appScript, summary: "Вкладка: \(active.title.prefix(50))",
                                    detail: "\(app.displayName): «\(active.title)» \(active.url)")

        case "br.page.read":
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard let active = tabs.first(where: \.active) else { throw HandError.actionFailed("Нет открытых вкладок") }
            ctx.markFirst()
            let raw = try await be.pageText(bundleID: app.bundleID, tab: active)
            let text = Self.condense(raw, limit: Int(op.args["max"] ?? "") ?? 6000)
            return HandActionResult(tier: .appScript, summary: "Прочитана страница: \(active.title.prefix(40)) (\(text.count) симв.)",
                                    detail: "«\(active.title)» \(active.url)\n\(text)")

        case "br.tabs.save_links":
            // The pages of the front window as a new note in Notes: a title and a list. Nothing is closed or sent anywhere.
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            let pages = TabLinks.pages(tabs.map { (title: $0.title, url: $0.url) })
            guard !pages.isEmpty else { throw HandError.actionFailed("В этом окне нет страниц, ссылки которых можно сохранить") }
            let title = TabLinks.noteTitle(browser: app.displayName, date: Date())
            let body = TabLinks.noteHTML(title: title, pages: pages)
            ctx.markFirst()
            _ = try await ctx.hands.script.runSource("""
            tell application "Notes"
              make new note at default account with properties {body:\(quoteAS(body))}
            end tell
            """, onFirstAction: ctx.onFirstAction)
            let text = TabLinks.summary(count: pages.count, browser: app.displayName)
            return HandActionResult(tier: .appScript, summary: text, detail: title, reply: text)

        case "br.tabs.list":
            try requireRunning(app, ctx)
            ctx.markFirst()
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: false)
            let lines = tabs.enumerated().map { i, t in "\(i + 1). \(t.title.prefix(60)) — \(t.host)" }
            return HandActionResult(tier: .appScript, summary: "Вкладок: \(tabs.count)", reply: lines.joined(separator: "\n"))

        case "br.tab.restore":
            if let last = closedTabs.pop(browser: app.bundleID, windows: ctx.options.browserScope.windowIDs) {
                return try await openVerifiedTab(last.url, in: app, via: be, context: ctx)
            }
            // A keyboard shortcut cannot be confined to an injected backend or restricted window.
            guard ctx.options.chromiumBackend == nil, ctx.options.browserScope.windowIDs == nil else {
                throw HandError.actionFailed("Для этого окна нет закрытых вкладок.")
            }
            // Nothing closed by SkyDrive: ask the browser itself (⇧⌘T) — needs event-posting permission.
            return try await KeyOps().perform(OpCall("keys.press", ["combo": "cmd+shift+t", "app": app.bundleID]), context: ctx)

        case "br.window.close":
            try requireRunning(app, ctx)
            let tabs = visibleTabs(try await be.listTabs(bundleID: app.bundleID), ctx, frontOnly: true)
            guard !tabs.isEmpty, let confirmed = ctx.confirmedTabs(bundleID: app.bundleID, fresh: tabs) else {
                throw HandError.actionFailed("Состав окна изменился. Ничего не закрыто; повторите команду.")
            }
            ctx.markFirst()
            // Close only the displayed (and ticked) IDs, never a new tab that appeared after this final check.
            try await be.closeTabs(bundleID: app.bundleID, tabs: confirmed)
            closedTabs.push(confirmed, browser: app.bundleID)
            return HandActionResult(tier: .appScript, summary: "Запрошено закрытие вкладок окна: \(confirmed.count)")
                .withUndo(Self.reopenRecord(app, confirmed, title: "Закрыто окно: \(confirmed.count) вкл."))

        case "br.tabs.reopen":
            // Undo of a close: exactly the tabs that were closed open again, in their order.
            let urls = (op.args["urls"] ?? "").split(separator: "\n").map(String.init).filter { !$0.isEmpty }
            guard !urls.isEmpty else { throw HandError.actionFailed("Нечего открывать") }
            if ctx.options.chromiumBackend == nil,
               !NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).contains(where: { !$0.isTerminated }) {
                _ = try await ctx.hands.url.openApp(app, activates: true, onFirstAction: ctx.onFirstAction)
            }
            ctx.markFirst()
            for u in urls { try await be.openTab(bundleID: app.bundleID, url: u, windowID: nil) }
            closedTabs.discard(urls: urls, browser: app.bundleID)
            return HandActionResult(tier: .appScript, summary: "Вкладки возвращены: \(urls.count)")

        case "br.tab.pin":
            try requireRunning(app, ctx)
            guard let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).first else { throw HandError.actionFailed("Браузер не запущен") }
            let unpin = (op.args["state"] ?? "pin") == "unpin"
            ctx.markFirst()
            let matchers: [String] = unpin ? ["unpin", "откреп"] : ["pin tab", "закрепить вкладку"]
            let title = try AXMenuTools.click(pid: running.processIdentifier, matching: matchers, excluding: unpin ? [] : ["unpin", "откреп"])
            return HandActionResult(tier: .accessibility, summary: unpin ? "Вкладка откреплена" : "Вкладка закреплена", detail: title)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }
}
