import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Разговорные команды и продолжения без побочных эффектов")
struct VoiceUnderstandingTests {
    static let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
    private func runtime(_ handlers: [any OperationHandler]) -> SkyDriveRuntime {
        SkyDriveRuntime(catalog: AppCatalog(entries: []), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                        library: Self.library, registry: OpRegistry(handlers: handlers))
    }

    @Test func addressAndSpokenFillers() async throws {
        let rt = runtime([LocalOps()])
        for phrase in ["Скай.", "Эй, Скай!", "Скай Дайв", "Skydive"] {
            #expect(SpeechTextProcessor.withoutAddress(phrase) == phrase)
            #expect(rt.previewSpeech(phrase) == nil)
            let wake = await rt.run(command: phrase)
            #expect(wake.reply == "Слушаю" && wake.trace.modelCalls == 0, "\(phrase)")
        }
        for phrase in ["Слышь, чёть громковато.", "Чё-то громковато", "Чот громковато"] {
            let plan = try #require(rt.previewSpeech(phrase))
            #expect(plan.routeName == "vol.down")
        }
        #expect(!SpeechTextProcessor.isAddressOnly("Открой Скай"))
    }

    @Test func spokenDatesAndTimes() throws {
        for (phrase,h,m) in [("9 утра, напомни мне позвонить маме.",9,0), ("Напомни, завтра в 9 позвонить маме.",9,0), ("Напомни в девять вечера позвонить маме",21,0),
                              ("Напомни, в 18:30 позвонить маме.",18,30), ("напомни позвонить маме завтра в полдевятого",8,30),
                              ("напомни в восемнадцать тридцать позвонить маме",18,30)] {
            let p = try #require(SpokenReminder.plan(phrase))
            guard case .op(let op) = p.steps.first?.action else { Issue.record("no operation"); continue }
            #expect(op.name == "reminders.add" && op["hour"] == "\(h)" && op["minute"] == "\(m)" && op["text"] == "позвонить маме", "\(phrase)")
        }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let cal = Calendar.current
        let due = try #require(SpokenReminder.due(OpCall("reminders.add", ["day":"tomorrow","hour":"9","minute":"30"]), now: now))
        #expect(cal.component(.hour, from: due) == 9 && cal.component(.minute, from: due) == 30)
        #expect(cal.isDate(due, inSameDayAs: cal.date(byAdding: .day, value: 1, to: now)!))
    }

    @Test func clarifyOrCancel() async throws {
        for answer in ["в девять", "В9.", "9:00", "девять утра"] {
            let writes = CountingHandler(ops: ["reminders.add","weather.get"])
            let rt = runtime([LocalOps(),writes])
            _ = await rt.run(command: "Погода завтра")
            _ = await rt.run(command: "Тогда напомни утром взять очки")
            #expect(writes.count == 1)
            _ = await rt.run(command: answer)
            #expect(writes.count == 2)
            #expect(writes.performed.last?["hour"] == "9" && writes.performed.last?["day"] == "tomorrow")
            _ = await rt.run(command: "Напомни утром взять очки")
            _ = await rt.run(command: "Отбой")
            _ = await rt.run(command: "В девять")
            #expect(writes.count == 2)
        }
    }

    @Test func dateAndTopicOverrides() async {
        let reads = CountingHandler(ops: ["weather.get","schedule.read"])
        let rt = runtime([reads])
        for s in ["Какая погода завтра в Москве?", "А сегодня вечером.", "А в Алматы?", "А завтра по планам?", "А свободное время?"] {
            _ = await rt.run(command: s)
        }
        #expect(reads.performed.map { $0["day"] } == ["tomorrow","today","today","tomorrow","tomorrow"])
        #expect(reads.performed.map { $0["part"] } == ["all","evening","evening",nil,nil])
        #expect(reads.performed.last?["mode"] == "free")
        for s in ["Покажи погоду на неделю.", "Дождь будет завтра.", "Мне брать зонт завтра.", "Что у меня по планам завтра?", "Когда я завтра свободен?"] {
            _ = await rt.run(command: s)
        }
        #expect(reads.performed.suffix(5).map { $0["day"] } == ["week","tomorrow","tomorrow","tomorrow","tomorrow"])
    }

    @Test func storiesAndQuestionsAreNotWrites() async {
        let writes = CountingHandler(ops: ["vol.mute","reminders.add","vol.change"])
        let rt = runtime([LocalOps(),writes])
        for s in ["Вчера случайно нажал \"выключи звук.", "Не выключай звук.", "Напомни мне что я только что говорил про отпуск", "Не надо выключать звук"] {
            _ = await rt.run(command: s)
        }
        #expect(writes.count == 0)
        for s in ["Потише.", "Ещё чуть-чуть.", "Чуть погромче."] { _ = await rt.run(command: s) }
        #expect(writes.performed.map { $0["delta"] } == ["-10","-5","5"])
    }

    @Test func onlyTheLastTimerChanges() async throws {
        let rt = runtime([LocalOps()])
        let before = TimerCenter.shared.status().count
        let a = await rt.run(command: "Поставь таймер на 5 минут.")
        let old = try #require(a.stepResults.last?.timerID)
        let b = await rt.run(command: "Нет, на 10.")
        let id = try #require(b.stepResults.last?.timerID)
        #expect(id != old)
        #expect(TimerCenter.shared.status().count == before + 1)
        #expect(TimerCenter.shared.adjust(id: old, seconds: 90, events: nil) == nil)
        guard case .op(let op)? = b.plan?.steps.first?.action else { Issue.record("no timer"); return }
        #expect(op["seconds"] == "600")
        let c = await rt.run(command: "Продли его ещё на пять минут")
        let longer = try #require(c.stepResults.last?.timerID)
        let left = try #require(TimerCenter.shared.remainingSeconds(id: longer))
        #expect((895...900).contains(left))
        let undone = await rt.run(command: "Отмени")
        #expect(undone.trace.status == .succeeded)
        #expect(TimerCenter.shared.remainingSeconds(id: longer) == nil && TimerCenter.shared.status().count == before)
        _ = TimerCenter.shared.cancel(longer)
    }

    @Test func correctionsAndFiles() throws {
        guard case .corrected(_, let resolved, _) = SpeechTextProcessor.resolveSelfCorrection("Открой Telegram. Нет, лучше Сафари.") else {
            Issue.record("correction missing"); return
        }
        #expect(resolved.lowercased() == "открой сафари")
        let r = CommandRouter(catalog: AppCatalog(entries: []), library: Self.library)
        let p = try #require(r.route("Найди тот документ, который я вчера делал."))
        guard case .op(let op) = p.steps.first?.action else { Issue.record("missing query"); return }
        #expect(op["recent_days"] == "1" && op["period"] == "yesterday")
        #expect(FollowUpResolver.resolveCityName("девять", tables: Self.library.tables) == nil)
        #expect(FollowUpResolver.resolveCityName("английском", tables: Self.library.tables) == nil)
    }

    @Test func undoLevelSeries() {
        let undo = UndoCenter()
        func entry(_ n: Int) -> UndoRecord { UndoRecord(title: "Volume", inverse: [OpCall("vol.set", ["value":"\(n)"])]) }
        undo.record(steps: [entry(75)])
        undo.record(steps: [entry(65)], continuingLevel: true)
        #expect(undo.count == 1 && undo.latest?.inverse.first?["value"] == "75")
        undo.record(steps: [entry(60)])
        #expect(undo.count == 2)
    }

    @Test func colloquialAndBoundaries() throws {
        let router = CommandRouter(catalog: AppCatalog(entries: []), library: Self.library)
        let timer = try #require(router.route("Таймер на пять"))
        #expect(timer.routeName == "timer.start")
        #expect(EndpointPolicy.kind(text: "Таймер на пять", plan: timer) == .normal)
        let note = try #require(router.route("Напомни утром взять зонт"))
        #expect(EndpointPolicy.kind(text: "Напомни утром взять зонт", plan: note) == .extended)
        #expect(SpokenReminder.clock("24:65", period: nil) == nil)
        #expect(SpokenReminder.clock("18:60", period: nil) == nil)
        #expect(SpokenReminder.clock("18:30", period: nil)?.1 == 30)
        #expect(WeatherLocation.defaultCity(profile: UserProfile(enabled: false, homeCity: "Алматы"), timeZoneID: "Europe/Moscow") == "Москва")
    }

    @Test func reminderCanAskForMissingSubject() async {
        let reminders = CountingHandler(ops: ["reminders.add"])
        let rt = runtime([LocalOps(), reminders])
        let q = await rt.run(command: "Напомни завтра в восемь утра")
        #expect(q.reply == "О чём напомнить?" && reminders.count == 0)
        _ = await rt.run(command: "Забрать посылку.")
        #expect(reminders.performed.first?["text"] == "Забрать посылку")
        #expect(reminders.performed.first?["hour"] == "8" && reminders.performed.first?["day"] == "tomorrow")
        _ = await rt.run(command: "Напомни завтра в восемь утра")
        _ = await rt.run(command: "Который час?")
        #expect(reminders.count == 1)
    }

    @Test func calendarTimesAreNeverGuessed() async throws {
        let events = CountingHandler(ops: ["calendar.new_event", "dnd.set", "schedule.read"])
        let rt = runtime([LocalOps(), events])
        let p = await rt.run(command: "Назначь встречу с Анной на завтра в три дня на полчаса")
        #expect(p.trace.status == .succeeded)
        let op = try #require(events.performed.last)
        #expect(op.name == "calendar.new_event" && op["title"] == "Встреча с Анной")
        #expect(op["day"] == "tomorrow" && op["hour"] == "15" && op["duration"] == "1800")
        let missing = await rt.run(command: "Добавь в календарь тренировку в пятницу")
        #expect(missing.reply?.contains("Во сколько") == true && events.count == 1)
        _ = await rt.run(command: "В 18:30")
        #expect(events.count == 2 && events.performed.last?["day"] == "пятницу")
        #expect(events.performed.last?["hour"] == "18" && events.performed.last?["minute"] == "30")
        _ = await rt.run(command: "Какие у меня встречи сегодня?")
        #expect(events.performed.last?.name == "schedule.read")
        _ = await rt.run(command: "Добавь событие тест завтра в 29:71")
        #expect(events.count == 3)
    }

    @Test func weekdayAndReadOnlyQuestions() throws {
        let router = CommandRouter(catalog: AppCatalog(entries: []), library: Self.library)
        for phrase in ["Я не хочу закрывать Сафари", "Я сказал выключи звук", "Объясни, как выключить компьютер", "Как удалить файл?"] {
            guard case .op(let op) = router.route(phrase)?.steps.first?.action else { Issue.record("unsafe \(phrase)"); continue }
            #expect(op.name == "say")
        }
        guard case .op(let weather) = router.route("Какая погода будет в пятницу")?.steps.first?.action else { Issue.record("weather"); return }
        #expect(weather.name == "weather.get" && weather["day"] == "пятницу")
    }

    @Test func timeWindows() async {
        let reader = CountingHandler(ops: ["schedule.read"])
        let rt = runtime([reader])
        _ = await rt.run(command: "Что у меня завтра?")
        _ = await rt.run(command: "А после обеда свободен?")
        #expect(reader.performed.last == OpCall("schedule.read", ["day":"tomorrow","mode":"free","part":"afternoon"]))
        let date = Date(timeIntervalSince1970: 1_800_000_000)
        let week = ScheduleAnalyzer.freeTimeSummary(events: [], day: "week", now: date)
        #expect(week.components(separatedBy: "\n").count == 7)
    }
}
