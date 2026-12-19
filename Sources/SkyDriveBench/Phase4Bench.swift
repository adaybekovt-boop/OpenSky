import AppKit
import Foundation
import SkyDriveCore

// MARK: - model

struct P4Test: Sendable {
    let index: Int
    let phrase: String
    let expectedID: String
    let expectedSlots: [(String, String)]
    let tag: String
}

enum P4Mode: String, Codable, Sendable {
    case live = "live"
    case intercepted = "live (приложение/URL подменены)"
    case sandboxBrowser = "live в отдельном Brave"
    case planOnly = "только план"
}

struct P4Result: Codable, Sendable {
    var index: Int
    var phrase: String
    var tag: String
    var expectedID: String
    var routedID: String?
    var routeScore: Double?
    var routeOK: Bool
    var slotsOK: Bool
    var slotNote: String?
    var mode: P4Mode
    var modeReason: String?
    var executed: Bool
    var execOK: Bool
    var verifyNote: String?
    var status: String
    var firstActionMs: Double?
    var planMs: Double?
    var completedMs: Double?
    var confirmationAsked: Bool
    var error: String?
    var summary: String?
    var success: Bool { routeOK && slotsOK && execOK }
}

final class ScriptedYes: ConfirmationProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var _asked = 0
    var asked: Int { lock.withLock { _asked } }
    func confirm(_ request: ConfirmationRequest) async -> Bool { lock.withLock { _asked += 1 }; return true }
    func reset() { lock.withLock { _asked = 0 } }
}

// MARK: - runner

@MainActor
enum Phase4Bench {
    static func parseTests(_ paths: [String]) -> [P4Test] {
        var out: [P4Test] = []
        for path in paths {
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { print("не прочитан \(path)"); continue }
            let defaultTag = path.contains("blind") ? "blind" : "seen"
            for raw in text.split(separator: "\n") {
                let line = String(raw).trimmingCharacters(in: .whitespaces)
                if line.isEmpty || line.hasPrefix("#") { continue }
                let parts = line.components(separatedBy: " | ").map { $0.trimmingCharacters(in: .whitespaces) }
                guard parts.count >= 2 else { continue }
                var slots: [(String, String)] = []
                if parts.count >= 3, parts[2] != "-", !parts[2].isEmpty {
                    for pair in parts[2].split(separator: ";") {
                        let kv = pair.split(separator: "=", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
                        if kv.count == 2 { slots.append((kv[0], kv[1])) }
                    }
                }
                let tag = parts.count >= 4 ? parts[3] : defaultTag
                out.append(P4Test(index: out.count + 1, phrase: parts[0], expectedID: parts[1], expectedSlots: slots, tag: tag))
            }
        }
        return out
    }

    static func run(args: [String]) async {
        func arg(_ f: String) -> String? { if let i = args.firstIndex(of: f), i + 1 < args.count { return args[i + 1] }; return nil }
        let testPaths = (arg("--tests") ?? "").split(separator: ",").map(String.init)
        let label = arg("--label") ?? "run"
        let outDir = URL(fileURLWithPath: arg("--out-dir") ?? FileManager.default.currentDirectoryPath + "/bench_results", isDirectory: true)
        let useBrowser = !args.contains("--no-browser") && !args.contains("--plan-only")
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let tests = parseTests(testPaths)
        guard !tests.isEmpty else { print("Нет тестов: --tests файл1,файл2"); return }
        print("Тестов: \(tests.count)")

        // --- environment
        let catalog = AppScanner().scan()
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: catalog, library: lib)
        let supportDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("SkyDrive", isDirectory: true)
        let sandboxDir = supportDir.appendingPathComponent("test-sandbox", isDirectory: true)
        try? FileManager.default.removeItem(at: sandboxDir)
        try? FileManager.default.createDirectory(at: sandboxDir, withIntermediateDirectories: true)
        let yes = ScriptedYes()

        let urlHand = URLWorkspaceHand()
        let calcID = "com.apple.calculator"
        let calcWasRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: calcID).isEmpty
        urlHand.interceptor = { what in
            switch what {
            case .openApp(let a), .hideApp(let a): return !(a.bundleID == calcID && !calcWasRunning)
            case .openURL: return true
            }
        }
        let scriptHand = ScriptHand()
        let engine = ExecutionEngine(urlHand: urlHand, scriptHand: scriptHand, axHand: AccessibilityHand(),
                                     traceRecorder: TraceRecorder(logFileURL: nil), store: nil, catalog: catalog, tables: lib.tables)
        await engine.configure(confirmation: yes)

        // --- user's Brave footprint, sandbox browser
        let braveEntry = catalog.entries.first { $0.bundleID.lowercased().contains("brave") }
        let braveBefore = braveEntry.map { BraveFootprint.capture(bundleID: $0.bundleID) }
        var sandbox: BraveSandbox?
        var sandboxNote = "не запрашивался"
        if useBrowser, let b = braveEntry, let sb = BraveSandbox(bundleID: b.bundleID, appURL: b.appURL, supportDir: supportDir) {
            do {
                try await sb.start()
                sandbox = sb
                sandboxNote = "отдельный экземпляр Brave: временный профиль, порт \(sb.cdpPort), тестовые страницы на *.localhost:\(sb.server?.port ?? 0)"
            } catch {
                sandboxNote = "не поднялся: \(error.localizedDescription)"
                await sb.shutdown()
            }
        }
        print("Браузер для тестов: \(sandboxNote)")

        // --- system state to restore
        let state = StateGuard(scriptHand: scriptHand, catalog: catalog, urlHand: urlHand)
        await state.capture()

        var results: [P4Result] = []
        for t in tests {
            let r = await runOne(t, router: router, lib: lib, engine: engine, catalog: catalog, sandbox: sandbox,
                                 sandboxDir: sandboxDir, yes: yes, calcWasRunning: calcWasRunning, state: state, forcePlanOnly: args.contains("--plan-only"))
            results.append(r)
            let mark = r.success ? "✓" : "✗"
            let ms = r.firstActionMs ?? r.planMs
            print(String(format: "%@ %3d [%@] «%@» → %@ %@ %@", mark, t.index, t.tag, t.phrase, r.routedID ?? "—", r.mode.rawValue, ms.map { String(format: "%.1f мс", $0) } ?? ""))
            if !r.success {
                var why: [String] = []
                if !r.routeOK { why.append("ожидалось \(t.expectedID)") }
                if !r.slotsOK { why.append("слоты: \(r.slotNote ?? "")") }
                if !r.execOK { why.append("выполнение: \(r.error ?? r.verifyNote ?? r.status)") }
                print("      " + why.joined(separator: "; "))
            }
        }

        // --- teardown
        await state.restore()
        var sandboxReport: [String] = []
        if let sb = sandbox {
            await sb.shutdown()
            sandboxReport.append("Отдельный Brave закрыт, временный профиль удалён: \(sb.profileRemoved ? "да" : "НЕТ")")
        }
        if NSRunningApplication.runningApplications(withBundleIdentifier: calcID).count > 0 && !calcWasRunning {
            for r in NSRunningApplication.runningApplications(withBundleIdentifier: calcID) { r.terminate() }
        }
        try? FileManager.default.removeItem(at: sandboxDir)
        if let b = braveEntry, let before = braveBefore {
            try? await Task.sleep(for: .milliseconds(600))
            let after = BraveFootprint.capture(bundleID: b.bundleID)
            let same = before.pids == after.pids
            let winsSame = before.windows == after.windows
            sandboxReport.append("Brave пользователя: процессы до \(before.pids) / после \(after.pids) — \(same ? "те же" : "ИЗМЕНИЛИСЬ"); окон до \(before.windows.count) / после \(after.windows.count) — \(winsSame ? "идентичны (id, размеры, заголовки)" : "отличаются (сверь заголовки: активная вкладка могла сменить страницу сама)")")
        }

        // --- report
        let report = renderReport(label: label, results: results, sandboxNote: sandboxNote, extra: sandboxReport, lib: lib, catalog: catalog)
        let stamp = label
        try? report.write(to: outDir.appendingPathComponent("phase4_\(stamp).md"), atomically: true, encoding: .utf8)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(results) { try? data.write(to: outDir.appendingPathComponent("phase4_\(stamp).json")) }
        print("\n" + report.components(separatedBy: "\n## Таблица").first!)
        print("Отчёты: \(outDir.path)/phase4_\(stamp).md")
    }

    // MARK: single test

    static func runOne(
        _ t: P4Test, router: CommandRouter, lib: CommandLibrary, engine: ExecutionEngine, catalog: AppCatalog,
        sandbox: BraveSandbox?, sandboxDir: URL, yes: ScriptedYes, calcWasRunning: Bool, state: StateGuard, forcePlanOnly: Bool = false
    ) async -> P4Result {
        let plan = router.route(t.phrase)
        let routedID = plan.flatMap { $0.commandID ?? $0.routeName }
        let routeOK = routedID == t.expectedID
        var result = P4Result(
            index: t.index, phrase: t.phrase, tag: t.tag, expectedID: t.expectedID, routedID: routedID,
            routeScore: plan?.confidence, routeOK: routeOK, slotsOK: true, slotNote: nil, mode: .planOnly, modeReason: nil,
            executed: false, execOK: false, verifyNote: nil, status: "не маршрутизировано", firstActionMs: nil, planMs: nil,
            completedMs: nil, confirmationAsked: false, error: nil, summary: nil
        )
        guard let plan else { result.error = "нет плана — это материал для модели"; return result }

        // slots
        if !t.expectedSlots.isEmpty {
            if let m = router.libraryMatch(t.phrase), m.command.id == plan.commandID {
                var bad: [String] = []
                for (name, want) in t.expectedSlots {
                    guard let b = m.bindings[name] else { bad.append("\(name): нет"); continue }
                    if !looseEqual(want, b, slot: name) { bad.append("\(name): ждали «\(want)», получили «\(b.display)»") }
                }
                if !bad.isEmpty { result.slotsOK = false; result.slotNote = bad.joined(separator: "; ") }
            } else {
                result.slotsOK = false
                result.slotNote = "нет разбора слотов (выбрана \(plan.commandID ?? plan.routeName))"
            }
        }

        // mode
        var (mode, reason) = classify(plan: plan, calcWasRunning: calcWasRunning, sandboxAvailable: sandbox != nil)
        if forcePlanOnly { mode = .planOnly; reason = "запуск --plan-only" }
        result.mode = mode
        result.modeReason = reason

        var opts = RunOptions()
        opts.outputDirectory = sandboxDir
        opts.searchRoots = [sandboxDir]
        opts.dryRun = (mode == .planOnly)
        if mode == .sandboxBrowser, let sb = sandbox {
            opts.chromiumBackend = sb.backend
            opts.browserScope = BrowserScope(browser: sb.bundleID)
        }
        await engine.configure(options: opts)
        yes.reset()

        // set-up
        let ops = plan.steps.compactMap { s -> OpCall? in if case .op(let c) = s.action { return c }; return nil }
        await state.prepare(plan: plan, ops: ops, mode: mode, sandbox: sandbox)

        let outcome = await engine.execute(text: t.phrase, using: router)
        let trace = outcome.trace
        result.executed = mode != .planOnly
        result.status = trace.status.rawValue
        result.summary = outcome.reply ?? trace.outputSummary
        result.planMs = trace.textToPlanMs
        result.firstActionMs = mode == .planOnly ? nil : trace.textToFirstActionMs
        result.completedMs = trace.textToCompletedMs
        result.confirmationAsked = trace.events.contains { $0.stage == .confirmationAsked } || yes.asked > 0

        if mode == .planOnly {
            result.execOK = trace.status == .succeeded
            result.verifyNote = planCheck(plan: plan, catalog: catalog)
            if result.verifyNote != nil { result.execOK = false }
        } else {
            result.execOK = trace.status == .succeeded
            result.error = trace.errorMessage
            if result.execOK, let note = await state.verify(plan: plan, ops: ops, mode: mode, sandbox: sandbox, outcome: outcome, confirmationAsked: result.confirmationAsked) {
                result.execOK = false
                result.verifyNote = note
            }
        }
        await state.cleanup(plan: plan, ops: ops, mode: mode)
        return result
    }

    /// Plan-only rows still have to be well-formed: every op is known and its required arguments are present.
    static func planCheck(plan: ExecutionPlan, catalog: AppCatalog) -> String? {
        for s in plan.steps {
            guard case .op(let c) = s.action else { continue }
            let known = OpRegistry.standard.handler(for: c.name) != nil || OpRegistry.engineOps.contains(c.name)
            if !known { return "неизвестная операция \(c.name)" }
            let required: [String: [String]] = [
                "vol.set": ["value"], "bright.set": ["value"], "keys.press": ["combo"], "keys.type": ["text"], "menu.click": ["item"],
                "fs.open_folder": ["path"], "fs.open_named": ["name"], "fs.new_folder": ["name"], "fs.new_file": ["name"],
                "fs.trash_named": ["name"], "msg.send": ["to", "text"], "reminders.add": ["text"], "calendar.new_event": ["title"],
                "clip.set": ["text"], "timer.start": ["seconds"], "calc.eval": ["expr"], "time.in_city": ["tz"],
            ]
            for key in required[c.name] ?? [] where (c.args[key] ?? "").isEmpty {
                return "\(c.name): пустой аргумент «\(key)»"
            }
        }
        return nil
    }

    // MARK: classification

    static func classify(plan: ExecutionPlan, calcWasRunning: Bool, sandboxAvailable: Bool) -> (P4Mode, String?) {
        var mode: P4Mode = .live
        func raise(_ m: P4Mode) {
            func rank(_ x: P4Mode) -> Int { switch x { case .live: return 0; case .intercepted: return 1; case .sandboxBrowser: return 2; case .planOnly: return 3 } }
            if rank(m) > rank(mode) { mode = m }
        }
        var reason: String?
        func planOnly(_ why: String) { raise(.planOnly); reason = reason ?? why }

        let liveOps: Set<String> = [
            "info.get", "calc.eval", "convert.unit", "random.roll", "time.in_city", "timer.start", "timer.cancel", "timer.status",
            "clip.read", "clip.set", "clip.clear", "vol.get", "vol.set", "vol.change", "vol.mute", "bright.get", "bright.set", "bright.change",
            "appearance.get", "appearance.set", "caffeinate.set", "display.count", "app.list_running", "app.frontmost", "say", "reply",
            "agent.help", "agent.stop", "agent.mode", "wifi.status", "screenshot.take", "fs.new_folder", "fs.new_file", "fs.startup_disk",
            "fs.front_folder", "fs.selection_info", "fs.copy_selected_path",
        ]
        for s in plan.steps {
            switch s.action {
            case .openApp(let a), .hideApp(let a):
                if a.bundleID == "com.apple.calculator", !calcWasRunning { raise(.live) } else { raise(.intercepted) }
            case .openURL:
                raise(.intercepted)
            case .runScript, .captureWindowSnapshot, .clickElementRef, .clickElementByName, .blockedAction, .confirmableAction:
                planOnly("шаг трогает чужой интерфейс")
            case .op(let c):
                if liveOps.contains(c.name) { continue }
                switch c.name {
                case "clip.open_url", "clip.search": raise(.intercepted)
                case "app.activate":
                    let id = c.args["app"] ?? ""
                    if id == "com.apple.calculator", !calcWasRunning { raise(.live) } else { raise(.intercepted) }
                case "app.quit", "app.force_quit":
                    if (c.args["app"] ?? "") == "com.apple.calculator", !calcWasRunning, c.name == "app.quit" { raise(.live) }
                    else { planOnly("закрыло бы приложение пользователя") }
                case "br.tab.pin", "br.window.close":
                    planOnly("нужен Универсальный доступ (меню/окна Brave)")
                case "br.window", "br.tab.restore":
                    if sandboxAvailable, c.name == "br.window" || true { raise(.sandboxBrowser) } else { planOnly("нет отдельного Brave") }
                default:
                    if c.name.hasPrefix("br.") {
                        if sandboxAvailable { raise(.sandboxBrowser) } else { planOnly("нет отдельного Brave") }
                    } else if c.name.hasPrefix("keys.") || c.name.hasPrefix("win.") || c.name.hasPrefix("menu.") {
                        planOnly("нужен Универсальный доступ (события клавиш/окна/меню)")
                    } else if c.name.hasPrefix("media.") {
                        planOnly("нужна автоматизация плеера / медиа-клавиши")
                    } else if ["notes.new", "reminders.add", "calendar.new_event", "mail.compose", "msg.compose", "msg.send"].contains(c.name) {
                        planOnly("создало бы данные в чужом приложении")
                    } else if c.name.hasPrefix("power.") || ["dnd.set", "wifi.set", "display.sleep"].contains(c.name) {
                        planOnly("изменило бы состояние всей системы")
                    } else if c.name.hasPrefix("fs.") {
                        planOnly("открыло бы окна Finder / тронуло бы файлы пользователя")
                    } else if c.name.hasPrefix("app.") {
                        planOnly("тронуло бы окна приложений пользователя")
                    } else {
                        planOnly("операция не входит в безопасный набор")
                    }
                }
            }
        }
        return (mode, reason)
    }

    // MARK: slot comparison

    static func looseEqual(_ want: String, _ b: SlotBinding, slot: String) -> Bool {
        let candidates = [b.display, b.value, b.raw].filter { !$0.isEmpty }
        let w = FuzzyMatcher.normalize(want)
        for c in candidates {
            let n = FuzzyMatcher.normalize(c)
            if n == w || n.contains(w) || w.contains(n) { return true }
            if RuMorph.tokenize(c).map(\.stem) == RuMorph.tokenize(want).map(\.stem) { return true }
        }
        // numbers: "15" vs "15.0"
        if let a = Double(want.filter { $0.isNumber || $0 == "." }), candidates.contains(where: { Double($0.filter { $0.isNumber || $0 == "." }) == a }) { return true }
        // key combos: "Command+Shift+N" vs cmd+shift+n
        func comboSet(_ s: String) -> Set<String> {
            let m = ["command": "cmd", "⌘": "cmd", "control": "ctrl", "⌃": "ctrl", "alt": "option", "⌥": "option", "⇧": "shift", "cmd": "cmd", "shift": "shift", "ctrl": "ctrl", "option": "option"]
            var out = Set<String>()
            var cur = ""
            for ch in s.lowercased() { if ch == "+" || ch == " " || ch == "-" { if !cur.isEmpty { out.insert(m[cur] ?? cur); cur = "" } } else if "⌘⌃⌥⇧".contains(ch) { if !cur.isEmpty { out.insert(m[cur] ?? cur); cur = "" }; out.insert(m[String(ch)]!) } else { cur.append(ch) } }
            if !cur.isEmpty { out.insert(m[cur] ?? cur) }
            return out
        }
        if slot == "combo" || want.contains("+") { let a = comboSet(want); if candidates.contains(where: { comboSet($0) == a }) { return true } }
        // durations: "5 мин" ~ value seconds
        if slot == "d" || slot == "duration", let secs = Int(b.value) {
            let digits = Int(want.filter(\.isNumber)) ?? -1
            let lw = want.lowercased()
            if lw.contains("мин") && digits * 60 == secs { return true }
            if lw.contains("сек") && digits == secs { return true }
            if (lw.contains("час") || lw.contains("ч")) && digits * 3600 == secs { return true }
        }
        return false
    }

    // MARK: report

    static func percentile(_ xs: [Double], _ p: Double) -> Double? {
        guard !xs.isEmpty else { return nil }
        let s = xs.sorted()
        return s[min(s.count - 1, Int(Double(s.count - 1) * p + 0.5))]
    }

    static func renderReport(label: String, results: [P4Result], sandboxNote: String, extra: [String], lib: CommandLibrary, catalog: AppCatalog) -> String {
        var md = "# Фаза 4 — прогон «\(label)»\n\n"
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        md += "Дата: \(df.string(from: Date())) · macOS \(ProcessInfo.processInfo.operatingSystemVersionString) · библиотека: \(lib.commands.count) команд, \(lib.phraseCount) шаблонов фраз · приложений в каталоге: \(catalog.entries.count)\n\n"
        func rate(_ rs: [P4Result], _ f: (P4Result) -> Bool) -> String { rs.isEmpty ? "—" : "\(rs.filter(f).count)/\(rs.count) (\(Int(Double(rs.filter(f).count) / Double(rs.count) * 100))%)" }
        md += "## Итог\n\n| набор | команд | маршрут верный | слоты верны | выполнено / план корректен | полный успех |\n|---|---|---|---|---|---|\n"
        for (name, rs) in [("все", results), ("слепые (ни разу не виденные)", results.filter { $0.tag == "blind" }), ("уже виденные", results.filter { $0.tag != "blind" })] {
            md += "| \(name) | \(rs.count) | \(rate(rs) { $0.routeOK }) | \(rate(rs) { $0.slotsOK }) | \(rate(rs) { $0.execOK }) | \(rate(rs) { $0.success }) |\n"
        }
        md += "\nРазличных команд библиотеки в тесте: \(Set(results.compactMap { $0.routedID }).count) · ожидалось разных: \(Set(results.map(\.expectedID)).count)\n\n"
        md += "## Режимы выполнения\n\n| режим | строк | успех |\n|---|---|---|\n"
        for m in [P4Mode.live, .intercepted, .sandboxBrowser, .planOnly] {
            let rs = results.filter { $0.mode == m }
            md += "| \(m.rawValue) | \(rs.count) | \(rate(rs) { $0.success }) |\n"
        }
        let ttfa = results.compactMap { $0.mode == .planOnly ? nil : $0.firstActionMs }
        let plans = results.compactMap(\.planMs)
        func f(_ x: Double?) -> String { x.map { String(format: "%.1f", $0) } ?? "—" }
        md += "\n## Время до первого действия (текст готов → первое действие, мс)\n\n"
        md += "Живые прогоны: n=\(ttfa.count) · медиана \(f(percentile(ttfa, 0.5))) · p95 \(f(percentile(ttfa, 0.95))) · худшее \(f(ttfa.max()))\n\n"
        md += "Разбор команды до готового плана (все строки): n=\(plans.count) · медиана \(f(percentile(plans, 0.5))) · p95 \(f(percentile(plans, 0.95))) · худшее \(f(plans.max()))\n\n"
        md += "Браузер: \(sandboxNote)\n\n"
        for e in extra { md += "- \(e)\n" }
        let failed = results.filter { !$0.success }
        md += "\n## Не прошли (\(failed.count)) — материал для модели и правок данных\n\n"
        if failed.isEmpty { md += "нет\n" }
        for r in failed {
            var why: [String] = []
            if !r.routeOK { why.append("маршрут: \(r.routedID ?? "нет совпадения") вместо \(r.expectedID)") }
            if !r.slotsOK { why.append("слоты: \(r.slotNote ?? "")") }
            if r.routeOK, !r.execOK { why.append("выполнение: \(r.error ?? r.verifyNote ?? r.status)") }
            md += "- #\(r.index) [\(r.tag)] «\(r.phrase)» — \(why.joined(separator: "; "))\n"
        }
        md += "\n## Таблица\n\n| # | набор | фраза | ожидалось | выбрано | уверенность | режим | статус | до первого действия, мс | разбор, мс | итог |\n|---|---|---|---|---|---|---|---|---|---|---|\n"
        for r in results {
            md += "| \(r.index) | \(r.tag) | \(r.phrase.replacingOccurrences(of: "|", with: "¦")) | \(r.expectedID) | \(r.routedID ?? "—") | \(r.routeScore.map { String(format: "%.2f", $0) } ?? "—") | \(r.mode.rawValue) | \(r.status) | \(f(r.firstActionMs)) | \(f(r.planMs)) | \(r.success ? "✓" : "✗") |\n"
        }
        return md
    }
}
