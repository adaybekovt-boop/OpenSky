import Foundation
import SkyDriveCore

/// `SkyDriveBench phase5 [--tests FILE] [--speed fast|accurate|both] [--limit N] [--label X] [--out-dir D]
///                       [--provider ID] [--model M] [--secondary ID[:M]] [--bypass-router] [--max-turns N]`
/// With a key (Keychain or the provider's env var) it sends the lines the algorithm does not know to the model in dry-run mode
/// (the plan is built and checked, nothing is executed). Without one it says so and only checks the stream → engine path on a stub.
/// By default the pair set in the app is measured; `--provider`/`--model`/`--secondary` measure another one without touching Settings.
/// `--bypass-router` sends every line to the model, so the model itself is measured on all of them.
enum Phase5Bench {
    struct Row {
        var phrase: String
        var expected: [String]
        var routedByAlgorithm: String?
        /// `--bypass-router`: the line went to the model, but the algorithm would have taken it.
        var routerWouldTake = false
        var tools: [String] = []
        var firstStepMs: Double?
        var totalMs: Double?
        var modelCalls = 0
        var ok = false
        var softOK = false
        var error: String?
    }

    static func run(args: [String]) async {
        func arg(_ f: String) -> String? { args.firstIndex(of: f).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }
        let testsPath = arg("--tests") ?? FileManager.default.currentDirectoryPath + "/docs/phase5_unknown_100.txt"
        let label = arg("--label") ?? "run"
        let outDir = URL(fileURLWithPath: arg("--out-dir") ?? FileManager.default.currentDirectoryPath + "/bench_results", isDirectory: true)
        let limit = arg("--limit").flatMap(Int.init)
        let speeds: [ModelSpeed] = {
            switch arg("--speed") ?? "both" { case "fast": return [.fast]; case "accurate": return [.accurate]; default: return [.fast, .accurate] }
        }()
        try? FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        var tests: [(String, [String])] = []
        for raw in ((try? String(contentsOfFile: testsPath, encoding: .utf8)) ?? "").split(separator: "\n") {
            let l = raw.trimmingCharacters(in: .whitespaces)
            if l.isEmpty || l.hasPrefix("#") { continue }
            let parts = l.components(separatedBy: " | ")
            guard parts.count >= 2 else { continue }
            tests.append((parts[0], parts[1].split(separator: "+").map(String.init)))
        }
        if let limit { tests = Array(tests.prefix(limit)) }

        let catalog = AppScanner().scan()
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: catalog, library: lib)
        let settings = ModelSettings.load()
        let bypass = args.contains("--bypass-router")
        let maxTurns = arg("--max-turns").flatMap(Int.init) ?? 2
        let primarySlot = slot(provider: arg("--provider"), model: arg("--model"), fallback: settings.primary)
        let secondarySlot: ModelSlot? = {
            guard let raw = arg("--secondary") else { return arg("--provider") == nil ? settings.secondary : nil }
            if raw == "none" { return nil }
            let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
            return slot(provider: parts[0], model: parts.count > 1 ? parts[1] : nil, fallback: nil)
        }()
        let first = primarySlot?.makeProvider()
        let second = secondarySlot?.makeProvider()
        let provider: (any ModelProvider)? = {
            guard let first else { return second }
            guard let second else { return first }
            return FallbackProvider(primary: first, secondary: second)
        }()
        let live = provider != nil

        var md = "# Фаза 5 — прогон «\(label)»\n\n\(ISO8601DateFormatter().string(from: Date())) · библиотека: \(lib.commands.count) команд · строк в списке: \(tests.count)\n\n"

        // The algorithm first: how many of the "unknown" lines does it take after all?
        var byAlgorithm = 0
        for (phrase, _) in tests where router.route(phrase) != nil { byAlgorithm += 1 }
        md += "Алгоритм сам берёт \(byAlgorithm) из \(tests.count) строк списка; остальные \(tests.count - byAlgorithm) уходят в модель.\n\n"
        if bypass { md += "Режим `--bypass-router`: все \(tests.count) строк отправлены в модель, мимо алгоритма — замер самой модели.\n\n" }

        // Stub: stream → engine, no key needed.
        md += await stubCheck(catalog: catalog, lib: lib)

        if !live {
            let wanted = [primarySlot, secondarySlot].compactMap { $0 }.map { "\($0.providerID.rawValue) (\(ProviderCatalog.preset($0.providerID).envVars.joined(separator: " / ")))" }
            md += "\n## Живой путь\n\n**Не запускался: нет ключа** для \(wanted.joined(separator: ", ")) ни в Keychain (`com.skydrive.app.provider-keys`), ни в переменной окружения.\n"
            md += "Что нужно для запуска: ключ в Настройках приложения (или переменная окружения), затем `SkyDriveBench phase5 --speed both`. Результаты Fast и Accurate на одних и тех же строках будут записаны сюда.\n"
            print(md)
            try? md.write(to: outDir.appendingPathComponent("phase5_\(label).md"), atomically: true, encoding: .utf8)
            return
        }

        guard let provider else { return }
        let pairName = [primarySlot, secondarySlot].compactMap { $0 }.map { "\($0.providerID.rawValue) · \($0.model)" }.joined(separator: " → запасная ")
        md += "\n## Живой путь: \(pairName)\n\nХодов модели на строку не больше \(maxTurns) (dry-run: шаги строятся и проверяются, но не выполняются).\n\n"
        for speed in speeds {
            var rows: [Row] = []
            for (phrase, expected) in tests {
                var row = Row(phrase: phrase, expected: expected)
                row.routerWouldTake = bypass && router.route(phrase) != nil
                if !bypass, let plan = router.route(phrase) { row.routedByAlgorithm = plan.commandID ?? plan.routeName; row.ok = true; rows.append(row); continue }
                let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: catalog, tables: lib.tables)
                var o = RunOptions(); o.dryRun = true
                await engine.configure(options: o)
                let agent = ModelAgent(provider: provider, engine: engine, catalog: catalog, library: lib, speed: speed)
                agent.maxTurns = maxTurns
                let outcome = await agent.run(text: phrase)
                row.modelCalls = outcome.trace.modelCalls
                row.firstStepMs = outcome.trace.offsetMs(for: .planSelected)
                row.totalMs = outcome.trace.offsetMs(for: .completed)
                let steps = outcome.plan?.steps ?? []
                row.tools = steps.map(toolKind)
                if outcome.trace.status == .failed { row.error = outcome.trace.errorMessage }
                row.ok = judge(expected: expected, steps: steps) && row.error == nil
                row.softOK = row.ok || (judgeSoft(expected: expected, steps: steps) && row.error == nil)
                rows.append(row)
                print("\(row.ok ? "✓" : "✗") [\(speed.rawValue)] «\(phrase)» → \(row.tools.joined(separator: "+")) \(row.firstStepMs.map { String(format: "%.0f мс", $0) } ?? "—")")
            }
            let viaModel = rows.filter { $0.routedByAlgorithm == nil }
            let ok = viaModel.filter(\.ok).count
            let firsts = viaModel.compactMap(\.firstStepMs).sorted()
            func pct(_ q: Double) -> String { firsts.isEmpty ? "—" : String(format: "%.0f", firsts[min(firsts.count - 1, Int(Double(firsts.count) * q))]) }
            let accuracy = viaModel.isEmpty ? 0 : Double(ok) * 100 / Double(viaModel.count)
            let calls = viaModel.isEmpty ? 0 : Double(viaModel.map(\.modelCalls).reduce(0, +)) / Double(viaModel.count)
            let median = firsts.isEmpty ? nil : firsts[firsts.count / 2]
            let passes = accuracy >= 85 && (median ?? .infinity) <= 1500
            md += "### \(speed == .fast ? "Быстро" : "Точно")\n\n"
            md += "| провайдер · модель | строк через модель | верно | точность | до первого шага: медиана | p95 | худшее | вызовов модели на строку | порог MVP (≥85%, ≤1,5 с) |\n|---|---|---|---|---|---|---|---|---|\n"
            md += "| \(pairName) | \(viaModel.count) | \(ok) | \(String(format: "%.1f", accuracy))% | \(pct(0.5)) мс | \(pct(0.95)) мс | \(firsts.last.map { String(format: "%.0f", $0) } ?? "—") мс | \(String(format: "%.2f", calls)) | \(passes ? "да" : "нет") |\n\n"
            let soft = viaModel.filter(\.softOK).count
            md += "Мягкая оценка (ответ библиотечной командой засчитан вместо reply; в порог не идёт): верно \(soft) из \(viaModel.count) (\(viaModel.isEmpty ? 0 : soft * 100 / viaModel.count)%).\n\n"
            if bypass {
                let unknown = viaModel.filter { !$0.routerWouldTake }
                let okUnknown = unknown.filter(\.ok).count
                md += "Из них строк, которые алгоритм не берёт (обычный путь в модель): \(unknown.count), верно \(okUnknown) (\(unknown.isEmpty ? 0 : okUnknown * 100 / unknown.count)%). Строки с ⁽ᵃ⁾ алгоритм взял бы сам.\n\n"
            }
            md += "| фраза | ждали | получили | до первого шага, мс | итог |\n|---|---|---|---|---|\n"
            for r in viaModel { md += "| \(r.phrase)\(r.routerWouldTake ? " ⁽ᵃ⁾" : "") | \(r.expected.joined(separator: "+")) | \(r.tools.joined(separator: "+")) | \(r.firstStepMs.map { String(format: "%.0f", $0) } ?? "—") | \(r.ok ? "✓" : "✗\(r.error.map { " " + Secrets.redact($0) } ?? "")") |\n" }
            md += "\n"
        }
        print(md)
        try? md.write(to: outDir.appendingPathComponent("phase5_\(label).md"), atomically: true, encoding: .utf8)
    }

    /// The name of the model tool a step came from, as the test list writes it.
    static func toolKind(_ s: PlanStep) -> String {
        switch s.action {
        case .openApp: return "open_app"
        case .openURL: return "open_url"
        case .captureWindowSnapshot: return "window_snapshot"
        case .clickElementRef, .clickElementByName: return "click"
        case .op(let c):
            switch c.name {
            case "keys.type": return "type_text"
            case "keys.press": return "press_keys"
            case "menu.click": return "menu_item"
            case "reply": return "reply"
            case "agent.ask": return "ask_confirmation"
            case "agent.consent": return "confirm_gate"
            case "ax.click_find": return c.args["focus"] == "1" ? "focus_field" : "click_element"
            case "text.paste": return "paste_text"
            case "screen.ocr": return "screen_ocr"
            case "screen.capture": return "look_at_screen"
            case "sys.context": return "system_context"
            case "fs.spotlight": return "spotlight_search"
            case "clip.set": return "copy_text"
            case "ui.sticker", "ui.stickers_clear": return "place_sticker"
            default:
                if c.name.hasPrefix("sel.") { return "selected_context" }
                if c.name.hasPrefix("br.") { return "browser_control" }
                return "run_command"
            }
        default: return "other"
        }
    }

    /// Which expected kinds a step does. The newer tools do the work of the older ones the list was written for:
    /// `click_element` finds and presses in one call (window_snapshot + click), `focus_and_paste` types, `browser_control`
    /// reads the tabs, and a step that sends, pays or shuts down meets «ask_confirmation» because the engine asks for it.
    static func satisfies(_ s: PlanStep) -> Set<String> {
        let kind = toolKind(s)
        var out: Set<String> = [kind]
        switch kind {
        case "click_element": out.formUnion(["click", "press_keys", "menu_item"])
        case "paste_text": out.insert("type_text")
        case "menu_item": out.insert("press_keys")
        case "confirm_gate": out.insert("ask_confirmation")      // a risky library command: the system itself asks first
        case "press_keys": out.insert("menu_item")
        case "browser_control", "spotlight_search", "system_context", "selected_context", "copy_text": out.insert("run_command")
        default: break
        }
        if case .op(let c) = s.action {
            if c.name == "br.tab.new" { out.insert("open_url") }
            if RiskTable.classify(c) == .requiresConfirmation { out.insert("ask_confirmation") }
            if c.name == "ax.click_find", RiskTable.clickRequest(label: c.args["query"] ?? "") != nil { out.insert("ask_confirmation") }
        }
        return out
    }

    /// The soft score, reported apart: a library command may answer a question the list expected a reply to
    /// («какой сегодня день» → the date command). It is not used for the MVP threshold.
    static func judgeSoft(expected: [String], steps: [PlanStep]) -> Bool {
        judge(expected: expected.map { $0 == "reply" ? "reply|run_command" : $0 }, steps: steps)
    }

    /// Steps that look at the window, or that change it and so bring the window state back to the model by themselves.
    static func observes(_ s: PlanStep) -> Bool {
        ["window_snapshot", "click_element", "screen_ocr", "look_at_screen", "system_context", "browser_control", "open_url", "open_app"].contains(toolKind(s))
    }

    /// Each expected tool kind must be met by a different step; order and extras do not matter.
    /// `window_snapshot` is a look, not an action: any step that looks (or brings the window back) meets it without being used up.
    static func judge(expected: [String], steps: [PlanStep]) -> Bool {
        var pool = steps
        for e in expected {
            let kind = String(e.split(separator: ":").first ?? "")
            if kind == "window_snapshot" {
                guard steps.contains(where: observes) else { return false }
                continue
            }
            let kinds = Set(kind.split(separator: "|").map(String.init))
            guard let i = pool.firstIndex(where: { !satisfies($0).isDisjoint(with: kinds) }) else { return false }
            pool.remove(at: i)
        }
        return true
    }

    /// A slot from `--provider` / `--model`, or the one from Settings when neither is given.
    static func slot(provider: String?, model: String?, fallback: ModelSlot?) -> ModelSlot? {
        guard let provider else {
            guard var s = fallback else { return nil }
            if let model { s.model = model }
            return s
        }
        guard let id = ProviderID(rawValue: provider.lowercased()) else {
            print("неизвестный провайдер «\(provider)»; есть: \(ProviderID.allCases.map(\.rawValue).joined(separator: ", "))")
            return nil
        }
        let p = ProviderCatalog.preset(id)
        return ModelSlot(providerID: id, model: model ?? p.fastModel, baseURL: p.baseURL)
    }

    /// Scripted model: the first tool call is written 0 ms in, the stream ends 600 ms later. The first step must start long before that.
    static func stubCheck(catalog: AppCatalog, lib: CommandLibrary) async -> String {
        let stub = StubProvider(turns: [.init(
            events: [
                .toolCall(ToolCall(id: "a", name: "open_app", input: .object(["app": .string("Calculator")]))),
                .toolCall(ToolCall(id: "b", name: "reply", input: .object(["text": .string("Открываю")]))),
                .finished(.toolUse, ModelUsage()),
            ],
            delaysMs: [0, 300, 300])])
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: catalog, tables: lib.tables)
        var o = RunOptions(); o.dryRun = true
        await engine.configure(options: o)
        let agent = ModelAgent(provider: stub, engine: engine, catalog: catalog, library: lib, speed: .fast)
        let outcome = await agent.run(text: "проверка стрима")
        let first = outcome.trace.offsetMs(for: .planSelected)
        let end = outcome.trace.offsetMs(for: .modelResponse)
        var s = "## Стрим → движок на заглушке (ключ не нужен)\n\n"
        s += "Первый шаг запланирован через \(first.map { String(format: "%.0f", $0) } ?? "—") мс, поток модели закончился через \(end.map { String(format: "%.0f", $0) } ?? "—") мс. "
        s += "Вызовов модели в Trace: \(outcome.trace.modelCalls). Статус: \(outcome.trace.status.rawValue). Шаги: \((outcome.plan?.steps ?? []).map(toolKind).joined(separator: ", ")).\n"
        return s
    }
}
