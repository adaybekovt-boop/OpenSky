import Foundation
import SQLite3
import Testing
@testable import SkyDriveCore

// Fixes from the independent review of the agent tools, session machine and store commits.

/// Records which ops ran; never touches the real keyboard or pasteboard.
private final class OpLog: @unchecked Sendable {
    private let lock = NSLock()
    private var names: [String] = []
    func add(_ s: String) { lock.withLock { names.append(s) } }
    var all: [String] { lock.withLock { names } }
}

private struct RecordingOp: OperationHandler {
    let ops: [String]
    let log: OpLog
    func tier(of op: OpCall) -> HandTier { .keyEvents }
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        log.add(op.name)
        return HandActionResult(tier: .keyEvents, summary: op.name)
    }
}

private func call(_ id: String, _ name: String, _ json: String) -> ModelEvent {
    .toolCall(ToolCall(id: id, name: name, input: JSONValue.parse(json)!))
}

@Suite("Review fixes")
struct ReviewFixTests {
    private func agent(_ turns: [StubProvider.Turn], elements: [SnapshotElement], log: OpLog) async -> (ModelAgent, StubProvider, MockSnapshotEngine) {
        let mock = MockSnapshotEngine(elements: elements)
        let engine = ExecutionEngine(axHand: AccessibilityHand(snapshotEngine: mock), traceRecorder: TraceRecorder(logFileURL: nil),
                                     registry: OpRegistry(handlers: [RecordingOp(ops: ["text.paste", "keys.type"], log: log)]))
        await engine.setFrontAppResolver { FrontApp(pid: 1, bundleID: "test.front", name: "Окно") }
        let stub = StubProvider(turns: turns)
        let agent = ModelAgent(provider: stub, engine: engine, catalog: AppCatalog(entries: []),
                               library: CommandLibrary(commands: [], tables: .empty, knownOps: nil), speed: .fast)
        return (agent, stub, mock)
    }

    private static let twoFields = [
        SnapshotElement(ref: 3, axRole: "AXTextField", russianRole: "поле", title: "Сообщение"),
        SnapshotElement(ref: 7, axRole: "AXTextField", russianRole: "поле", title: "Сообщение"),
    ]

    @Test("focus_and_paste with two equal fields pastes nowhere and asks the model again")
    func ambiguousFieldIsNotPastedInto() async {
        let log = OpLog()
        let (a, stub, _) = await agent([
            .init(events: [call("p", "focus_and_paste", #"{"field":"Сообщение","text":"привет"}"#), .finished(.toolUse, ModelUsage())]),
            .init(events: [.textDelta("Какое поле?"), .finished(.endTurn, ModelUsage())]),
        ], elements: Self.twoFields, log: log)
        _ = await a.run(text: "вставь привет в поле сообщения")
        let ran = log.all
        let asked = stub.requests.count
        #expect(ran.isEmpty)
        #expect(asked == 2)
    }

    @Test("keys typed after an ambiguous click wait; the model's own click on the next turn still runs")
    func ambiguousClickHoldsBackTheSameTurnOnly() async {
        let log = OpLog()
        let (a, stub, mock) = await agent([
            .init(events: [call("c", "click_element", #"{"query":"Сообщение"}"#), call("t", "type_text", #"{"text":"привет"}"#),
                           .finished(.toolUse, ModelUsage())]),
            .init(events: [call("k", "click", #"{"ref":"@7"}"#), call("t2", "type_text", #"{"text":"привет"}"#),
                           .finished(.toolUse, ModelUsage())]),
            .init(events: [.textDelta("Готово"), .finished(.endTurn, ModelUsage())]),
        ], elements: Self.twoFields, log: log)
        _ = await a.run(text: "напиши привет в сообщение")
        let clicked = mock.clickedRefs
        let ran = log.all
        let asked = stub.requests.count
        #expect(clicked == [7])
        #expect(ran == ["keys.type"])          // only the second turn's text, after the field was chosen
        #expect(asked >= 2)
    }

    @Test("a question asked while the microphone is already open takes that microphone for its answer")
    func questionWhileListening() {
        var m = SessionMachine(state: .executing(thinking: false))
        let requested = m.send(.micRequested(.once))
        let started = m.send(.micStarted)
        #expect(requested && started)
        // The run asks while the next phrase is being listened to (the other order is handled by the view model).
        let asked = m.send(.engine(.awaitingConfirmation))
        #expect(asked && m.state == .awaitingConfirmation(listening: true) && m.isListening)
        // «да» is heard: the capture is over and the earlier run goes on (before, the island stayed «listening»).
        let answered = m.send(.answerHeard)
        #expect(answered && m.state == .executing(thinking: false) && !m.isListening)
        let finished = m.send(.runFinished(error: nil))
        #expect(finished && m.state == .idle)
        // Starting the microphone when the question comes: the same.
        var s = SessionMachine(state: .executing(thinking: false))
        let held = s.send(.micRequested(.pushToTalk))
        let asking = s.send(.engine(.awaitingConfirmation))
        let up = s.send(.micStarted)
        #expect(held && asking && up && s.state == .awaitingConfirmation(listening: true))
        // With no run at all, an engine event still moves nothing.
        #expect(SessionMachine.reduce(SessionMachine(), .engine(.awaitingConfirmation)) == nil)
    }

    @Test("«clear all history» also deletes the copies made before a migration")
    func clearHistoryRemovesBackups() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-review-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("skydrive.sqlite").path
        // A pre-versioning database with a command in it: opening it upgrades and copies it aside first.
        do {
            let store = try SQLiteStore(path: path)
            try await store.recordTrace(CommandTrace(inputText: "открой Brave", routeName: "app.open", status: .succeeded))
        }
        var db: OpaquePointer?
        let opened = sqlite3_open(path, &db)
        #expect(opened == SQLITE_OK)
        sqlite3_exec(db, "PRAGMA user_version = 0;", nil, nil, nil)
        sqlite3_close(db)
        let store = try SQLiteStore(path: path)
        let before = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".bak-v") }
        #expect(!before.isEmpty)
        try await store.clearHistory()
        let after = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.contains(".bak-v") }
        #expect(after.isEmpty)
    }
}
