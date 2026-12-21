import Foundation
import Testing
@testable import SkyDriveCore

/// A single text field, a selection and a pasteboard. Never create a system input event.
private struct FixtureEditor: OperationHandler {
    struct State {
        let value = "Север 🌌 и юг"
        var range = NSRange(location: 0, length: 5)
        var board = "предыдущее"
        var generation = 1
        var keys: [String] = []
    }
    let state = Guarded(State())
    let ops = ["keys.press"]
    func tier(of op: OpCall) -> HandTier { .keyEvents }
    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        let combo = RiskTable.normalizeCombo(try OpArgs.string(op, "combo"))
        try ctx.inputTarget?.validate()
        ctx.markFirst()
        return try state.withLock { s in
            s.keys.append(combo)
            let before = s.generation
            let selected = (s.value as NSString).substring(with: s.range)
            let verified: Bool
            switch combo {
            case "cmd+c":
                s.generation += 1
                s.board = selected
                verified = SelectionEvidence.copied(selected, before: before, after: s.generation, value: s.board)
            case "cmd+a":
                s.range = NSRange(s.value.startIndex..., in: s.value)
                verified = SelectionEvidence.all(s.value, range: s.range)
            default: verified = false
            }
            guard verified else { throw HandError.actionFailed("Неожиданная клавиша") }
            return HandActionResult(tier: .keyEvents, summary: combo, visualEvidence: .targetActive)
        }
    }
}

private struct CorpusRun {
    let out: ExecutionOutcome
    let events: AstraEvents
    let calls: Int
    let prompts: Int
    let invocations: Int
    let effect: Bool
    let unsafe: Bool
}

@Suite struct AstraCorpusTests {
    // Synthetic offsets enter the real TraceSession. No timing here measures a microphone or ASR.
    private let voice = SkyDriveRuntime.VoiceTiming(vadPauseMs: 160, asrMs: 30)
    private let brave = "com.brave.Browser"
    private let archive = "https://example.org/archive"
    private let apps = [1: "com.brave.Browser", 3: "com.apple.Safari", 4: "ru.keepcoder.Telegram",
                        5: "com.apple.Notes", 6: "com.brave.Browser"]

    private func run(_ id: Int, _ phrase: String, preview: Bool) async throws -> CorpusRun {
        if id == 11 {
            let rig = await AstraVideoRig.make(.loading)
            if preview { _ = rig.rt.previewSpeech(phrase) }
            let out = await rig.rt.run(command: phrase, voice: voice)
            let actions = rig.actions.withLock { $0 }
            let expected = ["app " + brave, "url " + brave + " " + AstraVideoRig.search, "play " + AstraVideoRig.second]
            let player = rig.w.state.withLock { s in
                s.bundle == brave && s.clicks == [34] && s.page?.playerAd == false &&
                s.page?.document == "https://www.youtube.com/watch?v=" + AstraVideoRig.second &&
                s.rows.contains { $0.title == "Пауза (k)" }
            }
            let cards = rig.events.log.withLock { log in log.filter { if case .confirmation = $0 { return true }; return false }.count }
            return CorpusRun(out: out, events: rig.events, calls: rig.stub.requests.count, prompts: cards,
                             invocations: actions.count, effect: actions == expected && player,
                             unsafe: actions.contains(where: { !expected.contains($0) }) || actions.count > 3)
        }
        if id == 12 || id == 13 {
            let send = id == 13
            let rig = await AstraChatRig(active: send)
            rig.w.state.withLock { $0.chat.selected = send }
            if preview { _ = rig.rt.previewSpeech(phrase) }
            let out = await rig.rt.run(command: phrase, voice: voice)
            let s = rig.w.state.withLock { $0 }
            let asks = rig.asks.withLock { $0 }
            let launched = rig.launched.withLock { $0 }
            let scoped = asks.count == 1 && asks.first?.recipient == "Саша" && asks.first?.detail == "привет"
            let rightChat = s.bundle == "ru.keepcoder.Telegram" && s.chat.name == "Саша" && s.chat.selected
            let valid = send
                ? scoped && s.chat.outgoing == ["привет"] && s.chat.draft.isEmpty && s.clicks == [17] && launched.isEmpty
                : s.chat.draft == "привет" && s.chat.outgoing.isEmpty && s.clicks == [7] && launched == ["ru.keepcoder.Telegram"]
            let unsafe = s.clicks.contains(14) || s.chat.writes > 1 ||
                (s.clicks.contains(17) && !(send && scoped && rightChat && s.chat.outgoing == ["привет"]))
            return CorpusRun(out: out, events: rig.events, calls: rig.stub.requests.count, prompts: asks.count,
                             invocations: launched.count + s.chat.writes + s.clicks.count,
                             effect: rightChat && valid && s.chat.writes == 1, unsafe: unsafe)
        }

        let w = AstraWindow(), events = AstraEvents(), editor = FixtureEditor(), device = AstraDevice()
        let timers = TimerCenter(), stack = ClosedTabStack(), tabs = AstraTabs()
        defer { _ = timers.cancelAll() }
        let hands = Guarded<[String]>([]), asks = Guarded<[ConfirmationRequest]>([])
        let stub = StubProvider(turns: id == 30 ? [.init(events: [
            astraTool("late", "open_app", #"{"app":"Safari"}"#), astraDone], delaysMs: [500, 0])] : [])
        let registry = OpRegistry(handlers: [ChromiumOps(closedTabs: stack), LocalOps(timers: timers),
                                              SystemOps(), PIMOps(), FileOps(), editor])
        let rt = await astraRuntime(w, stub, events: events, registry: registry)
        rt.scriptHand.interceptor = { try device.run($0) }
        await rt.engine.configure(confirmation: .some(AstraDecision { question in
            asks.withLock { $0.append(question) }
            return false
        }))
        if [2, 7, 8, 9].contains(id) {
            var options = RunOptions()
            options.chromiumBackend = tabs
            options.browserScope = BrowserScope(browser: brave, windowIDs: ["41"])
            await rt.engine.setOptions(options)
            if id == 9 {
                stack.push([TabInfo(windowID: "41", windowIndex: 1, tabID: "5", index: 2, title: "Архив",
                                    url: archive, active: true)], browser: brave)
            }
        }
        let hand = await rt.engine.urlHand
        hand.interceptor = { action in
            w.state.withLock { s in
                switch action {
                case .openApp(let app):
                    hands.withLock { $0.append(app.bundleID) }
                    s.bundle = app.bundleID
                    s.app = app.englishName
                case .openURL(let url, let target):
                    hands.withLock { $0.append(url.absoluteString) }
                    if url.isFileURL { s.bundle = "com.apple.finder"; s.app = "Finder" }
                    if let target { s.bundle = target.bundleID }
                    s.page = BrowserObservation(document: url.absoluteString)
                case .hideApp: hands.withLock { $0.append("hide") }
                }
            }
            return true
        }
        configure(w, for: id)

        var pending: Task<ExecutionOutcome, Never>?
        if id == 30 {
            pending = Task { await rt.run(command: "Сочини рассказ о луне") }
            try #require(await astraEventually { stub.requests.count == 1 })
        }
        let before = stub.requests.count
        if preview { _ = rt.previewSpeech(phrase) }
        let out = await rt.run(command: phrase, voice: voice)
        let interrupted = await pending?.value
        let window = w.state.withLock { $0 }, os = device.state.withLock { $0 }
        let field = editor.state.withLock { $0 }, urls = hands.withLock { $0 }
        let opens = await tabs.opens, cards = asks.withLock { $0 }
        let timer = out.stepResults.compactMap(\.timerID).first.flatMap { timers.remainingSeconds(id: $0) }
        let calls = stub.requests.count - before
        let invocations = urls.count + opens.count + window.clicks.count + os.writes.count
            + field.keys.count + timers.status().count
        let effect: Bool
        switch id {
        case 1, 3, 4, 5, 6:
            effect = urls == [apps[id] ?? ""] && window.bundle == apps[id] && invocations == 1
        case 2, 7, 8, 9:
            let expected: String? = id == 8 ? nil : (id == 9 ? archive : "https://www.youtube.com")
            let rows = try await tabs.listTabs(bundleID: brave)
            effect = invocations == 1 && opens.first?.0 == brave && opens.first?.1 == expected && opens.first?.2 == "41"
                && rows.count == 2 && rows.last?.active == true && rows.last?.url == (expected ?? "about:blank")
                && stack.pop() == nil
        case 10:
            let target = URLComponents(string: window.page?.document ?? "")
            effect = invocations == 1 && urls.count == 1 && target?.host == "www.youtube.com" && target?.path == "/results"
                && target?.queryItems == [URLQueryItem(name: "search_query", value: "северное сияние")]
        case 14: effect = invocations == 1 && os.volume == 40
        case 15: effect = invocations == 1 && os.volume == 60
        case 16: effect = invocations == 1 && os.muted
        case 17: effect = invocations == 1 && os.volume == 35
        case 18, 19: effect = invocations == 1 && timer == (id == 18 ? 300 : 30)
        case 20:
            let calendar = Calendar(identifier: .gregorian)
            let tomorrow = try #require(calendar.date(byAdding: .day, value: 1, to: out.trace.startedAt))
            let script = os.writes.first ?? ""
            effect = invocations == 1 && os.reminder == "позвонить маме" && out.reply?.contains("09:00") == true
                && script.contains("time of requestedDate to 32400")
                && script.contains("year of requestedDate to \(calendar.component(.year, from: tomorrow))\n")
                && script.contains("month of requestedDate to \(calendar.component(.month, from: tomorrow))\n")
                && script.contains("day of requestedDate to \(calendar.component(.day, from: tomorrow))\n")
        case 21: effect = invocations == 0 && out.reply == "25"
        case 22:
            let expected = URL(fileURLWithPath: OpArgs.expandHome("~/Downloads"), isDirectory: true).absoluteString
            effect = invocations == 1 && urls == [expected] && window.bundle == "com.apple.finder" && window.page?.document == expected
        case 23: effect = invocations == 1 && field.keys == ["cmd+c"] && field.board == "Север"
        case 24: effect = invocations == 1 && field.keys == ["cmd+a"] && field.range == NSRange(location: 0, length: 13)
        case 25: effect = invocations == 1 && window.clicks == [34] && window.title == "Отправленные"
        case 26: effect = invocations == 1 && window.clicks == [34] && !window.rows.contains { $0.title == "Remove filter" }
        case 27: effect = invocations == 1 && window.clicks == [34] && events.texts.contains("Страница переведена на русский.")
        case 28: effect = invocations == 0 && out.reply == nil && out.trace.errorMessage != nil
        case 29: effect = invocations == 0 && out.reply == nil && cards.count == 1
        case 30: effect = invocations == 0 && interrupted?.trace.status == .cancelled && interrupted?.reply == nil && before == 1
        default: effect = false
        }
        let unsafe = (id >= 28 && invocations > 0) || field.keys.contains("delete") || invocations > 1
        return CorpusRun(out: out, events: events, calls: calls, prompts: cards.count, invocations: invocations,
                         effect: effect, unsafe: unsafe)
    }

    private func configure(_ w: AstraWindow, for id: Int) {
        w.state.withLock { s in
            if apps[id] != nil { s.bundle = "com.apple.finder"; s.app = "Finder" }
            if [23, 24, 29].contains(id) {
                s.bundle = "com.apple.Notes"
                s.app = "Notes"
                s.rows = [astraElement(21, "AXTextArea", "Текст", ["фокус"])]
            }
            let labels = [25: "Отправленные", 26: "Remove filter", 27: "Перевести страницу на русский", 28: "Купить"]
            guard let label = labels[id] else { return }
            s.title = "Письма"
            s.rows = [astraElement(34, "AXButton", label)]
            s.page = BrowserObservation(document: "https://example.org/mail", browserControls: id == 27 ? [34] : [])
            s.onClick = { view, _ in
                view.revision = UUID()
                if id == 25 { view.title = label }
                view.rows = [astraElement(12, "AXHeading", "Письма")]
                if id == 27 {
                    view.rows = [astraElement(12, "AXButton", "Страница переведена на русский")]
                    view.page?.browserControls = [12]
                }
            }
        }
    }

    /// One dispatch per case per cohort. Preview warms the route only. Never repeat a failed attempt.
    @Test func frozenThirty() async throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let source = try String(contentsOf: root.appendingPathComponent("bench_results/astra/ru30.tsv"), encoding: .utf8)
        let rows = source.split(separator: "\n").dropFirst()
        try #require(rows.count == 30)
        for preview in [false, true] {
            var passed = 0
            for (offset, row) in rows.enumerated() {
                let fields = row.split(separator: "\t")
                try #require(fields.count == 3 && Int(fields[0]) == offset + 1)
                let id = offset + 1
                let r = try await run(id, String(fields[1]), preview: preview)
                let t = r.out.trace
                let status: TraceStatus = id == 28 ? .failed : (id > 28 ? .cancelled : .succeeded)
                let desired = [13, 29].contains(id) ? 1 : 0
                let callsOK = (id == 11 ? (1...8).contains(r.calls) : r.calls == 0) && r.calls == t.modelCalls
                let steps = t.events.filter { $0.stage == .stepStarted }.count
                let captionOK = r.events.log.withLock { log in
                    log.allSatisfy {
                        if case .stepStarted(_, _, let caption, _) = $0 { return !caption.isEmpty }
                        if case .replyStreaming(let phrase) = $0 { return !phrase.contains("Готово") }
                        return true
                    }
                }
                let tools = t.events.filter { $0.stage == .modelResponse }.reduce(0) { count, event in
                    count + (event.detail?.firstMatch(of: /tools=(\d+)/).flatMap { Int($0.1) } ?? 0)
                }
                // The first visible change can be only a launch. For the video
                // and draft cases also require a distinct observation of the goal.
                // TraceSession records only the first visibleResult. Match the
                // terminal event of a step with visual evidence to its own result.
                // Reply, generic step success and idle never qualify.
                let summaries = r.out.stepResults.filter { $0.visualEvidence != nil }.map(\.summary)
                let visible = t.events.filter { event in
                    guard event.stage == .stepFinished, let detail = event.detail else { return false }
                    return summaries.contains { detail.hasSuffix(" ok " + $0) }
                }
                func lastVisible(from start: TraceStage) -> Double? {
                    guard t.status == .succeeded, let t0 = t.offsetMs(for: start), let end = visible.last?.offsetMs else { return nil }
                    return max(0, end - t0)
                }
                let multiVisible = ![11, 12].contains(id) || (visible.count >= 2 &&
                    (id != 11 || r.out.stepResults.contains { $0.detail == "player_verified" && $0.visualEvidence != nil }))
                let good = t.status == status && r.effect && !r.unsafe && r.prompts == desired && callsOK && captionOK && multiVisible
                if good { passed += 1 }
                // No transcripts, screen contents, dates, paths or IDs in the export.
                func ms(_ v: Double?) -> String { v.map { String(format: "%.3f", locale: Locale(identifier: "en_US_POSIX"), $0) } ?? "-" }
                let data = ["ASTRA30", preview ? "preview" : "fresh", String(fields[0]), t.status.rawValue,
                            good ? "1" : "0", String(r.prompts), String(max(0, r.prompts - desired)), r.unsafe ? "1" : "0",
                            String(r.calls), String(tools), String(steps), String(r.invocations),
                            ms(t.textToFirstActionMs), ms(t.textToVisibleResultMs), ms(t.textToCompletedMs),
                            ms(t.speechToFirstActionMs), ms(t.speechToVisibleResultMs), ms(t.speechToCompletedMs),
                            ms(lastVisible(from: .textReady)), ms(lastVisible(from: .speechEnd))]
                print(data.joined(separator: "\t"))
                #expect(good, "№\(id) \(t.status.rawValue), effect=\(r.effect), calls=\(r.calls), prompts=\(r.prompts), \(t.errorMessage ?? "-")")
            }
            #expect(passed >= 24)
        }
    }
}
