import Foundation
import SkyDriveCore

/// `SkyDriveBench phase5 [--tests FILE] [--speed fast|accurate|both] [--limit N] [--label X] [--out-dir D]`
/// With a key (Keychain or ANTHROPIC_API_KEY / OPENAI_API_KEY) it sends the lines the algorithm does not know to the model in dry-run mode
/// (the plan is built and checked, nothing is executed). Without one it says so and only checks the stream → engine path on a stub.
enum Phase5Bench {
    struct Row {
        var phrase: String
        var expected: [String]
        var routedByAlgorithm: String?
        var tools: [String] = []
        var firstStepMs: Double?
        var totalMs: Double?
        var modelCalls = 0
        var ok = false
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
        let key = settings.apiKey()
        let live = key != nil || settings.keyIsOptional

        var md = "# Фаза 5 — прогон «\(label)»\n\n\(ISO8601DateFormatter().string(from: Date())) · библиотека: \(lib.commands.count) команд · строк в списке: \(tests.count)\n\n"

        // The algorithm first: how many of the "unknown" lines does it take after all?
        var byAlgorithm = 0
        for (phrase, _) in tests where router.route(phrase) != nil { byAlgorithm += 1 }
        md += "Алгоритм сам берёт \(byAlgorithm) из \(tests.count) строк списка; остальные \(tests.count - byAlgorithm) уходят в модель.\n\n"

        // Stub: stream → engine, no key needed.
        md += await stubCheck(catalog: catalog, lib: lib)

        if !live {
            md += "\n## Живой путь\n\n**Не запускался: нет ключа.** Ни Keychain (`com.skydrive.app.provider-keys`), ни `ANTHROPIC_API_KEY` / `OPENAI_API_KEY` не заданы.\n"
            md += "Что нужно для запуска: ключ в Настройках приложения (или переменная окружения), затем `SkyDriveBench phase5 --speed both`. Результаты Fast и Accurate на одних и тех же строках будут записаны сюда.\n"
            print(md)
            try? md.write(to: outDir.appendingPathComponent("phase5_\(label).md"), atomically: true, encoding: .utf8)
            return
        }

        let provider: any ModelProvider = settings.kind == .anthropic
            ? AnthropicProvider(apiKey: key ?? "", model: settings.model, baseURL: settings.baseURL)
            : OpenAICompatibleProvider(apiKey: key, model: settings.model, baseURL: settings.baseURL)
        md += "\n## Живой путь: \(provider.name) · \(provider.modelID)\n\n"
        for speed in speeds {
            var rows: [Row] = []
            for (phrase, expected) in tests {
                var row = Row(phrase: phrase, expected: expected)
                if let plan = router.route(phrase) { row.routedByAlgorithm = plan.commandID ?? plan.routeName; row.ok = true; rows.append(row); continue }
                let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: catalog, tables: lib.tables)
                var o = RunOptions(); o.dryRun = true
                await engine.configure(options: o)
                let agent = ModelAgent(provider: provider, engine: engine, catalog: catalog, library: lib, speed: speed)
                agent.maxTurns = 2
                let outcome = await agent.run(text: phrase)
                row.modelCalls = outcome.trace.modelCalls
                row.firstStepMs = outcome.trace.offsetMs(for: .planSelected)
                row.totalMs = outcome.trace.offsetMs(for: .completed)
                row.tools = (outcome.plan?.steps ?? []).map(toolKind)
                if outcome.trace.status == .failed { row.error = outcome.trace.errorMessage }
                row.ok = judge(expected: expected, got: row.tools) && row.error == nil
                rows.append(row)
                print("\(row.ok ? "✓" : "✗") [\(speed.rawValue)] «\(phrase)» → \(row.tools.joined(separator: "+")) \(row.firstStepMs.map { String(format: "%.0f мс", $0) } ?? "—")")
            }
            let viaModel = rows.filter { $0.routedByAlgorithm == nil }
            let ok = viaModel.filter(\.ok).count
            let first = viaModel.compactMap(\.firstStepMs).sorted()
            md += "### \(speed == .fast ? "Быстро" : "Точно")\n\nЧерез модель \(viaModel.count) строк, верно \(ok) (\(viaModel.isEmpty ? 0 : ok * 100 / viaModel.count)%). До первого шага: медиана \(first.isEmpty ? "—" : String(format: "%.0f", first[first.count / 2])) мс, худшее \(first.last.map { String(format: "%.0f", $0) } ?? "—") мс. Вызовов модели на строку: \(viaModel.isEmpty ? 0 : Double(viaModel.map(\.modelCalls).reduce(0, +)) / Double(viaModel.count)).\n\n"
            md += "| фраза | ждали | получили | до первого шага, мс | итог |\n|---|---|---|---|---|\n"
            for r in viaModel { md += "| \(r.phrase) | \(r.expected.joined(separator: "+")) | \(r.tools.joined(separator: "+")) | \(r.firstStepMs.map { String(format: "%.0f", $0) } ?? "—") | \(r.ok ? "✓" : "✗\(r.error.map { " " + Secrets.redact($0) } ?? "")") |\n" }
            md += "\n"
        }
        print(md)
        try? md.write(to: outDir.appendingPathComponent("phase5_\(label).md"), atomically: true, encoding: .utf8)
    }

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
            default: return "run_command"
            }
        default: return "other"
        }
    }

    /// Each expected tool kind must appear among the produced steps; order and extras do not matter.
    static func judge(expected: [String], got: [String]) -> Bool {
        var pool = got
        for e in expected {
            let kind = String(e.split(separator: ":").first ?? "")
            guard let i = pool.firstIndex(of: kind) else { return false }
            pool.remove(at: i)
        }
        return true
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
