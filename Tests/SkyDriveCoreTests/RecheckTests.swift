import Foundation
import Testing
@testable import SkyDriveCore

/// A hand that holds until the test lets it go.
private final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false
    private(set) var started = false
    private var log: [String] = []
    func add(_ s: String) { lock.withLock { log.append(s) } }
    var all: [String] { lock.withLock { log } }
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go: Bool = lock.withLock { started = true; if released { return true }; waiting = c; return false }
            if go { c.resume() }
        }
    }
    func release() { let c: CheckedContinuation<Void, Never>? = lock.withLock { released = true; defer { waiting = nil }; return waiting }; c?.resume() }
}

private struct HeldOp: OperationHandler {
    let ops: [String]
    let hold: Hold
    func tier(of op: OpCall) -> HandTier { .appScript }
    func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
        hold.add("start \(op.name)")
        if op.name == "br.tabs.list" { await hold.wait() }
        hold.add("end \(op.name)")
        return HandActionResult(tier: .appScript, summary: op.name, reply: "1. Вкладка — example.com")
    }
}

private let app = AppEntry(bundleID: "test.recheck.brave", englishName: "Brave", localizedName: "Brave", aliases: ["Brave"],
                           appURL: URL(fileURLWithPath: "/test/Brave.app"), urlSchemes: [], hasScriptingDictionary: false)

@Suite("Recheck after review №5")
struct RecheckTests {
    @Test("1: «Стоп» while a real run revokes speculation stops that run; the next command works", arguments: [false, true])
    func stopDuringRevoke(streaming: Bool) async throws {
        let hold = Hold()
        let rt = SkyDriveRuntime(catalog: AppCatalog(entries: [app]), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                                 snapshotEngine: MockSnapshotEngine(), library: nil,
                                 registry: OpRegistry(handlers: [HeldOp(ops: ["br.tabs.list", "test.b"], hold: hold)]))
        let gate = SpeculationGate()
        let epoch = await rt.engine.stopEpoch
        let spec = Task { await rt.engine.speculate(.listTabs(browser: "auto"), revision: 0, gate: gate, epoch: epoch) }
        while !hold.started { try await Task.sleep(for: .milliseconds(5)) }
        let step = PlanStep(action: .op(OpCall("test.b", [:])), description: "b")
        let run = Task { () -> ExecutionOutcome in
            if streaming {
                let (steps, c) = AsyncThrowingStream<PlanStep, Error>.makeStream()
                c.yield(step); c.finish()
                let out: ExecutionOutcome = await rt.engine.executeStreaming(text: "b", session: TraceSession(inputText: "b"), steps: steps,
                                                                             onResult: { _, _ in })
                return out
            }
            return await rt.engine.execute(plan: ExecutionPlan(inputText: "b", routeName: "test", confidence: 1, steps: [step]))
        }
        while gate.allows(0) { try await Task.sleep(for: .milliseconds(2)) }    // the real run is revoking now
        await rt.engine.stop()
        hold.release()
        let out = await run.value
        _ = await spec.value
        #expect(out.trace.status == .cancelled)
        #expect(!hold.all.contains("start test.b"))
        let next = await rt.engine.execute(plan: ExecutionPlan(inputText: "b", routeName: "test", confidence: 1, steps: [step]))
        #expect(next.trace.status == .succeeded)
    }

    @Test("2: the first «стоп» after 0, 2, 5 or 10 s of silence is read", arguments: [0.0, 2, 5, 10])
    func stopAfterSilence(seconds: Double) {
        var b = BargeBuffer()
        let chunk = 1_600     // 100 ms
        var read: [[Float]] = []
        for _ in 0..<Int(seconds * 10) { read += b.feed([Float](repeating: 0, count: chunk), events: []) }
        read += b.feed([Float](repeating: 0.3, count: chunk), events: [.speechStarted(sampleIndex: 0)])
        for _ in 0..<4 { read += b.feed([Float](repeating: 0.3, count: chunk), events: []) }
        read += b.feed([Float](repeating: 0, count: chunk), events: [.speechEnded(lastSpeechSample: 0, detectedAtSample: 0, vadComputeMs: 0)])
        #expect(read.count == 1)
        #expect((read.first?.count ?? 0) <= BargeBuffer.preRollSamples + 6 * chunk)
        // A long phrase is not «стоп» and is not read at all.
        var long = BargeBuffer()
        _ = long.feed([Float](repeating: 0.3, count: chunk), events: [.speechStarted(sampleIndex: 0)])
        for _ in 0..<50 { _ = long.feed([Float](repeating: 0.3, count: chunk), events: []) }
        #expect(long.feed([], events: [.speechEnded(lastSpeechSample: 0, detectedAtSample: 0, vadComputeMs: 0)]).isEmpty)
    }

    @Test("3: Return needs this exact text in the field: two texts with the same start differ")
    func fieldHoldsExactText() {
        let head = String(repeating: "Ты — опытный редактор. ", count: 30)
        let a = head + "Первая версия: коротко.", b = head + "Вторая версия: подробно."
        #expect(PasteOps.fieldHolds(a, a))
        #expect(!PasteOps.fieldHolds(a, b))
        #expect(PasteOps.fieldHolds("  привет,\n  мир ", "привет, мир"))
        #expect(!PasteOps.fieldHolds("", "привет"))
    }

    @Test("4: going back to the first version makes it current; a rejected text never falls back to an older one")
    func currentVersion() {
        let m = ConversationMemory()
        let a = m.register("версия A"), b = m.register("версия B")
        #expect(m.register("версия A") == a)
        #expect(m.artifact("last")?.text == "версия A")
        #expect(m.artifact(b)?.text == "версия B")         // chosen by id: current now
        #expect(m.artifact("last")?.text == "версия B")
        #expect(m.register(String(repeating: "x", count: ConversationMemory.maxArtifactChars + 1)) == nil)
        #expect(m.artifact("last") == nil)
        #expect(m.artifact(a)?.text == "версия A")         // explicit ids still work
    }

    @Test("5: a new folder waits for the rest of its name even when the command is short")
    func folderNameWaits() {
        let plan = ExecutionPlan(inputText: "создай папку тест", routeName: "fs.new_folder", confidence: 1,
                                 steps: [PlanStep(action: .op(OpCall("fs.new_folder", ["name": "тест"])), description: "папка")])
        #expect(EndpointPolicy.kind(text: "создай папку тест", plan: plan) == .extended)
        #expect(EndpointPolicy.silenceMs(.extended, base: 450) > 650)
    }

    @Test("6: names and dictated words keep what was heard; app names are still fixed")
    func phoneticsOnlyOnNames() {
        #expect(SpeechTextProcessor.normalizeASRPhonetics("Пожалуйста, напечатай бриф про сафари") == "Пожалуйста, напечатай бриф про сафари")
        #expect(SpeechTextProcessor.normalizeASRPhonetics("создай папку Бриф") == "создай папку Бриф")
        #expect(SpeechTextProcessor.normalizeASRPhonetics("создай папку бриф на рабочем столе") == "создай папку бриф на рабочем столе")
        #expect(SpeechTextProcessor.normalizeASRPhonetics("открой бриф и напиши про сафари") == "открой Brave и напиши про сафари")
        #expect(SpeechTextProcessor.normalizeASRPhonetics("открой папку загрузки в финдере") == "открой папку загрузки в Finder")
        #expect(SpeechTextProcessor.normalizeASRPhonetics("открой сафари") == "открой Safari")
    }
}
