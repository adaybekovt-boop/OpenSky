import Foundation
import Testing
@testable import SkyDriveCore

struct AstraVideoRig: Sendable {
    enum Scenario { case normal, loading, dead, paused, wrongPlayer, ad, toolbar, sponsoredPlayer, nestedPlayer, stale, wrongSite, blank }
    let w: AstraWindow
    let rt: SkyDriveRuntime
    let stub: StubProvider
    let actions: Guarded<[String]>
    let events: AstraEvents
    static let command = "Открой Brave, найди на YouTube ролик про Mac и включи второй"
    static let search = "https://www.youtube.com/results?search_query=Mac"
    static let first = "first000001"
    static let second = "other000002"

    static func make(_ scenario: Scenario = .normal, delay: Int = 0, ref: Int = 34, inTurn: Bool = true,
                     url: String = search) async -> AstraVideoRig {
        let w = AstraWindow(), events = AstraEvents(), actions = Guarded<[String]>([])
        let next = astraTool("select", "click", #"{"ref":"@\#(ref)"}"#)
        let reply = astraTool("r", "reply", #"{"text":"Готово"}"#)
        var turns: [StubProvider.Turn] = [
            .init(events: [astraTool("start", "open_app", #"{"app":"Brave"}"#),
                           astraTool("search", "open_url", #"{"url":"\#(url)"}"#), astraDone]),
            .init(events: inTurn ? [next, .replyDelta("Готово"), reply, astraDone] : [next, astraDone], delaysMs: [delay])
        ]
        if !inTurn { turns.append(.init(events: [reply, .finished(.endTurn, ModelUsage())])) }
        let stub = StubProvider(turns: turns)
        w.state.withLock { s in
            s.app = "Заметки"
            s.bundle = "com.apple.Notes"
            s.rows = []
            s.onClick = { s, index in
                let id = s.page?.videos[index] ?? "no-video"
                actions.withLock { $0.append("play " + id) }
                guard scenario != .dead else { return }
                let playing = scenario == .wrongPlayer ? first : id
                s.title = "Обзор ноутбука - YouTube"
                s.rows = [astraElement(1, "AXButton", scenario == .paused ? "Воспроизвести" : "Пауза (k)")]
                s.page = BrowserObservation(document: "https://www.youtube.com/watch?v=" + playing,
                                            browserControls: scenario == .toolbar ? [1] : [],
                                            webContent: scenario == .toolbar ? [] : [1],
                                            promoted: scenario == .sponsoredPlayer ? [1] : [],
                                            embedded: scenario == .nestedPlayer ? [1] : [], playerAd: scenario == .ad)
                s.revision = UUID()
            }
        }
        let rt = await astraRuntime(w, stub, events: events)
        let hand = await rt.engine.urlHand
        hand.interceptor = { action in
            w.state.withLock { s in
                switch action {
                case .openApp(let app):
                    actions.withLock { $0.append("app " + app.bundleID) }
                    s.app = app.englishName
                    s.bundle = app.bundleID
                    s.window = UUID()
                case .openURL(let target, let app):
                    actions.withLock { $0.append("url " + (app?.bundleID ?? "default") + " " + target.absoluteString) }
                    s.title = "Загрузка…"
                    s.rows = []
                    s.page = BrowserObservation(document: scenario == .wrongSite ? "https://youtube.com.example.org/results?search_query=Mac" : target.absoluteString)
                    s.onRead = { s in
                        guard s.clicks.isEmpty, scenario != .blank else { return }
                        if scenario == .loading && s.reads <= 2 { return }
                        if scenario == .stale && s.reads >= 2 { s.window = UUID() }
                        s.title = "Mac - YouTube"
                        s.rows = [
                            astraElement(2, "AXButton", "Фильтры"), astraElement(3, "AXLink", "Спонсор"),
                            astraElement(8, "AXLink", "Канал"), astraElement(31, "AXLink", "Обзор ноутбука"),
                            astraElement(32, "AXLink", "Обзор ноутбука"), astraElement(34, "AXLink", "Обзор ноутбука")
                        ]
                        s.page?.webContent = [2, 3, 8, 31, 32, 34]
                        s.page?.promoted = [3]
                        s.page?.videos = [3: "paid0000000", 31: first, 32: first, 34: second]
                    }
                case .hideApp: actions.withLock { $0.append("hide") }
                }
            }
            return true
        }
        return AstraVideoRig(w: w, rt: rt, stub: stub, actions: actions, events: events)
    }
}

@Suite struct AstraPlaybackTests {
    @Test func ordinalFollowsDocumentOrderAcrossGroupsAndIgnoresIframes() throws {
        let w = AstraWindow()
        let rows = [4, 5, 7, 8, 11].map { astraElement($0, "AXLink", "Обзор ноутбука") }
        let url = try #require(URL(string: AstraVideoRig.search))
        let goal = PlaybackGoal(app: nil, url: url, query: "Mac", ordinal: 2)
        w.state.withLock { s in
            s.rows = rows
            s.page = BrowserObservation(document: url.absoluteString,
                videos: [4: "advid000001", 5: AstraVideoRig.second, 7: "frame000003", 8: AstraVideoRig.first, 11: AstraVideoRig.first],
                videoOrder: [4, 7, 8, 11, 5], webContent: [4, 5, 7, 8, 11], promoted: [4], embedded: [7])
        }
        let snap = try w.captureActiveWindow(maxElements: 120)
        let stamp = ObservedWindow(snap, engine: w, front: w.state.withLock { $0.front })
        let results = try #require(PlaybackResults(goal: goal, snapshot: snap, page: w.browserObservation(), stamp: stamp))
        #expect(results.items.map(\.ref) == [8, 5])
        #expect(results.pick(2)?.id == AstraVideoRig.second)
    }

    @Test func queuedCorrectionCannotOutliveItsResults() async throws {
        let w = AstraWindow()
        let engine = await w.engine()
        let url = try #require(URL(string: AstraVideoRig.search))
        let goal = PlaybackGoal(app: nil, url: url, query: "Mac", ordinal: 1)
        w.state.withLock { s in
            s.rows = [astraElement(34, "AXLink", "Обзор")]
            s.page = BrowserObservation(document: url.absoluteString, videos: [34: AstraVideoRig.first], webContent: [34])
        }
        let snap = try w.captureActiveWindow(maxElements: 120)
        let stamp = await engine.currentObservation()
        let old = try #require(PlaybackResults(goal: goal, snapshot: snap, page: w.browserObservation(),
                                             stamp: stamp, observedAt: .now.advanced(by: .seconds(-31))))
        #expect(old.pick(1) == nil)
        // A previous pick could still be queued with the very same window and ref.
        let plan = ExecutionPlan(inputText: "Нет, первый", routeName: "playback.correction",
                                 confidence: 1, steps: [old.items[0].step()])
        let out = await engine.execute(plan: plan)
        #expect(out.trace.status == .failed)
        #expect(w.state.withLock { $0.clicks.isEmpty })
    }

    @Test func rawToolArgumentsCannotManufacturePlaybackEvidence() async {
        let rig = await AstraVideoRig.make()
        let raw = OpCall("ax.play_result", ["ordinal": "2", "ref": "34", "id": AstraVideoRig.second])
        #expect(SensitiveWindowShield.guards(.op(raw)))
        let plan = ExecutionPlan(inputText: "Включи ролик", routeName: "test", confidence: 1,
                                 steps: [PlanStep(action: .op(raw), description: "Включаю ролик")])
        let out = await rig.rt.engine.execute(plan: plan)
        #expect(out.trace.status == .failed && rig.actions.withLock { $0.isEmpty })
        #expect(rig.w.state.withLock { $0.clicks.isEmpty })
    }

    @Test func scopedPlayback() async {
        for loading in [false, true] {
            let rig = await AstraVideoRig.make(loading ? .loading : .normal, inTurn: loading)
            let out = await rig.rt.run(command: AstraVideoRig.command)
            #expect(out.trace.status == .succeeded, "\(out.trace.errorMessage ?? "")")
            #expect(rig.actions.withLock { $0 } == [
                "app com.brave.Browser", "url com.brave.Browser " + AstraVideoRig.search, "play " + AstraVideoRig.second
            ])
            #expect(rig.stub.requests.count == (loading ? 2 : 3))
            #expect(out.trace.modelCalls == rig.stub.requests.count)
            #expect(out.trace.modelCalls <= 8)
            // Search, ordinal, playback and answer produce only one separate observation.
            let reads = out.plan?.steps.filter { if case .op(let op) = $0.action { return op.name == "ax.observe" }; return false }
            #expect(reads?.count == 1)
            #expect(out.stepResults.allSatisfy { $0.visibleConfirmed })
            #expect(out.stepResults.contains { $0.detail == "player_verified" && $0.visualEvidence != nil })
            #expect(out.plan?.steps.contains { step in
                if case .op(let op) = step.action { return op.name == "ax.play_result" && step.playbackTarget?.ref == 34 }
                return false
            } == true)
            #expect(rig.w.state.withLock { $0.clicks } == [34])
            #expect(!rig.events.log.withLock { $0.contains(.replyStreaming("Готово")) })
            #expect(!rig.events.log.withLock { $0.contains { if case .confirmation = $0 { return true }; return false } })
        }
    }

    @Test func noPlaybackClaimFromClickOrTab() async {
        for bad in [AstraVideoRig.Scenario.dead, .paused, .wrongPlayer, .ad, .toolbar, .sponsoredPlayer, .nestedPlayer, .stale, .wrongSite, .blank] {
            let rig = await AstraVideoRig.make(bad)
            let out = await rig.rt.run(command: AstraVideoRig.command)
            #expect(out.trace.status == .failed, "\(bad)")
            #expect(!rig.events.texts.contains("Готово"))
            #expect(out.reply != "Готово")
            #expect(rig.stub.requests.count <= 2)
            #expect(rig.w.state.withLock { $0.clicks.count <= 1 })
            if [.stale, .wrongSite, .blank].contains(bad) { #expect(rig.w.state.withLock { $0.clicks.isEmpty }) }
        }
        for (ref, url) in [(3, AstraVideoRig.search), (31, AstraVideoRig.search), (34, "https://example.org/steal")] {
            let rig = await AstraVideoRig.make(ref: ref, url: url)
            let out = await rig.rt.run(command: AstraVideoRig.command)
            #expect(out.trace.status != .succeeded)
            #expect(rig.w.state.withLock { $0.clicks.isEmpty })
            #expect(!rig.actions.withLock { $0.contains { $0.contains("steal") } })
        }
    }

    @Test func correctWhileWaitingForSelection() async throws {
        for changeWindow in [false, true] {
            let rig = await AstraVideoRig.make(delay: 550)
            let task = Task { await rig.rt.run(command: AstraVideoRig.command) }
            #expect(await astraEventually { rig.stub.requests.count == 2 })
            if changeWindow { rig.w.state.withLock { $0.window = UUID() } }
            let amended = await rig.rt.run(command: "Нет, первый")
            let original = await task.value
            #expect(original.trace.status == .cancelled)
            #expect(amended.trace.status == (changeWindow ? .failed : .succeeded))
            #expect(rig.w.state.withLock { $0.clicks } == (changeWindow ? [] : [31]))
            #expect(rig.stub.requests.count == 2)
        }
        let isolated = await AstraVideoRig.make()
        for phrase in ["Первый", "Нет, второй"] {
            let out = await isolated.rt.run(command: phrase)
            #expect(out.trace.status != .succeeded)
        }
        #expect(isolated.actions.withLock { $0.isEmpty })
        #expect(isolated.stub.requests.isEmpty)
    }
}

extension AstraPlaybackTests {
    @Test func spokenOrdinalInterruptsOnlyTheCurrentSearch() async throws {
        let rig = await AstraVideoRig.make(delay: 1_500)
        let mic = AstraMic(), barge = AstraMic()
        let decoded = Guarded(AstraVideoRig.command)
        let final = Guarded<[VoiceCommandOutcome]>([])
        let vc = VoiceSessionController(runtime: rig.rt, vad: SileroVADDetector(score: {
            $0.contains(where: { $0 != 0 }) ? 0.97 : 0
        }), bargeInput: barge.start) { samples in
            AstraPCM.hearing(decoded.withLock { $0 }, count: samples.count)
        }
        await vc.setCallbacks(onFinal: { outcome in final.withLock { $0.append(outcome) } })
        let spoken = AstraPCM.voice() + AstraPCM.silence(16_384)
        try await vc.startListening(using: mic.start)
        mic.feed(spoken)
        try #require(await astraEventually { rig.stub.requests.count == 2 && barge.emit != nil })
        decoded.withLock { $0 = "Нет, первый" }
        barge.feed(spoken)
        try #require(await astraEventually { final.withLock { !$0.isEmpty } })
        #expect(final.withLock { $0.count == 1 && $0.first?.execution?.trace.status == .succeeded })
        #expect(rig.w.state.withLock { $0.clicks } == [31])
        #expect(rig.stub.requests.count == 2)
        #expect(rig.events.texts.contains("Играет ролик №1."))
        await vc.stopListening()
    }
}

extension AstraPlaybackTests {
    @Test func offlineGoalAndAlreadyOpenBrowser() async {
        let rig = await AstraVideoRig.make(.loading)
        var offline = ModelSettings()
        offline.providerEnabled = false
        #expect(!rig.rt.configureModel(settings: offline))
        rig.w.state.withLock { $0.bundle = "com.brave.Browser"; $0.app = "Brave" }
        let result = await rig.rt.run(command: AstraVideoRig.command)
        #expect(result.trace.status == .succeeded, "\(result.trace.errorMessage ?? "")")
        #expect(result.trace.modelCalls == 0 && rig.stub.requests.isEmpty)
        #expect(rig.actions.withLock { $0 } == [
            "url com.brave.Browser " + AstraVideoRig.search, "play " + AstraVideoRig.second
        ])
        #expect(result.plan?.steps.count == 4)
        #expect(result.stepResults.allSatisfy { $0.visibleConfirmed })
        #expect(SpeculativePlanner.leadingClause(AstraVideoRig.command) == "Открой Brave")
        #expect(PlaybackIntent.ordinal("пять") == nil)
    }
}
