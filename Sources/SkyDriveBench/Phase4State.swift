import AppKit
import Foundation
import SkyDriveCore

/// Prepares, checks and restores everything a Phase 4 test may touch, so a run leaves the Mac as it found it.
@MainActor
final class StateGuard {
    let scriptHand: ScriptHand
    let catalog: AppCatalog
    let urlHand: URLWorkspaceHand
    private var volume: Int?
    private var muted: Bool?
    private var brightness: Int?
    private var dark = false
    private var clipboard: String?
    private var modelMode: String?
    private var touchedVolume = false, touchedBright = false, touchedDark = false, touchedClip = false
    private var launchedCalc = false
    private var sandboxDirURL: URL { FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!.appendingPathComponent("SkyDrive/test-sandbox") }

    init(scriptHand: ScriptHand, catalog: AppCatalog, urlHand: URLWorkspaceHand) {
        self.scriptHand = scriptHand
        self.catalog = catalog
        self.urlHand = urlHand
    }

    private func ctx() -> ExecContext {
        ExecContext(catalog: catalog, hands: HandSet(url: urlHand, script: scriptHand, ax: AccessibilityHand()))
    }

    private func perform(_ op: OpCall) async -> HandActionResult? {
        guard let h = OpRegistry.standard.handler(for: op.name) else { return nil }
        return try? await h.perform(op, context: ctx())
    }

    static func isDark() -> Bool {
        (CFPreferencesCopyValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String) == "Dark"
    }

    func readVolume() async -> Int? {
        guard let raw = try? await scriptHand.runSource("output volume of (get volume settings)") else { return nil }
        return Int(raw)
    }

    func readBrightness() async -> Int? {
        guard let r = await perform(OpCall("bright.get")) else { return nil }
        return Int(r.summary.filter(\.isNumber))
    }

    func capture() async {
        volume = await readVolume()
        muted = (try? await scriptHand.runSource("output muted of (get volume settings)"))?.lowercased() == "true"
        brightness = await readBrightness()
        dark = Self.isDark()
        clipboard = NSPasteboard.general.string(forType: .string)
        modelMode = UserDefaults.standard.string(forKey: "skydrive.modelMode")
    }

    func restore() async {
        await restoreVolume(); await restoreBrightness(); await restoreDark(); restoreClipboard()
        if let m = modelMode { UserDefaults.standard.set(m, forKey: "skydrive.modelMode") } else { UserDefaults.standard.removeObject(forKey: "skydrive.modelMode") }
        _ = TimerCenter.shared; CaffeinateKeeper.shared.stop()
    }

    private func restoreVolume() async {
        guard touchedVolume else { return }
        if let v = volume { _ = try? await scriptHand.runSource("set volume output volume \(v)") }
        _ = try? await scriptHand.runSource("set volume output muted \(muted == true ? "true" : "false")")
        touchedVolume = false
    }
    private func restoreBrightness() async {
        guard touchedBright, let b = brightness else { return }
        _ = await perform(OpCall("bright.set", ["value": String(b)]))
        touchedBright = false
    }
    private func restoreDark() async {
        guard touchedDark else { return }
        _ = await perform(OpCall("appearance.set", ["mode": dark ? "dark" : "light"]))
        touchedDark = false
    }
    private func restoreClipboard() {
        guard touchedClip else { return }
        NSPasteboard.general.clearContents()
        if let c = clipboard { NSPasteboard.general.setString(c, forType: .string) }
        touchedClip = false
    }

    // MARK: before

    func prepare(plan: ExecutionPlan, ops: [OpCall], mode: P4Mode, sandbox: BraveSandbox?) async {
        let names = Set(ops.map(\.name))
        if names.contains(where: { $0.hasPrefix("vol.") }) { touchedVolume = true }
        if names.contains(where: { $0.hasPrefix("bright.") }) { touchedBright = true }
        if names.contains(where: { $0.hasPrefix("appearance.") }) { touchedDark = true }
        if names.contains(where: { $0.hasPrefix("clip.") || $0 == "fs.copy_selected_path" || $0 == "br.tab.copy_url" }) || (names.contains("screenshot.take") && ops.contains { $0.args["mode"]?.hasSuffix("clipboard") == true }) { touchedClip = true }

        if mode == .live || mode == .intercepted {
            if names.contains("clip.open_url") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("https://example.org/skydrive-test", forType: .string) }
            if names.contains("clip.search") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("тестовый запрос", forType: .string) }
            if names.contains("clip.read") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString("SkyDrive тест 123", forType: .string) }
        }

        // Calculator: hide / quit / activate need it running, open needs it not running.
        let calc = "com.apple.calculator"
        var wantsRunning = false, wantsStopped = false
        for s in plan.steps {
            switch s.action {
            case .openApp(let a) where a.bundleID == calc: wantsStopped = true
            case .hideApp(let a) where a.bundleID == calc: wantsRunning = true
            case .op(let c) where (c.args["app"] ?? "") == calc: wantsRunning = true
            default: break
            }
        }
        if mode == .live || mode == .intercepted {
            let running = !NSRunningApplication.runningApplications(withBundleIdentifier: calc).isEmpty
            if wantsRunning, !running, let app = catalog.app(bundleID: calc) {
                let cfg = NSWorkspace.OpenConfiguration(); cfg.activates = false
                _ = try? await NSWorkspace.shared.openApplication(at: app.appURL, configuration: cfg)
                launchedCalc = true
                for _ in 0..<30 where NSRunningApplication.runningApplications(withBundleIdentifier: calc).isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                try? await Task.sleep(for: .milliseconds(300))
            } else if wantsStopped, running, launchedCalc {
                for r in NSRunningApplication.runningApplications(withBundleIdentifier: calc) { r.terminate() }
                for _ in 0..<30 where !NSRunningApplication.runningApplications(withBundleIdentifier: calc).isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            }
        }

        if mode == .sandboxBrowser, let sb = sandbox {
            try? await sb.resetFixture()
            if names.contains("br.tab.restore") {
                ClosedTabStack.shared.clear()
                if let tabs = try? await sb.backend.listTabs(bundleID: sb.bundleID), let active = tabs.first(where: \.active) {
                    ClosedTabStack.shared.push([active])
                    try? await sb.backend.closeTabs(bundleID: sb.bundleID, tabs: [active])
                    try? await Task.sleep(for: .milliseconds(150))
                }
            }
        }
    }

    // MARK: after

    func verify(plan: ExecutionPlan, ops: [OpCall], mode: P4Mode, sandbox: BraveSandbox?, outcome: ExecutionOutcome, confirmationAsked: Bool) async -> String? {
        let reply = outcome.reply ?? ""
        for s in plan.steps {
            switch s.action {
            case .openApp(let a) where a.bundleID == "com.apple.calculator" && mode == .live:
                try? await Task.sleep(for: .milliseconds(150))
                if NSRunningApplication.runningApplications(withBundleIdentifier: a.bundleID).isEmpty { return "Калькулятор не запущен" }
                launchedCalc = true
            case .hideApp(let a) where a.bundleID == "com.apple.calculator" && mode == .live:
                if NSRunningApplication.runningApplications(withBundleIdentifier: a.bundleID).first?.isHidden != true { return "Калькулятор не скрыт" }
            default: break
            }
        }
        for c in ops {
            switch c.name {
            case "vol.set":
                guard let want = Int(c.args["value"] ?? ""), let now = await readVolume() else { return "не удалось прочитать громкость" }
                if abs(now - want) > 1 { return "громкость \(now), ждали \(want)" }
            case "vol.mute":
                let m = (try? await scriptHand.runSource("output muted of (get volume settings)"))?.lowercased() == "true"
                if m != ((c.args["state"] ?? "on") == "on") { return "mute не изменился" }
            case "bright.set":
                guard let want = Int(c.args["value"] ?? ""), let now = await readBrightness() else { return "не удалось прочитать яркость" }
                if abs(now - want) > 3 { return "яркость \(now), ждали \(want)" }
            case "appearance.set":
                let want = c.args["mode"] == "dark"
                if c.args["mode"] != "toggle", Self.isDark() != want { return "тема не переключилась" }
            case "clip.set":
                if NSPasteboard.general.string(forType: .string) != c.args["text"] { return "буфер не совпал" }
            case "clip.clear":
                if (NSPasteboard.general.string(forType: .string) ?? "").isEmpty == false { return "буфер не очищен" }
            case "clip.read":
                if !reply.contains("SkyDrive тест") { return "ответ не содержит буфер" }
            case "timer.start":
                if TimerCenter.shared.status().isEmpty { return "таймер не создан" }
            case "caffeinate.set":
                if (c.args["state"] ?? "on") == "on", !CaffeinateKeeper.shared.isRunning { return "caffeinate не запущен" }
            case "fs.new_folder", "fs.new_file":
                let name = c.args["name"] ?? ""
                let items = (try? FileManager.default.contentsOfDirectory(atPath: sandboxDirURL.path)) ?? []
                if !items.contains(where: { $0 == name || $0.hasPrefix(name) }) { return "в песочнице нет «\(name)»" }
            case "screenshot.take":
                if !(c.args["mode"] ?? "full").hasSuffix("clipboard"), (c.args["mode"] ?? "full") == "full" {
                    let items = (try? FileManager.default.contentsOfDirectory(atPath: sandboxDirURL.path)) ?? []
                    if !items.contains(where: { $0.hasSuffix(".png") }) { return "файл скриншота не создан" }
                }
            case "calc.eval", "convert.unit", "info.get", "random.roll", "time.in_city", "display.count", "app.list_running", "app.frontmost", "wifi.status":
                if reply.isEmpty { return "нет ответа" }
            case "app.quit":
                if (c.args["app"] ?? "") == "com.apple.calculator", mode == .live {
                    for _ in 0..<30 where !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
                    if !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.calculator").isEmpty { return "Калькулятор не закрылся" }
                }
            case let n where n.hasPrefix("br.") && mode == .sandboxBrowser:
                guard let sb = sandbox, let tabs = try? await sb.backend.listTabs(bundleID: sb.bundleID) else { return "не удалось прочитать вкладки" }
                let total = BraveSandbox.fixture.count
                switch n {
                case "br.tab.new", "br.tab.duplicate", "br.window":
                    if tabs.count != total + 1 { return "вкладок \(tabs.count), ждали \(total + 1)" }
                case "br.tab.close":
                    if tabs.count != total - 1 { return "вкладок \(tabs.count), ждали \(total - 1)" }
                case "br.tabs.close":
                    let scope = c.args["scope"] ?? "all"
                    if scope == "all", !tabs.isEmpty { return "остались вкладки: \(tabs.count)" }
                    if scope == "others", tabs.count != 1 { return "осталось \(tabs.count), ждали 1" }
                    if scope == "match" {
                        let removed = total - tabs.count
                        if removed < 1 { return "ничего не закрыто" }
                        if removed > 1, !confirmationAsked { return "закрыто \(removed) вкладок без вопроса" }
                    }
                    if scope != "match", !confirmationAsked { return "массовое закрытие без вопроса" }
                case "br.tab.goto", "br.tab.step":
                    if tabs.first(where: \.active)?.title == "Тестовая вкладка SkyDrive" { return "активная вкладка не сменилась" }
                case "br.tab.restore":
                    if tabs.count != total { return "вкладок \(tabs.count), ждали \(total)" }
                case "br.tab.copy_url":
                    if !(NSPasteboard.general.string(forType: .string) ?? "").contains("localhost") { return "адрес не скопирован" }
                case "br.tabs.list":
                    if reply.isEmpty { return "нет списка" }
                default: break
                }
            default: break
            }
        }
        return nil
    }

    func cleanup(plan: ExecutionPlan, ops: [OpCall], mode: P4Mode) async {
        let names = Set(ops.map(\.name))
        if names.contains(where: { $0.hasPrefix("timer.") }) { _ = TimerCenter.shared.cancelAll() }
        if names.contains("caffeinate.set") { CaffeinateKeeper.shared.stop() }
        if touchedVolume { await restoreVolume() }
        if touchedBright { await restoreBrightness() }
        if touchedDark { await restoreDark() }
        if touchedClip { restoreClipboard() }
        if names.contains("agent.mode") {
            if let m = modelMode { UserDefaults.standard.set(m, forKey: "skydrive.modelMode") } else { UserDefaults.standard.removeObject(forKey: "skydrive.modelMode") }
        }
        if launchedCalc {
            let calc = "com.apple.calculator"
            for r in NSRunningApplication.runningApplications(withBundleIdentifier: calc) { r.terminate() }
            for _ in 0..<30 where !NSRunningApplication.runningApplications(withBundleIdentifier: calc).isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
            launchedCalc = false
        }
        // sandbox folder contents are per-test
        if let items = try? FileManager.default.contentsOfDirectory(atPath: sandboxDirURL.path) {
            for i in items { try? FileManager.default.removeItem(at: sandboxDirURL.appendingPathComponent(i)) }
        }
    }
}
