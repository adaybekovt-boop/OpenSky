import ApplicationServices
import Foundation
import Testing
@testable import SkyDriveCore

private func tempURL(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-test-\(UUID().uuidString)").appendingPathComponent(name)
}

private func testCatalog() -> AppCatalog {
    func e(_ id: String, _ en: String, _ ru: String, _ aliases: [String]) -> AppEntry {
        AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: aliases, appURL: URL(fileURLWithPath: "/Applications/\(en).app"), urlSchemes: [], hasScriptingDictionary: false)
    }
    return AppCatalog(entries: [e("com.apple.Notes", "Notes", "Заметки", ["Notes", "Заметки"])])
}

private func testLibrary() -> CommandLibrary {
    CommandLibrary(commands: [
        CommandDef(id: "t.a", category: "test", title: "A", phrases: ["тест а"], steps: [StepDef(op: "test.slow", args: ["name": "a"])]),
        CommandDef(id: "t.b", category: "test", title: "B", phrases: ["тест б"], steps: [StepDef(op: "test.slow", args: ["name": "b"])]),
    ], tables: .empty, knownOps: nil)
}

@Suite("Phase 7: confirmation, step log, plan memory, fallback")
struct SafetyTests {
    // MARK: yes / no

    @Test("«да» and «нет» are told from commands")
    func yesNo() {
        #expect(YesNo.parse("да") == true)
        #expect(YesNo.parse("Да, отправляй!") == true)
        #expect(YesNo.parse("давай") == true)
        #expect(YesNo.parse("нет") == false)
        #expect(YesNo.parse("не надо") == false)
        #expect(YesNo.parse("да нет, отмена") == false)      // any «нет» wins
        #expect(YesNo.parse("cancel") == false)
        #expect(YesNo.parse("открой заметки") == nil)
        #expect(YesNo.parse("да я думаю что надо") == nil)  // too long to be an answer
        #expect(YesNo.parse("") == nil)
    }

    @Test("the broker takes a spoken answer, times out as «нет», and lets other phrases through")
    func broker() async throws {
        let req = ConfirmationRequest(action: "Отправить сообщение: «привет»", recipient: "Маша")

        let b1 = ConfirmationBroker(timeout: 5)
        let a1 = Task { await b1.confirm(req) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(b1.pending == req)
        #expect(b1.handleSpoken("да, отправляй") == true)
        #expect(await a1.value == true)
        #expect(b1.pending == nil)

        let b2 = ConfirmationBroker(timeout: 5)
        let a2 = Task { await b2.confirm(req) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(b2.handleSpoken("нет") == true)
        #expect(await a2.value == false)

        // Another command while a question is open: the question is «нет», the phrase is not consumed.
        let b3 = ConfirmationBroker(timeout: 5)
        let a3 = Task { await b3.confirm(req) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(b3.handleSpoken("открой заметки") == false)
        #expect(await a3.value == false)

        // Silence is «нет».
        let b4 = ConfirmationBroker(timeout: 0.15)
        #expect(await b4.confirm(req) == false)
        #expect(b4.lastAnswer == .timeout)

        // A stop answers it too.
        let b5 = ConfirmationBroker(timeout: 5)
        let a5 = Task { await b5.confirm(req) }
        try await Task.sleep(for: .milliseconds(60))
        b5.cancel()
        #expect(await a5.value == false)
        #expect(b5.lastAnswer == .cancelled)
    }

    @Test("questions are asked one at a time, in order")
    func brokerSerial() async throws {
        let b = ConfirmationBroker(timeout: 5)
        let first = Task { await b.confirm(ConfirmationRequest(action: "A")) }
        try await Task.sleep(for: .milliseconds(40))
        let second = Task { await b.confirm(ConfirmationRequest(action: "B")) }
        try await Task.sleep(for: .milliseconds(60))
        #expect(b.pending?.action == "A")
        #expect(b.answer(yes: true))
        #expect(await first.value == true)
        try await Task.sleep(for: .milliseconds(60))
        #expect(b.pending?.action == "B")
        #expect(b.answer(yes: false))
        #expect(await second.value == false)
    }

    // MARK: step log

    @Test("the step log keeps what ran, never what was typed or sent, never keys")
    func stepLogSanitizes() async throws {
        let args = StepRecord.sanitized([
            "text": "очень личное сообщение", "body": "тело письма",
            "url": "https://example.com/a", "token": "sk-ant-api03-ABCDEFGHIJKLMNOPQRSTUVWX",
        ])
        #expect(args["text"] == "‹22 симв.›" && args["body"] == "‹11 симв.›")
        #expect(args["url"] == "https://example.com/a")
        #expect(!(args["token"] ?? "").contains("ABCDEFGH"))

        let url = tempURL("steps.jsonl")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = StepLog(url: url)
        await log.record(StepRecord(session: "s", phrase: "открой заметки", route: "app.open", tier: 1, step: "Открыть", op: "app.open",
                                    args: args, risk: "reversible", result: "ok", summary: "ok", ms: 3.5))
        let back = await log.recent(5)
        #expect(back.count == 1 && back[0].op == "app.open" && back[0].risk == "reversible")
        let raw = try String(contentsOf: url, encoding: .utf8)
        #expect(!raw.contains("личное") && !raw.contains("ABCDEFGH"))
        await log.close()
    }

    @Test("the step log rotates instead of growing")
    func stepLogRotates() async throws {
        let url = tempURL("steps.jsonl")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = StepLog(url: url, maxBytes: 3000)
        for i in 0..<40 {
            await log.record(StepRecord(session: "s", phrase: "фраза \(i)", route: "r", tier: 1, step: "шаг", op: "app.open", args: [:], risk: "reversible", result: "ok", summary: "ok", ms: 1))
        }
        await log.close()
        let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
        #expect(size <= 3000)
        #expect(FileManager.default.fileExists(atPath: url.deletingPathExtension().appendingPathExtension("1.jsonl").path))
    }

    @Test("the engine writes every step, the declined ones too, with its risk class")
    func engineLogsSteps() async throws {
        let url = tempURL("steps.jsonl")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let log = StepLog(url: url)
        let handler = CountingHandler(ops: ["keys.press"], delayMs: 0)
        let no = ScriptedConfirmation(answer: false)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: testCatalog(), registry: OpRegistry(handlers: [handler]), confirmation: no, stepLog: log)
        // cmd+q asks first; the answer is «нет», so nothing is pressed.
        let plan = ExecutionPlan(inputText: "выйди", routeName: "t", confidence: 1, steps: [
            PlanStep(id: "s1", action: .op(OpCall("keys.press", ["combo": "cmd+q"])), dependsOn: [], description: "Выйти из приложения"),
        ])
        let outcome = await engine.execute(plan: plan)
        #expect(handler.count == 0)
        #expect(outcome.trace.status != .succeeded)
        let rows = await log.recent(10)
        #expect(rows.contains { $0.op == "confirm" && $0.result == "no" })
        #expect(rows.contains { $0.op == "keys.press" && ($0.result == "declined" || $0.result == "needs_yes" || $0.result == "failed") })
        await log.close()
    }

    // MARK: plan memory

    @Test("one phrase, however it is dressed")
    func memoryKey() {
        #expect(PlanMemory.key(for: "Открой, пожалуйста, Заметки!") == PlanMemory.key(for: "открой заметки"))
        #expect(PlanMemory.key(for: "сделай  А и Б") == "сделай а и б")
    }

    @Test("a plan the model made is stored, comes back as a memory plan, and what depends on the screen is not stored")
    func memoryRoundTrip() throws {
        let notes = try #require(testCatalog().app(bundleID: "com.apple.Notes"))
        let plan = ExecutionPlan(inputText: "x y", routeName: "model", confidence: 0.9, steps: [
            PlanStep(id: "a1", action: .openApp(notes), dependsOn: [], description: "Открыть Заметки"),
            PlanStep(id: "a2", action: .op(OpCall("keys.press", ["combo": "cmd+n"])), dependsOn: ["a1"], description: "Новая заметка"),
            PlanStep(id: "a3", action: .op(OpCall("reply", ["text": "Готово"])), dependsOn: ["a2"], description: "Ответ"),
        ], source: .model)
        let stored = try #require(PlanMemory.encode(plan))
        #expect(stored.steps.count == 2)                                 // the reply is not kept
        #expect(stored.steps[1].deps == ["m0"])
        let back = try #require(PlanMemory.decode(stored, text: "x y", catalog: testCatalog()))
        #expect(back.source == .memory && back.steps.count == 2 && back.steps[1].dependsOn == ["m0"])

        for banned in ["ax.click_ref", "keys.click_at", "agent.ask", "screen.capture", "ax.snapshot"] {
            let p = ExecutionPlan(inputText: "x y", routeName: "model", confidence: 1, steps: [
                PlanStep(id: "z", action: .op(OpCall(banned, [:])), dependsOn: [], description: "z")], source: .model)
            #expect(PlanMemory.encode(p) == nil, "\(banned)")
        }
        let snap = ExecutionPlan(inputText: "x y", routeName: "model", confidence: 1, steps: [
            PlanStep(id: "z", action: .captureWindowSnapshot(maxElements: 50), dependsOn: [], description: "z")], source: .model)
        #expect(PlanMemory.encode(snap) == nil)

        // An app that is gone: the plan is not run.
        let gone = AppCatalog(entries: [])
        #expect(PlanMemory.decode(stored, text: "x y", catalog: gone) == nil)
    }

    @Test("a typed phrase the speaker cancelled never reaches the model or memory")
    func abortedStaysLocal() async {
        let handler = CountingHandler(ops: ["test.slow"], delayMs: 0)
        let runtime = SkyDriveRuntime(catalog: testCatalog(), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                                      library: testLibrary(), registry: OpRegistry(handlers: [handler]))
        let stub = StubProvider(turns: [.init(events: [
            .toolCall(ToolCall(id: "a", name: "run_command", input: JSONValue.parse(#"{"id":"t.a"}"#)!)),
            .finished(.toolUse, ModelUsage())])])
        runtime.useModel(provider: stub, speed: .fast)
        let out = await runtime.run(command: "открой калькулятор… нет, отмена")
        #expect(out.trace.status == .cancelled)
        #expect(out.trace.modelCalls == 0 && stub.requests.isEmpty)
        #expect(handler.count == 0 && out.plan == nil)
    }

    @Test("the second time, the same phrase runs without a model call")
    func memorySecondRunNoModel() async throws {
        let dbURL = tempURL("memory.sqlite")
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        let store = try SQLiteStore(path: dbURL.path)
        let handler = CountingHandler(ops: ["test.slow"], delayMs: 0)
        let runtime = SkyDriveRuntime(catalog: testCatalog(), store: store, traceRecorder: TraceRecorder(logFileURL: nil),
                                      library: testLibrary(), registry: OpRegistry(handlers: [handler]))
        let stub = StubProvider(turns: [.init(events: [
            .toolCall(ToolCall(id: "a", name: "run_command", input: JSONValue.parse(#"{"id":"t.a"}"#)!)),
            .toolCall(ToolCall(id: "b", name: "run_command", input: JSONValue.parse(#"{"id":"t.b"}"#)!)),
            .toolCall(ToolCall(id: "r", name: "reply", input: JSONValue.parse(#"{"text":"Готово"}"#)!)),
            .finished(.toolUse, ModelUsage())])])
        runtime.useModel(provider: stub, speed: .fast)

        let first = await runtime.run(command: "сделай мне две штуки сразу")
        #expect(first.trace.status == .succeeded, "\(first.trace.errorMessage ?? "")")
        #expect(first.trace.modelCalls == 1 && handler.count == 2)
        #expect(await runtime.memory?.count() == 1)

        let second = await runtime.run(command: "Сделай мне две штуки сразу!")
        #expect(second.trace.status == .succeeded, "\(second.trace.errorMessage ?? "")")
        #expect(second.trace.modelCalls == 0)
        #expect(second.plan?.source == .memory)
        #expect(stub.requests.count == 1)                                // the provider was not asked again
        #expect(handler.count == 4)

        // Forgotten on request.
        await runtime.memory?.clear()
        #expect(await runtime.memory?.count() == 0)
    }

    @Test("a dry run is never remembered, and nothing runs")
    func dryRunNotRemembered() async throws {
        let dbURL = tempURL("memory.sqlite")
        try FileManager.default.createDirectory(at: dbURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dbURL.deletingLastPathComponent()) }
        let store = try SQLiteStore(path: dbURL.path)
        let handler = CountingHandler(ops: ["test.slow"], delayMs: 0)
        let runtime = SkyDriveRuntime(catalog: testCatalog(), store: store, traceRecorder: TraceRecorder(logFileURL: nil),
                                      library: testLibrary(), registry: OpRegistry(handlers: [handler]))
        runtime.useModel(provider: StubProvider(turns: [.init(events: [
            .toolCall(ToolCall(id: "a", name: "run_command", input: JSONValue.parse(#"{"id":"t.a"}"#)!)), .finished(.toolUse, ModelUsage())])]), speed: .fast)
        await runtime.setDryRun(true, persist: false)
        _ = await runtime.run(command: "сделай мне две штуки сразу")
        #expect(handler.count == 0)
        #expect(await runtime.memory?.count() == 0)
    }

    // MARK: tier 4 / 5

    @Test("a button that cannot be found by name falls back to its shortcut")
    func fallbackTable() {
        #expect(FallbackTable.shortcut(forLabel: "Закрыть") == "cmd+w")
        #expect(FallbackTable.shortcut(forLabel: "Новая вкладка") == "cmd+t")
        #expect(FallbackTable.shortcut(forLabel: "Отмена") == "escape")
        #expect(FallbackTable.shortcut(forLabel: "Удалить аккаунт") == nil)
    }

    @Test("without Accessibility the keys still go out and the answer says it could not check")
    func probeUnverifiable() async {
        guard !AXIsProcessTrusted() else { return }              // trusted host: nothing to assert here
        let ran = Counter()
        let effect = await AXEffectProbe.observe(pid: nil) { ran.bump() }
        #expect(effect == .unverifiable)
        #expect(ran.value == 1)
    }

    @Test("a missing permission is reported once and never prompts inside tests")
    func permissionCenterQuiet() async {
        #expect(PermissionCenter.promptsEnabled == false)
        let center = PermissionCenter()
        let sink = CollectingSink()
        let st = await center.ensure(.inputMonitoring, reason: "тест", events: sink)
        if st != .granted {
            #expect(sink.events.count == 1)
            _ = await center.ensure(.inputMonitoring, reason: "тест", events: sink)
            #expect(sink.events.count == 1)                       // cool-down: not asked again at once
        }
    }

    @Test("screenshot points map back to screen points, and the picture goes to both providers as an image block")
    func screenshotShapes() throws {
        let img = ScreenImage(jpegBase64: "QUJD", pixelWidth: 1280, pixelHeight: 800, displayFrame: CGRect(x: 0, y: 0, width: 1440, height: 900))
        let p = img.screenPoint(x: 640, y: 400)
        #expect(abs(p.x - 720) < 0.01 && abs(p.y - 450) < 0.01)

        let msg = ModelMessage(role: .user, blocks: [.toolResult(id: "t", content: "ok", isError: false), .image(mediaType: "image/jpeg", base64: "QUJD")])
        let a = AnthropicWire.body(ModelRequest(system: "S", tools: ModelTools.all, messages: [msg], speed: .fast), model: "claude-haiku-5-5", stream: true)
        guard case .array(let messages)? = a.object?["messages"], case .array(let blocks)? = messages.first?.object?["content"] else { Issue.record("no content"); return }
        let imageBlock = try #require(blocks.last?.object)
        #expect(imageBlock["type"]?.string == "image")
        #expect(imageBlock["source"]?.object?["type"]?.string == "base64" && imageBlock["source"]?.object?["media_type"]?.string == "image/jpeg")

        let o = OpenAIWire.body(ModelRequest(system: "S", tools: ModelTools.all, messages: [msg], speed: .fast), model: "m")
        guard case .array(let om)? = o.object?["messages"] else { Issue.record("no messages"); return }
        let last = try #require(om.last?.object)
        #expect(last["role"]?.string == "user")
        guard case .array(let parts)? = last["content"] else { Issue.record("no parts"); return }
        var url: String?
        for part in parts {
            if let u = part.object?["image_url"]?.object?["url"]?.string { url = u }
        }
        #expect(url == "data:image/jpeg;base64,QUJD")
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func bump() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

private final class CollectingSink: AgentEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var _events: [AgentEvent] = []
    var events: [AgentEvent] { lock.withLock { _events } }
    func emit(_ event: AgentEvent) { lock.withLock { _events.append(event) } }
}
