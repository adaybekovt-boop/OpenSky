import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Голосовое обучение сценариям")
struct VoiceRoutineTests {
    private static let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
    private let store = RoutineStore(root: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    private let calls = CountingHandler(ops: ["win.action", "vol.change", "vol.set", "bright.set", "timer.start", "dnd.set", "appearance.set"])
    private let apps = Guarded<[String]>([])
    private let front = Guarded<FrontApp?>(nil)
    private let phrase = "Когда я говорю «фокус», открой Заметки, сделай звук потише и поставь таймер на 25 минут."

    private func make() async -> SkyDriveRuntime {
        let safari = AppEntry(bundleID: "com.apple.Safari", englishName: "Safari", localizedName: "Safari", aliases: ["Сафари"], appURL: URL(fileURLWithPath: "/fixtures/Safari.app"), urlSchemes: [], hasScriptingDictionary: false)
        let catalog = AppCatalog(entries: [safari, AppEntry(bundleID: "com.apple.Notes", englishName: "Notes", localizedName: "Заметки", aliases: ["Заметки"], appURL: URL(fileURLWithPath: "/fixtures/Notes.app"), urlSchemes: [], hasScriptingDictionary: false)])
        let runtime = SkyDriveRuntime(catalog: catalog, store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                                      library: Self.library, registry: OpRegistry(handlers: [LocalOps(), calls]), routineStore: store)
        let hand = await runtime.engine.urlHand
        hand.interceptor = { [apps] event in
            if case .openApp(let a) = event { apps.withLock { $0.append(a.bundleID) } }
            return true
        }
        front.withLock { $0 = nil }
        await runtime.engine.trackFixtureActivations(front)
        runtime.router.policy.simpleOnly = true
        return runtime
    }

    private func teach(_ runtime: SkyDriveRuntime, _ input: String, yes: Bool = true, excluding: Set<Int> = []) async throws -> (ConfirmationRequest, ExecutionOutcome) {
        let task = Task { await runtime.run(command: input) }
        defer { task.cancel() }
        for _ in 0..<300 {
            if runtime.broker.pending != nil { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        let card = try #require(runtime.broker.pending, "\(input)")
        runtime.broker.setUnticked(excluding)
        #expect(runtime.broker.handleSpoken(yes ? "да" : "нет", spoken: true))
        return (card, await task.value)
    }

    @Test func learnConfirmUseAndReload() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        let (card, saved) = try await teach(rt, phrase)
        #expect(card.selectable && card.items.count == 3 && card.items[1].contains("-10") && card.items[2].contains("25"))
        #expect(saved.trace.status == .succeeded && saved.trace.modelCalls == 0)
        #expect(calls.count == 0 && apps.withLock { $0.isEmpty })
        #expect(store.load().first?.steps.map(\.value) == ["com.apple.Notes","-10","1500"])
        let preview = await rt.run(command: "Что делает сценарий фокус?")
        #expect(preview.reply?.contains("25") == true && calls.count == 0)
        let outcome = await rt.run(command: "Фокус!")
        #expect(outcome.trace.status == .succeeded && outcome.trace.modelCalls == 0)
        #expect(outcome.plan?.steps.map(\.dependsOn) == [[],["s1"],["s2"]])
        #expect(calls.performed == [OpCall("vol.change", ["delta":"-10"]), OpCall("timer.start", ["seconds":"1500"])])
        let reopened = await make()
        _ = await reopened.run(command: "запусти сценарий фокус")
        #expect(calls.count == 4 && apps.withLock { $0.count } == 2)
        #expect(await reopened.run(command: "покажи мои сценарии").reply?.contains("фокус") == true)
    }

    @Test func declineDryRunAndStop() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        let (_, rejected) = try await teach(rt, phrase, yes: false)
        #expect(rejected.trace.status == .cancelled && store.load().isEmpty && calls.count == 0)
        await rt.setDryRun(true, persist: false)
        let dry = await rt.run(command: phrase)
        #expect(dry.trace.status == .succeeded && store.load().isEmpty && calls.count == 0)
        await rt.setDryRun(false, persist: false)
        let task = Task { await rt.run(command: phrase) }
        for _ in 0..<300 where rt.broker.pending == nil { try await Task.sleep(for: .milliseconds(5)) }
        await rt.engine.stop()
        let stopped = await task.value
        #expect(stopped.trace.status == .cancelled && store.load().isEmpty && apps.withLock { $0.isEmpty })
    }

    @Test func conversationalLearningReplacementAndExclusions() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        let question = await rt.run(command: "Запомни сценарий глубокая работа")
        #expect(question.reply?.contains("Что делать") == true)
        #expect(rt.awaitingRoutineSteps)
        #expect(!rt.wantsUndo("отмени"))
        let (_, saved) = try await teach(rt, "Открой заметки и включи тёмную тему и яркость на 35 процентов", excluding: [1])
        #expect(saved.trace.status == .succeeded)
        let first = try #require(store.load().first)
        #expect(first.steps.map(\.kind) == [.openApp,.brightness])
        let (card, _) = try await teach(rt, "Когда я скажу глубокая работа то поставь таймер на полчаса", yes: false)
        #expect(card.action.contains("Заменить") && store.load() == [first])
        _ = try await teach(rt, "Измени сценарий глубокая работа, включи не беспокоить и громкость на двадцать")
        #expect(store.load().count == 1 && store.load().first?.id == first.id)
        #expect(store.load().first?.steps.map(\.value) == ["on", "20"])
        #expect(calls.count == 0)
    }

    @Test func neverSaveOrExecutePartialInstructions() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        for line in ["Когда я говорю тест открой заметки и отправь сообщение",
                     "Запомни сценарий опасный, открой Заметки и удали файл",
                     "Когда я говорю стоп, открой Заметки",
                     "Когда я говорю тема, открой неизвестное приложение",
                     "Запомни команду урок, поставь таймер на 25 минут и не открывай почту"] {
            let result = await rt.run(command: line)
            #expect(result.plan?.routeName == "dialogue.routine", "\(line)")
            #expect(store.load().isEmpty && calls.count == 0 && apps.withLock { $0.isEmpty })
        }
    }

    @Test func spokenRedirectStaysLocalAndRespectsLaterStop() async throws {
        let rt = await make()
        for raw in ["Открой Сафари", "открой заметки и сделай звук погромче",
                    "напиши нет лучше открой Сафари", "Нет, лучше отправь сообщение",
                    "Нет, лучше открой заметки и удали всё", "Нет, лучше открой неизвестное",
                    "Нет, лучше открой https://example.org", "нет, лучше не открывай Safari"] {
            #expect(VoiceSessionController.redirectPlan(raw, runtime: rt) == nil, "\(raw)")
        }
        let app = try #require(VoiceSessionController.redirectPlan("Скай, нет, лучше открой Сафари.", runtime: rt))
        let volume = try #require(VoiceSessionController.redirectPlan("Нет, лучше сделай потише.", runtime: rt))
        let expected = await rt.engine.stopEpoch + 1
        await rt.stop()
        let result = await rt.engine.executeRedirect(app, afterStop: expected, vadMs: 450, asrMs: 12)
        #expect(result?.trace.status == .succeeded && result?.trace.modelCalls == 0)
        #expect(apps.withLock { $0 } == ["com.apple.Safari"])
        await rt.stop()
        let stale = await rt.engine.executeRedirect(volume, afterStop: expected, vadMs: 450, asrMs: 12)
        #expect(stale == nil && calls.count == 0)
    }

    @Test func compoundCommandKeepsMatchingEarlyLaunch() async throws {
        let rt = await make()
        let app = try #require(rt.catalog.entries.first { $0.bundleID == "com.apple.Notes" })
        let early = SpeculativeRecord(kind: .openApp(app), revision: 1, startedAt: .now, finishedAt: .now,
                                      ok: true, summary: "fixture", launchedApp: true, result: nil)
        let outcome = await rt.run(command: "Скай, открой заметки и сделай звук потише",
                                   voice: .init(vadPauseMs: 352, asrMs: 22),
                                   speculation: SpeculationReport(records: [early]))
        #expect(outcome.trace.status == .succeeded)
        #expect(outcome.trace.events.contains { $0.stage == .speculativeReused })
        #expect(!outcome.trace.events.contains { $0.stage == .speculativeUndone })
        #expect(calls.performed == [OpCall("vol.change", ["delta":"-10"])])
    }

    @Test func previewIsPureAndUnderstandsSavedPhrases() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        _ = try await teach(rt, phrase)
        let before = store.load()
        for words in ["Фокус.", "Скай, фокус на 40 минут", "Давай фокус без таймера"] {
            let plan = try #require(rt.previewSpeech(words))
            #expect(plan.routeName.hasPrefix(RoutineCompiler.idPrefix))
            #expect(EndpointPolicy.kind(text: words, plan: plan) == .recognized)
        }
        #expect(apps.withLock { $0.isEmpty })
        #expect(store.load() == before && calls.count == 0)
    }

    @Test func compoundActionWithoutRecording() async {
        let rt = await make()
        let r = await rt.run(command: "Открой заметки, сделай звук потише и поставь таймер на двадцать пять минут")
        #expect(r.trace.status == .succeeded && r.trace.modelCalls == 0)
        #expect(calls.performed.last?["seconds"] == "1500" && apps.withLock { $0.count } == 1)
        #expect(store.load().isEmpty)
    }

    @Test func learnFromCompletedActionsOnly() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        _ = await rt.run(command: "Открой заметки")
        _ = await rt.run(command: "Сделай немного тише")
        let (review, outcome) = try await teach(rt, "Запомни последние две команды как Чтение")
        #expect(review.items.count == 2 && outcome.trace.status == .succeeded)
        #expect(store.load().first?.steps.map(\.kind) == [.openApp,.volumeDelta])
        #expect(apps.withLock { $0.count } == 1 && calls.count == 1)
        front.withLock { $0 = FrontApp(pid: 13, bundleID: "com.apple.Safari", name: "Safari") }
        let replay = await rt.run(command: "чтение")
        #expect(replay.trace.status == .succeeded && front.withLock { $0?.bundleID } == "com.apple.Notes")
        #expect(apps.withLock { $0.count } == 2 && calls.count == 2)
        _ = await rt.run(command: "Сколько будет 5 плюс 5?")
        let refused = await rt.run(command: "Запомни это как личное")
        #expect(refused.reply?.contains("Не могу повторить") == true && store.load().count == 1)
        _ = await rt.run(command: "Открой заметки")
        await rt.clearAllHistory()
        let cleared = await rt.run(command: "Запомни это как моё")
        #expect(cleared.reply?.contains("Не могу повторить") == true)
    }

    @Test func guidedLearningWithAddresses() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        let intro = await rt.run(command: "Эй, Скайдайв, научись новой команде")
        #expect(intro.reply?.contains("назвать") == true && rt.awaitingRoutineSteps)
        let name = await rt.run(command: "Пусть будет Чтение")
        #expect(name.reply?.contains("чтение") == true && rt.awaitingRoutineSteps)
        let (_, saved) = try await teach(rt, "Открой заметки и сделай звук потише")
        #expect(saved.trace.status == .succeeded && calls.count == 0)
        let run = await rt.run(command: "Скай, чтение!")
        #expect(run.trace.status == .succeeded && calls.count == 1)
        #expect(SpeechTextProcessor.withoutAddress("Напечатай Скай, привет") == "Напечатай Скай, привет")
        #expect(SpeechTextProcessor.withoutAddress("Скайп открой") == "Скайп открой")
    }

    @Test func temporaryAndPermanentChangesAreDistinct() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        _ = try await teach(rt, phrase)
        _ = await rt.run(command: "Фокус на сорок минут")
        #expect(calls.performed.last?["seconds"] == "2400")
        _ = await rt.run(command: "Давай фокус без таймера")
        #expect(calls.performed.last?.name == "vol.change")
        #expect(store.load().first?.steps.last?.value == "1500")
        let (preview, _) = try await teach(rt, "Поменяй в сценарии фокус таймер на полчаса")
        #expect(preview.items.count == 3 && preview.items[2].contains("30"))
        let (spoken, _) = try await teach(rt, "Поменяй сценарий фокус таймер на десять минут")
        #expect(spoken.items.count == 3 && store.load().first?.steps.first(where: { $0.kind == .timer })?.value == "600")
        _ = try await teach(rt, "Измени сценарий фокус таймер на полчаса")
        #expect(store.load().first?.steps.count == 3)
        _ = try await teach(rt, "Добавь в сценарий фокус яркость на 40 процентов")
        let final = await rt.run(command: "Запусти сценарий фокус")
        #expect(final.plan?.steps.count == 4)
        #expect(calls.performed.suffix(2).map(\.name) == ["timer.start", "bright.set"])
        #expect(store.load().first?.steps.first(where: { $0.kind == .timer })?.value == "1800")
        #expect(rt.availableRoutines.count == 1)
    }

    @Test func twoAppsSideBySide() async throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let rt = await make()
        let direct = await rt.run(command: "Открой Сафари слева, а заметки справа")
        #expect(direct.trace.status == .succeeded && direct.trace.modelCalls == 0)
        #expect(direct.plan?.steps.map(\.dependsOn) == [[],["s1"],["s2"],["s3"]])
        #expect(calls.performed.map { $0["action"] } == ["left","right"])
        #expect(calls.performed.map { $0["app"] } == ["com.apple.Safari","com.apple.Notes"])
        let (card, _) = try await teach(rt, "Когда я говорю учеба, расположи заметки и Safari рядом и поставь таймер на полчаса")
        #expect(card.items.count == 3 && card.items[0].contains("слева"))
        #expect(calls.count == 2)
        let saved = await rt.run(command: "Учёба")
        #expect(saved.trace.status == .succeeded && saved.plan?.steps.count == 5)
        #expect(calls.performed.last?["seconds"] == "1800")
    }

    @Test func oddDisplaysAndUndoTimerIsolation() {
        let screen = CGRect(x: -1501, y: 50, width: 1501, height: 841)
        let a = UIOps.half("left", inside: screen), b = UIOps.half("right", inside: screen)
        #expect(a.maxX == b.minX && a.union(b) == screen && a.intersection(b).isEmpty)
        #if os(macOS)
        #expect(!a.intersects(b))
        #endif
        #expect(!UIOps.closeEnough(a, b))
        let timers = TimerCenter()
        let existing = timers.start(seconds: 300, label: "чужой", events: nil)
        let fresh = timers.start(seconds: 600, label: "мой", events: nil)
        #expect(timers.cancel(fresh) && !timers.cancel(fresh))
        #expect(timers.status().count == 1 && timers.status()[0].hasPrefix("чужой"))
        #expect(timers.cancel(existing))
    }

    @Test func protectExistingRoutinesFromStaleOrCorruptWrites() throws {
        defer { try? FileManager.default.removeItem(at: store.root) }
        let routine = UserRoutine(phrase: "work", steps: [RoutineStep(kind: .volume, value: "20")])
        try store.save([routine])
        #expect(throws: (any Error).self) { try store.save([], replacing: []) }
        #expect(store.load() == [routine])
        let corrupt = Data("not-json".utf8)
        try corrupt.write(to: store.listURL)
        #expect(throws: (any Error).self) { try store.insert(routine, replacing: nil) }
        #expect(try Data(contentsOf: store.listURL) == corrupt)
    }
}
