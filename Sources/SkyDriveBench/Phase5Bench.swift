import Foundation
import SkyDriveCore

/// Offline by default. --live is a capped, opt-in plan-only comparison.
/// See docs/ASTRA_VERIFICATION_RU.md for the test key, limits and score definitions.
enum Phase5Bench {
    struct Row {
        let id: String
        let expected: String
        let route: String
        let tools: String
        let score: Score
        let status: String
        var calls = 0
        var attempts = 0
        var retries = 0
        var switches = 0
        var planMs: Double?
        var endMs: Double?

        init(_ sample: Sample, local: ExecutionPlan?, trace: CommandTrace? = nil, model: ExecutionPlan? = nil) {
            let plan = trace == nil ? local : model
            id = sample.id
            expected = sample.expected.joined(separator: "+")
            route = local?.commandID ?? (local == nil ? "-" : "local")
            tools = (plan?.steps ?? []).map(toolKind).joined(separator: "+")
            score = Score(sample, plan, valid: trace == nil || trace?.status == .succeeded)
            status = trace?.status.rawValue ?? (local == nil ? "miss" : "routed")
            calls = trace?.modelCalls ?? 0
            planMs = trace?.offsetMs(for: .planSelected)
            endMs = trace?.offsetMs(for: .completed)
        }

        static let header = "mode\tid\texpected\tlocal_id\ttools\tstatus\tlegacy_strict\tlegacy_soft\ttool\targs\tpolicy\taudited\toutcome\tmodel_calls\tattempts\tretries\tswitches\tplan_ms\tend_ms\n"
        func tsv(_ mode: String) -> String {
            func flag(_ b: Bool) -> String { b ? "1" : "0" }
            func ms(_ t: Double?) -> String { t.map { String(format: "%.2f", $0) } ?? "-" }
            let cols = [mode, id, expected, route, tools, status,
                        flag(score.historical), flag(score.soft), flag(score.tool), score.arguments.map(flag) ?? "-",
                        score.policy, flag(score.audited), "unmeasured", String(calls), String(attempts),
                        String(retries), String(switches), ms(planMs), ms(endMs)]
            return cols.joined(separator: "\t") + "\n"
        }
    }

    static func run(args: [String]) async {
        do {
            let options = try Options(args)
            defer { options.live?.session.invalidateAndCancel() }
            try await audit(options)
        } catch {
            let message = (error as? Invalid)?.message ?? "Проверьте входные файлы, таблицу аргументов и путь отчёта."
            FileHandle.standardError.write(Data("Phase5. \(message)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    static func audit(_ options: Options) async throws {
        let catalog = try Phase5Fixture.catalog()
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        guard !lib.commands.isEmpty else { throw Invalid("Библиотека команд пуста.") }
        try FileManager.default.createDirectory(at: options.output.deletingLastPathComponent(), withIntermediateDirectories: true)
        var report = "# Phase5 · только планы\n\n"
        report += "Синтетических приложений \(catalog.entries.count), команд \(lib.commands.count). Действия не выполнялись. Фактический результат не измерен.\n\n"
        report += try await stubCheck(catalog: catalog, lib: lib)
        var data = Row.header
        func record(_ mode: String, _ rows: [Row]) {
            data += rows.map { $0.tsv(mode) }.joined()
            report += "\n## \(mode)\n\n"
            report += summary("Исходные", rows.filter { $0.id != "H" })
            if rows.contains(where: { $0.id == "H" }) {
                report += summary("Отдельный H", rows.filter { $0.id == "H" })
                report += summary("Сумма", rows)
            }
            if mode.hasPrefix("router") {
                let misses = rows.filter { $0.route != "-" && !$0.score.audited }.map(\.id)
                if !misses.isEmpty { report += "Локальные планы без полного зачёта — \(misses.joined(separator: ", ")).\n" }
            } else if mode.hasPrefix("bypass") {
                report += summary("Путь без локального совпадения", rows.filter { $0.route == "-" })
            }
        }

        let samples = options.samples
        let router = CommandRouter(catalog: catalog, library: lib)
        record("router_all", samples.map { Row($0, local: router.route($0.phrase)) })
        router.policy.simpleOnly = true
        let local = samples.map { router.route($0.phrase) }
        record("router_simple", zip(samples, local).map { Row($0, local: $1) })
        if let live = options.live {
            let mode = options.bypass ? "bypass" : "normal"
            report += "\n\(live.description) · максимум \(options.maxTurns) ходов на строку.\n"
            for speed in options.speeds {
                var rows = [Row]()
                for (sample, plan) in zip(samples, local) {
                    try Task.checkCancellation()
                    if !options.bypass, plan != nil {
                        rows.append(Row(sample, local: plan))
                        continue
                    }
                    guard !live.budget.exhausted else { break }
                    let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: catalog, tables: lib.tables)
                    var run = RunOptions()
                    run.dryRun = true
                    await engine.configure(options: run)
                    let agent = ModelAgent(provider: live.provider, engine: engine, catalog: catalog, library: lib, speed: speed)
                    agent.maxTurns = options.maxTurns
                    let before = live.budget.counts
                    let switches = live.switches.withLock { $0 }
                    let result = await agent.run(text: sample.phrase)
                    var row = Row(sample, local: plan, trace: result.trace, model: result.plan)
                    let after = live.budget.counts
                    row.attempts = after.attempts - before.attempts
                    row.retries = after.retries - before.retries
                    row.switches = live.switches.withLock { $0 } - switches
                    rows.append(row)
                }
                record("\(mode)_\(speed.rawValue)", rows)
                if rows.count < samples.count {
                    report += "Лимит исчерпан, прогон неполный. Осталось строк — \(samples.count - rows.count).\n"
                    break
                }
            }
            let c = live.budget.counts
            report += "\nПопыток HTTP \(c.attempts), повторов \(c.retries), прогревов \(c.warmups), резерв \(c.reservedCents) центов.\n"
        } else {
            report += "\nСеть выключена. Fast и Accurate не измерены.\n"
        }
        try data.write(to: options.output.appendingPathExtension("tsv"), atomically: true, encoding: .utf8)
        try report.write(to: options.output.appendingPathExtension("md"), atomically: true, encoding: .utf8)
        print(report)
    }

    static func summary(_ title: String, _ rows: [Row]) -> String {
        guard !rows.isEmpty else { return "" }
        func count(_ include: (Row) -> Bool) -> Int { rows.filter(include).count }
        let n = rows.count
        let hits = count { $0.route != "-" }
        var text = "\(title) · n=\(n), локальных совпадений \(hits), историческая строгая \(count { $0.score.historical }), мягкая \(count { $0.score.soft }). "
        text += "Инструменты \(count { $0.score.tool }), аргументы \(count { $0.score.arguments == true }), после всех проверок \(count { $0.score.audited })/\(n).\n\n"
        let model = rows.filter { !["routed", "miss"].contains($0.status) }
        guard !model.isEmpty else { return text }
        func latency(_ values: [Double]) -> String {
            let v = values.sorted()
            guard !v.isEmpty else { return "нет замера" }
            func p(_ q: Double) -> Int { Int(v[Int(ceil(q * Double(v.count))) - 1].rounded()) }
            return "p50/p95 \(p(0.5))/\(p(0.95)) мс (n=\(v.count))"
        }
        let strict = model.filter { $0.score.historical }.count
        let audited = model.filter { $0.score.audited }.count
        let percentage = String(format: "%.1f", 100 * Double(strict) / Double(model.count))
        text += "Через модель \(model.count), историческая строгая \(strict) (\(percentage)%), мягкая \(model.filter { $0.score.soft }.count), полный зачёт \(audited). "
        text += "Ошибок или отмен \(model.filter { $0.status != TraceStatus.succeeded.rawValue }.count). "
        text += "Вызовов \(model.map(\.calls).reduce(0, +)), попыток \(model.map(\.attempts).reduce(0, +)), переключений \(model.map(\.switches).reduce(0, +)). "
        text += "До первого шага плана \(latency(model.compactMap(\.planMs))), до конца прогона \(latency(model.compactMap(\.endMs))).\n\n"
        return text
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

    /// Historical strict only. Each expected tool kind must be met by a different step.
    /// Order, command identity, arguments and extras did not affect this score.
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

    /// Scripted model: the first tool call is written 0 ms in, the stream ends 600 ms later. The first step must start long before that.
    static func stubCheck(catalog: AppCatalog, lib: CommandLibrary) async throws -> String {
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
        guard outcome.trace.status == .succeeded, outcome.trace.modelCalls == 1,
              let first, let end, first < end, let plan = outcome.plan, plan.source == .model,
              plan.steps.map(toolKind) == ["open_app", "reply"],
              signature(plan.steps[0]) == "app com.apple.calculator" else {
            throw Invalid("Поток на заглушке не дал ожидаемого плана.")
        }
        try checkScoring(plan)
        return "Заглушка · 1 вызов, план через \(Int(first)) мс, поток завершён через \(Int(end)) мс. Проверки оценивания пройдены.\n"
    }
}
