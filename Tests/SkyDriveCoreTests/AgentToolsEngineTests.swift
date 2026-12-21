import Foundation
import Testing
@testable import SkyDriveCore

// Agent tools 2.0 through the real mapper, agent and engine (hands are mocks; nothing real is touched).

/// A stub that asks for a sliced prompt, like Groq or a local server.
private final class SlicingStub: ModelProvider, @unchecked Sendable {
    let inner: StubProvider
    init(_ inner: StubProvider) { self.inner = inner }
    var name: String { inner.name }
    var modelID: String { inner.modelID }
    func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> { inner.stream(request) }
    func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async {}
    var capabilities: ProviderCapabilities { var c = ProviderCapabilities(); c.slicesPrompt = true; return c }
}

private func call(_ id: String, _ name: String, _ json: String) -> ModelEvent {
    .toolCall(ToolCall(id: id, name: name, input: JSONValue.parse(json)!))
}

private func mapper() -> ToolMapper {
    let app = AppEntry(bundleID: "ru.keepcoder.Telegram", englishName: "Telegram", localizedName: "Telegram", aliases: ["Telegram", "Телеграм"],
                       appURL: URL(fileURLWithPath: "/Applications/Telegram.app"), urlSchemes: [], hasScriptingDictionary: false)
    return ToolMapper(catalog: AppCatalog(entries: [app]), library: CommandLibrary(commands: [], tables: .empty, knownOps: nil),
                      inputText: "x", memory: ConversationMemory())
}

@Suite("Agent tools 2.0")
struct AgentToolsEngineTests {
    private func agent(_ turns: [StubProvider.Turn], elements: [SnapshotElement]) async -> (ModelAgent, StubProvider, MockSnapshotEngine) {
        let mock = MockSnapshotEngine(elements: elements)
        let engine = ExecutionEngine(axHand: AccessibilityHand(snapshotEngine: mock), traceRecorder: TraceRecorder(logFileURL: nil),
                                     registry: OpRegistry(handlers: []))
        // A fixed front app: the shield and consent binding never ask the real one (no Accessibility calls in tests).
        await engine.setFrontAppResolver { FrontApp(pid: 1, bundleID: "test.front", name: "Окно") }
        let stub = StubProvider(turns: turns)
        let agent = ModelAgent(provider: stub, engine: engine, catalog: AppCatalog(entries: []),
                               library: CommandLibrary(commands: [], tables: .empty, knownOps: nil), speed: .fast)
        return (agent, stub, mock)
    }

    @Test("click_element with one clear match presses it with no second model turn")
    func clickOneTurn() async {
        let (a, stub, mock) = await agent([.init(events: [call("c", "click_element", #"{"query":"Поиск","role":"button"}"#), .finished(.toolUse, ModelUsage())])],
                                    elements: [SnapshotElement(ref: 1, axRole: "AXTextField", russianRole: "поле", title: "Поиск"),
                                               SnapshotElement(ref: 2, axRole: "AXButton", russianRole: "кнопка", title: "Поиск")])
        let out = await a.run(text: "нажми поиск")
        #expect(out.trace.status == .succeeded)
        #expect(mock.clickedRefs == [2])
        // The click is not followed by a reply, so the model is asked once more what is next (the stub has nothing more:
        // that ask fails quietly and the click stands).
        #expect(stub.requests.count == 2)
    }

    @Test("several equal matches go back to the model as refs, and its click lands on the one it chose")
    func clickAmbiguous() async throws {
        let (a, stub, mock) = await agent([
            .init(events: [call("c", "click_element", #"{"query":"Подробнее"}"#), .finished(.toolUse, ModelUsage())]),
            .init(events: [call("k", "click", #"{"ref":"@9"}"#), .finished(.toolUse, ModelUsage())]),
        ], elements: [SnapshotElement(ref: 4, axRole: "AXButton", russianRole: "кнопка", title: "Подробнее"),
                      SnapshotElement(ref: 9, axRole: "AXButton", russianRole: "кнопка", title: "Подробнее")])
        _ = await a.run(text: "нажми подробнее у второго")
        #expect(stub.requests.count == 3)          // the list, the chosen click, then «what next?»
        let answer = try #require(stub.requests[1].messages.last)
        let text = answer.blocks.compactMap { b -> String? in if case .toolResult(_, let c, _) = b { return c } else { return nil } }.joined()
        #expect(text.contains("ambiguous") && text.contains("@4") && text.contains("@9") && text.contains("tool_data"))
        #expect(mock.clickedRefs == [9])
    }

    @Test("a slicing provider gets the commands that fit the phrase, the others the stable prefix")
    func slicedPrompt() {
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil))
        let plain = ModelAgent(provider: StubProvider(turns: []), engine: engine, catalog: AppCatalog(entries: []), library: lib, speed: .fast)
        let sliced = ModelAgent(provider: SlicingStub(StubProvider(turns: [])), engine: engine, catalog: AppCatalog(entries: []), library: lib, speed: .fast)
        let full = plain.systemPrompt(for: "громкость 30")
        let small = sliced.systemPrompt(for: "громкость 30")
        #expect(full == plain.systemPrompt(for: "совсем другое"))          // the cached prefix never depends on the words
        func commandLines(_ s: String) -> Int {
            (s.components(separatedBy: "Library commands (id — title; slots):").last ?? "").split(separator: "\n").count
        }
        #expect(small.count < full.count && commandLines(full) > 100)
        #expect(commandLines(small) <= 15 && commandLines(small) >= 1)
        #expect(small.contains("vol.set") && small.contains("You are SkyDrive"))
    }

    @Test("browser_control, focus_and_paste, selected_context and the readers map to their ops")
    func mapping() {
        let m = mapper()
        func steps(_ name: String, _ json: String) -> [PlanStep] {
            m.map(ToolCall(id: "t", name: name, input: JSONValue.parse(json)!)).steps
        }
        func op(_ s: PlanStep?) -> OpCall? { if case .op(let c)? = s?.action { return c } else { return nil } }
        #expect(op(steps("browser_control", #"{"action":"close","query":"ютуб"}"#).first) == OpCall("br.tabs.close", ["scope": "match", "title": "ютуб"]))
        #expect(op(steps("browser_control", #"{"action":"close"}"#).first)?.name == "br.tab.close")
        #expect(op(steps("browser_control", #"{"action":"read","browser":"Safari"}"#).first) == OpCall("br.page.read", ["browser": "Safari"]))
        #expect(op(steps("browser_control", #"{"action":"new","query":"example.com"}"#).first)?.args["url"] == "https://example.com")
        #expect(m.map(ToolCall(id: "t", name: "browser_control", input: JSONValue.parse(#"{"action":"new","query":"javascript:alert(1)"}"#)!)).error != nil)
        #expect(op(steps("selected_context", #"{"action":"read"}"#).first)?.name == "sel.read")
        #expect(op(steps("selected_context", #"{"action":"replace","text":"Привет!"}"#).first) == OpCall("sel.replace", ["text": "Привет!"]))
        #expect(op(steps("spotlight_search", #"{"query":"договор","kind":"pdf","recent_days":7}"#).first) ==
            OpCall("fs.spotlight", ["query": "договор", "kind": "pdf", "recent_days": "7"]))
        #expect(op(steps("screen_ocr", "{}").first)?.name == "screen.ocr")
        #expect(op(steps("system_context", "{}").first)?.name == "sys.context")

        let fp = steps("focus_and_paste", #"{"app":"Телеграм","field":"Сообщение","text":"привет","submit":true}"#)
        #expect(fp.count == 3)
        if case .openApp(let app)? = fp.first?.action { #expect(app.bundleID == "ru.keepcoder.Telegram") } else { Issue.record("no open_app") }
        #expect(op(fp[1]) == OpCall("ax.click_find", ["query": "Сообщение", "role": "field", "focus": "1", "wait": "1"]))
        #expect(op(fp[2]) == OpCall("text.paste", ["text": "привет", "submit": "1"]))
        #expect(fp[1].dependsOn == [fp[0].id] && fp[2].dependsOn == [fp[1].id] && fp[2].id == "t")

        let ce = steps("click_element", #"{"query":"Отправить","app":"Telegram"}"#)
        #expect(ce.count == 2 && op(ce[1])?.args["wait"] == "1" && ce[1].dependsOn == [ce[0].id])
        #expect(ModelTools.needsResult(ToolCall(id: "x", name: "browser_control", input: JSONValue.parse(#"{"action":"list"}"#)!)))
        #expect(!ModelTools.needsResult(ToolCall(id: "x", name: "browser_control", input: JSONValue.parse(#"{"action":"close"}"#)!)))
        #expect(!ModelTools.needsResult(ToolCall(id: "x", name: "click_element", input: JSONValue.parse(#"{"query":"x"}"#)!)))
    }

    @Test("no tool schema carries additionalProperties, and run_command.args is an array of pairs")
    func schemas() throws {
        let text = String(decoding: try JSONEncoder().encode(ModelTools.all.map(\.schema)), as: UTF8.self)
        #expect(!text.contains("additionalProperties"))
        let run = try #require(ModelTools.all.first { $0.name == "run_command" })
        #expect(run.schema.object?["properties"]?.object?["args"]?.object?["type"] == .string("array"))
    }

    @Test("Safari tabs are parsed and closed by window and index, each close checked against the page")
    func safari() {
        let us = String(UnicodeScalar(31)), rs = String(UnicodeScalar(30))
        let raw = ["1", "77", "1", "1", "0", "Почта", "https://mail.example/"].joined(separator: us) + rs
            + ["1", "77", "2", "2", "1", "Новая вкладка", ""].joined(separator: us) + rs
        let tabs = SafariBackend.parse(raw)
        #expect(tabs.count == 2 && tabs[1].active && tabs[1].url.isEmpty && tabs[0].windowID == "77")
        let src = SafariBackend.closeSource(bundleID: "com.apple.Safari", tabs: tabs)
        let first = src.range(of: "tab 2 of window id 77"), second = src.range(of: "tab 1 of window id 77")
        #expect(first != nil && second != nil && first!.lowerBound < second!.lowerBound)
        #expect(src.contains(#"((URL of t) as text) is "https://mail.example/""#) && src.contains(#"((name of t) as text) is "Новая вкладка""#))
        #expect(SafariBackend.handles("com.apple.Safari") && !SafariBackend.handles("com.google.Chrome"))
    }

    @Test("page text is squeezed and cut for the model")
    func condense() {
        let raw = "  Заголовок  \n\n\n  текст   с   пробелами\t\tи табами \n" + String(repeating: "я", count: 100)
        #expect(ChromiumOps.condense(raw, limit: 1000) == "Заголовок\nтекст с пробелами и табами\n" + String(repeating: "я", count: 100))
        #expect(ChromiumOps.condense(raw, limit: 10).count == 11)
    }
}
