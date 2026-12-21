import Foundation
import Testing
@testable import SkyDriveCore

/// Everything the hands were asked to do (nothing real is launched: the interceptor swallows it).
private final class HandLog: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [String] = []
    func add(_ i: HandIntercept) {
        let s: String
        switch i {
        case .openApp(let a): s = "open \(a.bundleID)"
        case .hideApp(let a): s = "hide \(a.bundleID)"
        case .openURL(let u, _): s = "url \(u.absoluteString)"
        }
        lock.withLock { items.append(s) }
    }
    var all: [String] { lock.withLock { items } }
}

/// A trusted window reader that counts its reads; the snapshot names no bundle, so any front app matches.
private final class CountingSnapshots: WindowSnapshotEngine, @unchecked Sendable {
    let engineName = "CountAX"
    private let lock = NSLock()
    private var reads = 0
    private var last: WindowSnapshot?
    var count: Int { lock.withLock { reads } }
    func isAccessibilityTrusted() -> Bool { true }
    func captureActiveWindow(maxElements: Int) throws -> WindowSnapshot {
        let s = WindowSnapshot(appName: "Test", bundleID: nil, windowTitle: "Окно",
                               elements: [SnapshotElement(ref: 1, axRole: "AXButton", russianRole: "кнопка", title: "Поиск")],
                               durationMs: 1, visitedNodeCount: 1, truncated: false, engineName: engineName)
        lock.withLock { reads += 1; last = s }
        return s
    }
    func captureApplication(pid: pid_t, appName: String, bundleID: String?, maxElements: Int) throws -> WindowSnapshot {
        try captureActiveWindow(maxElements: maxElements)
    }
    func click(ref: Int) throws -> ClickedElementInfo { throw HandError.elementNotFound("@\(ref)") }
    func clickByName(_ query: String, preferredRole: String?) throws -> ClickedElementInfo { throw HandError.elementNotFound(query) }
    func latestSnapshot() -> WindowSnapshot? { lock.withLock { last } }
}

private func app(_ id: String, _ name: String, _ ru: String) -> AppEntry {
    AppEntry(bundleID: id, englishName: name, localizedName: name, aliases: [name, ru],
             appURL: URL(fileURLWithPath: "/test/\(name).app"), urlSchemes: [], hasScriptingDictionary: false)
}
private let brave = app("test.spec.brave", "Brave", "Брейв")
private let safari = app("test.spec.safari", "Safari", "Сафари")

private func runtime(library: CommandLibrary? = nil, snapshots: CountingSnapshots = CountingSnapshots()) async -> (SkyDriveRuntime, HandLog) {
    let rt = SkyDriveRuntime(catalog: AppCatalog(entries: [brave, safari]), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                             snapshotEngine: snapshots, library: library, registry: library == nil ? OpRegistry(handlers: []) : .standard)
    let log = HandLog()
    let hand = await rt.engine.urlHand
    hand.interceptor = { log.add($0); return true }
    return (rt, log)
}

private func waitUntil(_ cond: () -> Bool) async {
    for _ in 0..<100 where !cond() { try? await Task.sleep(for: .milliseconds(10)) }
}

@Suite("Speculative execution while the user is speaking")
struct SpeculationTests {
    @Test("a self-correction voids the plan version: the stale step is refused, the corrected app opens, the wrong one is hidden at the end")
    func correctionInvalidatesAndReconciles() async throws {
        let (rt, log) = await runtime()
        let vc = VoiceSessionController(runtime: rt)
        try await vc.startListening(using: { _ in 0 })
        await vc.feedInterimForTesting("открой брейв")
        #expect(log.all.isEmpty)                                  // one interim is not stable enough to launch
        await vc.feedInterimForTesting("открой брейв")
        #expect(log.all == ["open test.spec.brave"])              // stable and complete: a quiet launch, capture still on
        #expect(await vc.isCurrentlyListening())
        await vc.feedInterimForTesting("открой брейв нет")         // the speaker is correcting: the version is void
        await vc.feedInterimForTesting("открой брейв нет сафари")
        await vc.feedInterimForTesting("открой брейв нет сафари")
        #expect(log.all == ["open test.spec.brave", "open test.spec.safari"])
        let report = await vc.settleSpeculationForTesting()
        #expect(report.records.map(\.revision).count == 2)
        #expect(report.records[0].revision < report.records[1].revision)
        #expect(report.invalidations.contains { $0.reason.contains("нет") })

        // A step of a version that is no longer current never reaches a hand.
        let gate = SpeculationGate()
        gate.set(revision: 3)
        let epoch = await rt.engine.stopEpoch
        #expect(await rt.engine.speculate(.openApp(brave), revision: 2, gate: gate, epoch: epoch) == nil)

        await vc.stopListening()
        // The fixture distinguishes a second, foreground activation from a quiet launch.
        await rt.engine.setFrontAppResolver {
            guard log.all.filter({ $0 == "open test.spec.safari" }).count == 2 else { return nil }
            return FrontApp(pid: 12, bundleID: safari.bundleID, name: "Safari")
        }
        let out = await rt.run(command: "открой сафари", voice: .init(vadPauseMs: 300, asrMs: 50), speculation: report)
        #expect(out.trace.status == .succeeded)
        // Brave was launched only by speculation and the final phrase does not use it: hidden, never quit.
        #expect(log.all.suffix(2).sorted() == ["hide test.spec.brave", "open test.spec.safari"])
        let stages = out.trace.events.map(\.stage)
        #expect(stages.contains(.speculativeStep) && stages.contains(.speculativeReused) && stages.contains(.speculativeUndone))
        // The early steps are placed when they happened: before the text was ready.
        let early = try #require(out.trace.offsetMs(for: .speculativeStep))
        #expect(early < (out.trace.offsetMs(for: .textReady) ?? 0))
    }

    @Test("typing, files, sending, closing and confirmable plans never run early; tab search does, read-only")
    func forbiddenNeverSpeculative() async throws {
        let library = try #require(CommandLibrary.load(knownOps: OpRegistry.allKnownOps))
        let (rt, log) = await runtime(library: library)
        func kinds(_ text: String) -> [SpeculativeKind] {
            let plan = rt.router.route(text)
            if case .steps(let k) = SpeculativePlanner.intent(text: text, plan: plan, router: rt.router, risk: RiskPolicy(), axTrusted: true) { return k }
            return []
        }
        for phrase in ["напечатай привет мир", "закрой сафари", "отправь диме привет", "удали все файлы на рабочем столе",
                       "очисти корзину", "не открывай сафари", "если будет время открой сафари"] {
            #expect(kinds(phrase).isEmpty, "\(phrase) must wait for the end of speech")
        }
        #expect(kinds("закрой все вкладки") == [.listTabs(browser: "auto")])
        // Only the launch of a mixed phrase is early; the typing waits.
        #expect(kinds("открой сафари и напечатай привет") == [.openApp(safari)])
        #expect(kinds("нажми на кнопку поиск").map(\.key) == ["ax.find:поиск"])     // looked up, not clicked
        #expect(kinds("нажми @12").isEmpty)                                         // a ref must not be renumbered by a new read

        // Dry run: nothing at all, not even an allowed launch.
        await rt.setDryRun(true, persist: false)
        let gate = SpeculationGate()
        #expect(await rt.engine.speculate(.openApp(safari), revision: 0, gate: gate, epoch: await rt.engine.stopEpoch) == nil)
        #expect(log.all.isEmpty)
    }

    @Test("a window read during speech is reused by the final plan, not repeated")
    func reconciliationReusesRead() async throws {
        let snaps = CountingSnapshots()
        let (rt, _) = await runtime(snapshots: snaps)
        let gate = SpeculationGate()
        let rec = try #require(await rt.engine.speculate(.readWindow, revision: 0, gate: gate, epoch: await rt.engine.stopEpoch))
        #expect(rec.ok && snaps.count == 1)
        let out = await rt.run(command: "снимок окна", voice: .init(vadPauseMs: 300, asrMs: 50),
                               speculation: SpeculationReport(records: [rec]))
        #expect(out.trace.status == .succeeded)
        #expect(snaps.count == 1)                                 // the plan's snapshot step took the early read
        #expect(out.snapshot?.windowTitle == "Окно")
        #expect(out.trace.events.contains { $0.stage == .speculativeReused })
    }

    @Test("Stop cancels speculation: no step after it, and an early launch is taken back")
    func stopCancelsSpeculation() async throws {
        let (rt, log) = await runtime()
        let vc = VoiceSessionController(runtime: rt)
        try await vc.startListening(using: { _ in 0 })
        await vc.feedInterimForTesting("открой брейв")
        await vc.feedInterimForTesting("открой брейв")
        #expect(log.all == ["open test.spec.brave"])
        let epoch = await rt.engine.stopEpoch
        await rt.stop()                                           // Esc Esc / Stop button / «стоп»
        #expect(await rt.engine.speculate(.openApp(safari), revision: 0, gate: SpeculationGate(), epoch: epoch) == nil)
        await vc.feedInterimForTesting("открой сафари")           // the phrase goes on, but nothing more starts
        await vc.feedInterimForTesting("открой сафари")
        #expect(log.all == ["open test.spec.brave"])
        await vc.stopListening()                                  // the dropped phrase takes its launch back
        await waitUntil { log.all.count >= 2 }
        #expect(log.all == ["open test.spec.brave", "hide test.spec.brave"])
    }

    @Test("a phrase for the model carries what already ran, in one data-only section")
    func contextReachesModel() async throws {
        let library = try #require(CommandLibrary.load(knownOps: OpRegistry.allKnownOps))
        let (rt, log) = await runtime(library: library)
        let stub = StubProvider(turns: [.init(events: [
            .toolCall(ToolCall(id: "r", name: "reply", input: JSONValue.parse(#"{"text":"Мурзик"}"#)!)), .finished(.endTurn, ModelUsage())])])
        rt.useModel(provider: stub, speed: .fast)
        let phrase = "открой брейв и придумай смешное имя для кота"
        guard case .steps(let early) = SpeculativePlanner.intent(text: phrase, plan: rt.router.route(phrase), router: rt.router,
                                                                 risk: RiskPolicy(), axTrusted: false) else {
            Issue.record("the leading «открой брейв» was not recognised"); return
        }
        #expect(early == [.openApp(brave)])
        let rec = try #require(await rt.engine.speculate(.openApp(brave), revision: 1, gate: { let g = SpeculationGate(); g.set(revision: 1); return g }(),
                                                         epoch: await rt.engine.stopEpoch))
        let out = await rt.run(command: phrase, voice: .init(vadPauseMs: 300, asrMs: 50), speculation: SpeculationReport(records: [rec]))
        #expect(out.trace.modelCalls == 1 && stub.requests.count == 1)
        let req = try #require(stub.requests.first)
        guard case .text(let t) = req.messages[0].blocks[0] else { Issue.record("no text"); return }
        #expect(t.hasPrefix(phrase))
        #expect(t.contains("<already_done untrusted=\"true\">") && t.contains("Brave: launched in the background"))
        #expect(t.components(separatedBy: "<already_done").count == 2)
        #expect(!log.all.contains("hide test.spec.brave"))       // the final phrase still asks for Brave
    }
}
