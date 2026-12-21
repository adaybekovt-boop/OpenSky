import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Conversation memory: the next request knows what was said and written")
struct ConversationMemoryTests {
    private func makeAgent(_ stub: StubProvider, _ handler: CountingHandler, confirm: ScriptedConfirmation = ScriptedConfirmation(answer: true)) -> (ModelAgent, ExecutionEngine) {
        let app = AppEntry(bundleID: "com.google.Gemini", englishName: "Gemini", localizedName: "Gemini", aliases: ["Gemini", "Джемини"],
                           appURL: URL(fileURLWithPath: "/Applications/Gemini.app"), urlSchemes: [], hasScriptingDictionary: false)
        let catalog = AppCatalog(entries: [app])
        let lib = CommandLibrary(commands: [], tables: .empty, knownOps: nil)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), catalog: catalog, tables: lib.tables, registry: OpRegistry(handlers: [handler]), confirmation: confirm)
        return (ModelAgent(provider: stub, engine: engine, catalog: catalog, library: lib), engine)
    }

    private func call(_ id: String, _ name: String, _ json: String) -> ModelEvent {
        .toolCall(ToolCall(id: id, name: name, input: JSONValue.parse(json)!))
    }

    @Test("a written prompt is kept, the next request sees it, paste_text inserts the exact text once")
    func promptThenPaste() async throws {
        let prompt = "Calm ambient song, soft piano and warm pads, 70 bpm, no vocals, gentle rain in the background."
        let stub = StubProvider(turns: [
            .init(events: [call("r1", "reply", #"{"text":"Готово, вот промпт.","artifact":"\#(prompt)"}"#), .finished(.endTurn, ModelUsage())]),
            .init(events: [call("p1", "paste_text", #"{"artifact":"A1","submit":true}"#), .finished(.endTurn, ModelUsage())]),
        ])
        let paste = CountingHandler(ops: ["text.paste"])
        let (agent, engine) = makeAgent(stub, paste)
        await engine.useFixtureFront("com.google.Gemini", name: "Gemini")

        let first = await agent.run(text: "напиши промпт для спокойной песни")
        #expect(first.trace.status == .succeeded)
        #expect(first.reply?.contains(prompt) == true)
        #expect(engine.conversation.artifact("A1")?.text == prompt)

        let second = await agent.run(text: "вставь этот промпт и отправь")
        #expect(second.trace.status == .succeeded)
        let req = try #require(stub.requests.last)
        guard case .text(let t) = req.messages[0].blocks[0] else { Issue.record("no text"); return }
        #expect(t.contains("<recent_conversation>") && t.contains("напиши промпт для спокойной песни") && t.contains("<artifact id=\"A1\""))
        #expect(t.hasSuffix("вставь этот промпт и отправь"))
        let done = paste.performed
        #expect(done.count == 1 && done[0].name == "text.paste" && done[0].args["text"] == prompt && done[0].args["submit"] == "1")

        // Older than the window: nothing is sent any more.
        #expect(engine.conversation.render(now: Date().addingTimeInterval(16 * 60)) == nil)
    }

    @Test("a text written and pasted in one answer is the new one, and the same text is sent only once")
    func sameAnswer() async throws {
        let stub = StubProvider(turns: [
            .init(events: [call("r1", "reply", #"{"text":"Вот.","artifact":"NEW prompt"}"#),
                           call("p1", "paste_text", #"{"artifact":"last","submit":true}"#),
                           call("p2", "paste_text", #"{"artifact":"last","submit":true}"#),
                           .finished(.endTurn, ModelUsage())]),
        ])
        let paste = CountingHandler(ops: ["text.paste"])
        let confirm = ScriptedConfirmation(answer: true)
        let (agent, engine) = makeAgent(stub, paste, confirm: confirm)
        await engine.useFixtureFront("com.google.Gemini", name: "Gemini")
        _ = engine.conversation.register("OLD prompt")
        _ = await agent.run(text: "напиши новый промпт, вставь и отправь")
        let done = paste.performed
        #expect(done.count == 1 && done.first?.args["text"] == "NEW prompt")
        #expect(confirm.asked.count == 1)
        #expect(confirm.asked.first?.detail == "NEW prompt")
        #expect(confirm.asked.first?.recipient == "Gemini")
    }

    @Test("an artifact that is not there is an error for the model, and nothing is pasted")
    func unknownArtifact() {
        let mapper = ToolMapper(catalog: AppCatalog(entries: []), library: CommandLibrary(commands: [], tables: .empty, knownOps: nil),
                                inputText: "вставь", memory: ConversationMemory())
        let m = mapper.map(ToolCall(id: "x", name: "paste_text", input: JSONValue.parse(#"{"artifact":"A7"}"#)!))
        #expect(m.error != nil && m.steps.isEmpty)
    }
}
