import Foundation
import Testing
@testable import SkyDriveCore

/// A hand that holds until the test lets it go.
private final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var waiting: CheckedContinuation<Void, Never>?
    private var released = false
    private var _started = false
    var started: Bool { lock.withLock { _started } }
    private var log: [String] = []
    func add(_ s: String) { lock.withLock { log.append(s) } }
    var all: [String] { lock.withLock { log } }
    func wait() async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let go: Bool = lock.withLock { _started = true; if released { return true }; waiting = c; return false }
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

@Suite("Updates")
struct UpdateTests {
    @Test("versions order like SemVer: alpha < alpha.2 < beta < release")
    func ordering() throws {
        let v = { (s: String) in try #require(AppVersion(s)) }
        #expect(try v("0.0.1-alpha") < v("0.0.1-alpha.2"))
        #expect(try v("0.0.1-alpha.2") < v("0.0.1-alpha.10"))
        #expect(try v("0.0.1-alpha.10") < v("0.0.1-beta"))
        #expect(try v("0.0.1-beta") < v("0.0.1"))
        #expect(try v("v0.0.1") < v("0.0.2-alpha"))
        #expect(try v("v0.0.1-alpha") == v("0.0.1-alpha"))
        #expect(AppVersion("SkyDrive") == nil)
    }

    @Test("the newest non-draft release with a SkyDrive zip; pre-releases only for a pre-release app")
    func picking() throws {
        let json = """
        [{"tag_name":"v0.0.3-alpha","draft":true,"prerelease":true,"body":"","assets":[{"name":"SkyDrive-0.0.3-alpha.zip","browser_download_url":"https://x/3.zip"}]},
         {"tag_name":"v0.0.2-alpha","draft":false,"prerelease":true,"body":"новое","assets":[{"name":"notes.txt","browser_download_url":"https://x/n"},{"name":"SkyDrive-0.0.2-alpha.zip","browser_download_url":"https://x/2.zip"}]},
         {"tag_name":"v0.0.1-alpha","draft":false,"prerelease":true,"body":"","assets":[{"name":"SkyDrive-0.0.1-alpha.zip","browser_download_url":"https://x/1.zip"}]},
         {"tag_name":"v0.0.2-beta","draft":false,"prerelease":true,"body":"","assets":[]}]
        """.data(using: .utf8)!
        let r = try AppUpdater.pick(from: json, current: try #require(AppVersion("0.0.1-alpha")))
        #expect(r?.version.description == "0.0.2-alpha")
        #expect(r?.assetURL.absoluteString == "https://x/2.zip")
        #expect(try AppUpdater.pick(from: json, current: try #require(AppVersion("0.0.2-alpha"))) == nil)
        #expect(try AppUpdater.pick(from: json, current: try #require(AppVersion("0.0.1"))) == nil)   // a release app skips alphas
    }
}

@Suite("What the user reads")
struct UserMessageTests {
    @Test("errors lose timings, element numbers, coordinates and op ids")
    func clean() {
        #expect(UserMessage.error("Нет активного приложения  [итого 812 мс = VAD 450 + ASR 80 + ост 12.3]") == "Нет активного приложения")
        #expect(UserMessage.error("Не удалось выполнить действие: Эту прокрутку нельзя выполнить без вашей мыши. Прокрутите вручную.")
                == "Эту прокрутку нельзя выполнить без вашей мыши. Прокрутите вручную.")
        #expect(UserMessage.error("Элемент @12 (AXButton) не найден в точке (512, 300)") == "Элемент не найден в точке")
        #expect(UserMessage.error("Команда не распознана локальным роутером: «Закрой все вкладки.» (этап Brain/ИИ отключён)")
                == "Не понял «Закрой все вкладки.». Для таких команд нужен ключ Claude")
        #expect(UserMessage.error("Нужно разрешение: Универсальный доступ (отправка нажатий клавиш)").hasPrefix("Нужен Универсальный доступ"))
        #expect(UserMessage.error("Ошибка keys.click_at") == "Ошибка")
        #expect(UserMessage.error(nil) == "Не получилось")
    }
}

private final class EventLog: AgentEventSink, @unchecked Sendable {
    private let lock = NSLock()
    private var items: [AgentEvent] = []
    func emit(_ event: AgentEvent) { lock.withLock { items.append(event) } }
    var all: [AgentEvent] { lock.withLock { items } }
}

@Suite("Stickers")
struct StickerTests {
    @Test("a sticker lands next to the element named by ref or title, else at the top; it is never replayed")
    func placement() async throws {
        let snap = MockSnapshotEngine(elements: [
            SnapshotElement(ref: 1, axRole: "AXStaticText", russianRole: "текст", title: "Погода: −12°", frame: CGRect(x: 100, y: 200, width: 120, height: 30)),
        ])
        let ax = AccessibilityHand(snapshotEngine: snap)
        _ = try ax.captureActiveWindow(maxElements: 50)
        let hands = HandSet(url: URLWorkspaceHand(), script: ScriptHand(), ax: ax)
        let log = EventLog()
        let ctx = ExecContext(catalog: AppCatalog(entries: []), hands: hands, events: log)
        let ops = StickerOps()
        _ = try await ops.perform(OpCall("ui.sticker", ["text": "Надень шапку", "ref": "@1"]), context: ctx)
        _ = try await ops.perform(OpCall("ui.sticker", ["text": "Холодно", "name": "погода"]), context: ctx)
        _ = try await ops.perform(OpCall("ui.sticker", ["text": "Просто заметка"]), context: ctx)
        _ = try await ops.perform(OpCall("ui.stickers_clear", [:]), context: ctx)
        let frame = CGRect(x: 100, y: 200, width: 120, height: 30)
        #expect(log.all == [.sticker(text: "Надень шапку", near: frame), .sticker(text: "Холодно", near: frame),
                            .sticker(text: "Просто заметка", near: nil), .stickersCleared])
        #expect(PlanMemory.unkeepableOps.contains("ui.sticker"))
    }
}
