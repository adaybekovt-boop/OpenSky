import Foundation
import Testing
@testable import SkyDriveCore

@Suite struct VideoSearchTests {
    private func router() -> CommandRouter {
        let app = AppEntry(bundleID: "com.brave.Browser", englishName: "Brave", localizedName: "Brave", aliases: ["Brave", "Брейв"],
                           appURL: URL(fileURLWithPath: "/fixture/Brave.app"), urlSchemes: [], hasScriptingDictionary: false)
        return CommandRouter(catalog: AppCatalog(entries: [app]),
                             library: CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps),
                             policy: RoutingPolicy(simpleOnly: true))
    }

    @Test func routesTopicsAndPreservesNames() throws {
        let r = router()
        for (text, expected) in [
            ("найди видос в ютубе про природу", "видео про природу"),
            ("найди какой-нибудь интересный видос про природу", "видео про природу"),
            ("найди новое видео MrBeast", "MrBeast новое"),
            ("найди какой нибудь интересный видос в YouTube про вулканы", "видео про вулканы"),
            ("Найди ролик на YouTube о северном сиянии.", "видео о северном сиянии"),
            ("поищи видео «Интересный YouTube: A+B & C?»", "«Интересный YouTube: A+B & C?»"),
            ("покажи видео про C++ на ютубе", "видео про C++"),
            ("найди мне новый ролик от Veritasium", "Veritasium новое")
        ] {
            let plan = try #require(r.route(text), "Failed to route \(text)")
            let urls = plan.steps.compactMap { if case .openURL(let value, _) = $0.action { return value }; return nil }
            let url = try #require(urls.first)
            print("\(text) → \(url.absoluteString)")
            #expect(urls.count == 1)
            #expect(PlaybackGoal.searchTerm(url.absoluteString) == expected)
            #expect(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.count == 1)
        }
    }

    @Test func refusesUnresolvedTopicsAndSentencesInsideURLs() throws {
        let r = router()
        for s in ["найди какой-нибудь интересный видос", "найди ролик который мне понравится",
                  "найди поучительный длинный видос про космос", "найди видео про природу и сделай снимок",
                  "найди видео про это", "найди видео про природу и объясни его",
                  "найди видос в ютубе про", "найди новое видео в Rutube про космос"] {
            #expect(r.route(s) == nil, "Should ask model about \(s)")
        }
        let raw = "найди видос в ютубе про природу"
        for address in ["https://www.youtube.com/results?search_query=в+YouTube+про+природу",
                        "https://www.google.com/search?q=найди+какой-нибудь+видос+про+природу"] {
            let url = try #require(URL(string: address))
            let step = PlanStep(action: .openURL(url, inApp: nil), description: "Поиск")
            let plan = ExecutionPlan(inputText: raw, routeName: "web.search", confidence: 1, steps: [step])
            #expect(!SimpleCommand.accepts(plan, raw: raw))
        }
    }

    @Test func cleanChoiceDoesNotRequireAnExtraModelTurn() async {
        let rig = await AstraVideoRig.make()
        let result = await rig.rt.run(command: "найди какой-нибудь интересный видос про природу")
        #expect(result.trace.status == .succeeded)
        #expect(result.trace.modelCalls == 0)
        #expect(result.stepResults.contains { $0.detail == "player_verified" })
        #expect(rig.w.state.withLock { $0.clicks } == [31])
    }

    @Test func singleToolSelectsFirstOrganicResult() async throws {
        let rig = await AstraVideoRig.make(.loading)
        let stub = StubProvider(turns: [
            .init(events: [astraTool("v", "play_video", #"{"query":"Mac"}"#), astraDone]),
            .init(events: [astraTool("r", "reply", #"{"text":"Играет обзор ноутбука"}"#), astraDone])
        ])
        rig.rt.useModel(provider: stub, speed: .fast, observesAfterActions: true)
        let out = await rig.rt.run(command: "Подбери мне что-нибудь посмотреть на YouTube в Brave")
        #expect(out.trace.status == .succeeded, "\(out.trace.errorMessage ?? "")")
        #expect(rig.actions.withLock { $0 } == ["app com.brave.Browser", "url com.brave.Browser " + AstraVideoRig.search, "play " + AstraVideoRig.first])
        #expect(out.stepResults.contains { $0.detail == "player_verified" })
        #expect(stub.requests.count == 2)
        let response = try #require(stub.requests.last?.messages.last)
        #expect(response.blocks.contains { block in
            guard case .toolResult("v", let value, false) = block else { return false }
            return value.contains("player_verified") && value.contains("Обзор ноутбука")
        })
    }

    @Test func noSuccessOnTheWrongPlayer() async {
        let rig = await AstraVideoRig.make(.toolbar)
        let stub = StubProvider(turns: [
            .init(events: [astraTool("v", "play_video", #"{"query":"Mac"}"#), astraTool("r", "reply", #"{"text":"Готово"}"#), astraDone])
        ])
        rig.rt.useModel(provider: stub, speed: .fast, observesAfterActions: true)
        let result = await rig.rt.run(command: "Подбери мне что-нибудь посмотреть на YouTube в Brave")
        #expect(result.trace.status != .succeeded)
        #expect(!result.stepResults.contains { $0.detail == "player_verified" })
    }

    @Test func schemaAndScope() throws {
        let r = router()
        let library = try #require(r.library)
        let schema = try #require(ModelTools.all.first { $0.name == "play_video" })
        #expect(schema.schema.object?["properties"]?.object?.count == 1)
        let system = ModelPrompt.system(catalog: r.catalog, library: library)
        #expect(system.contains("A search query is yours to write, never the user's sentence."))
        for (phrase, json) in [
            ("только найди видео на YouTube", #"{"query":"Mac"}"#),
            ("включи ролик про Mac", #"{"query":"https://example.org"}"#),
            ("включи ролик про Mac", #"{"query":"найди видос в YouTube про Mac"}"#),
            ("включи ролик про Mac", #"{"query":"Mac","id":"other"}"#),
            ("включи ролик про Mac", #"{"query":"Windows"}"#),
            ("найди видео Mac и включи второй", #"{"query":"Mac"}"#),
            ("включи второе видео про Mac", #"{"query":"Mac"}"#),
            ("включи на YouTube третий ролик", #"{"query":"Mac"}"#),
            ("подбери видео на YouTube", #"{"query":true}"#),
            ("не включай видео", #"{"query":"Mac"}"#)
        ] {
            let mapper = ToolMapper(catalog: r.catalog, library: library, inputText: phrase)
            let call = ToolCall(id: "v", name: "play_video", input: try #require(JSONValue.parse(json)))
            #expect(mapper.map(call).error != nil, "\(phrase) \(json)")
        }
    }

    @Test func waitForTheSameResultOnALoadedPage() {
        var readiness = VideoResultReadiness()
        var page = BrowserObservation(document: AstraVideoRig.search, videoPageLoaded: false)
        let first = AstraVideoRig.first, second = AstraVideoRig.second
        var ready = [readiness.ready(id: first, page: page, at: .zero)]
        ready.append(readiness.ready(id: first, page: page, at: .seconds(1)))
        page.videoPageLoaded = true
        ready.append(readiness.ready(id: second, page: page, at: .seconds(2)))
        ready.append(readiness.ready(id: second, page: page, at: .milliseconds(2350)))
        page.document = AstraVideoRig.search + "book"
        page.videoPageLoaded = nil
        ready.append(readiness.ready(id: second, page: page, at: .seconds(3)))
        ready.append(readiness.ready(id: nil, page: page, at: .seconds(4)))
        ready.append(readiness.ready(id: second, page: page, at: .seconds(5)))
        ready.append(readiness.ready(id: second, page: page, at: .seconds(6)))
        #expect(ready == [false, false, false, true, false, false, false, true])
    }

    @Test func playbackMustAdvanceWhenTheTimelineIsAvailable() {
        var sample = PlayerTimeline()
        let readings: [Double?] = [0, 0, nil, 1, 0]
        let observed = readings.enumerated().map { sample.advanced(position: $0.element, at: .seconds($0.offset)) }
        #expect(observed == [false, false, false, true, false])
        var stream = PlayerTimeline()
        let states = [0, 300, 1250].map { stream.advanced(position: nil, at: .milliseconds($0)) }
        #expect(states == [false, false, true])
    }

    @Test func warmupIsSingleFlightAndResetsForNewProvider() async throws {
        let rig = await AstraVideoRig.make()
        for _ in 0..<6 { rig.rt.warmUp() }
        for _ in 0..<100 where rig.stub.warmUps == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(rig.stub.warmUps == 1)
        let next = StubProvider(turns: [])
        rig.rt.useModel(provider: next)
        rig.rt.warmUp()
        for _ in 0..<100 where next.warmUps == 0 { try await Task.sleep(for: .milliseconds(5)) }
        #expect(next.warmUps == 1)
        #expect(next.requests.isEmpty && rig.stub.requests.isEmpty)
    }
}
