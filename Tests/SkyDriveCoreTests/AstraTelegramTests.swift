import Foundation
import Testing
@testable import SkyDriveCore

struct AstraChatState: Sendable {
    var name = "Саша"
    var draft = ""
    var composerID = UUID()
    var outgoing: [String] = []
    var writes = 0
    var mediaOnly = false
    var duplicate = false
    var selected = true
    var lostAck = false
    var secure = false
}

extension AstraWindow: ChatComposer {
    func composer(ref: Int, identity: AXWindowIdentity) throws -> ComposerValue {
        try state.withLock { s in
            guard s.permission, s.key == identity, ref == 13 else { throw HandError.noActiveWindow }
            return ComposerValue(field: s.chat.composerID, text: s.chat.draft)
        }
    }
    func insertDraft(_ text: String, ref: Int, identity: AXWindowIdentity) throws {
        try state.withLock { s in
            guard s.key == identity, ref == 13, s.permission else { throw HandError.noActiveWindow }
            s.chat.writes += 1
            s.chat.draft = text
            s.revision = UUID()
        }
    }
    func outgoingCount(matching text: String, identity: AXWindowIdentity) throws -> Int {
        state.withLock { s in s.chat.outgoing.filter { $0 == text }.count }
    }
}

struct AstraChatRig: Sendable {
    static let draft = "Открой Telegram и напиши Саше привет"
    static let send = "Отправь Саше привет"
    let w: AstraWindow
    let rt: SkyDriveRuntime
    let stub: StubProvider
    let asks = Guarded<[ConfirmationRequest]>([])
    let launched = Guarded<[String]>([])
    let events = AstraEvents()
    init(approve: Bool = true, active: Bool = true, change: (@Sendable (inout AstraWindow.State) -> Void)? = nil) async {
        w = AstraWindow()
        stub = StubProvider(turns: [])
        rt = await astraRuntime(w, stub, events: events)
        w.state.withLock { s in
            if active { s.bundle = "ru.keepcoder.Telegram"; s.app = "Telegram" }
            s.onRead = { s in
                let c = s.chat
                s.title = c.selected ? c.name : "Служебный чат"
                s.rows = [
                    astraElement(7, "AXRow", c.name, c.selected ? ["выбрана"] : []),
                    astraElement(8, "AXHeading", s.title),
                    astraElement(13, c.secure ? "AXSecureTextField" : "AXTextArea", "Сообщение",
                                 ["фокус", c.draft.isEmpty ? "пусто" : "заполнено"]),
                    astraElement(14, "AXButton", "Отправить медиа")
                ]
                if c.duplicate { s.rows.append(astraElement(9, "AXRow", c.name)) }
                if !c.mediaOnly, !c.draft.isEmpty { s.rows.append(astraElement(17, "AXButton", "Отправить")) }
            }
            s.onClick = { s, ref in
                if ref == 7 { s.chat.selected = true; s.revision = UUID() }
                if ref == 17 {
                    if !s.chat.lostAck { s.chat.outgoing.append(s.chat.draft) }
                    s.chat.draft = ""
                    s.revision = UUID()
                }
            }
        }
        let hand = await rt.engine.urlHand
        hand.interceptor = { [w, launched] action in
            if case .openApp(let app) = action {
                launched.withLock { $0.append(app.bundleID) }
                w.state.withLock { $0.app = app.englishName; $0.bundle = app.bundleID; $0.window = UUID() }
            }
            return true
        }
        await rt.engine.configure(confirmation: .some(AstraDecision { [asks, w] question in
            asks.withLock { $0.append(question) }
            w.state.withLock { s in change?(&s) }
            return approve
        }))
    }
}

@Suite struct AstraTelegramTests {
    @Test func draftIsVerifiedAndNeverSubmitted() async {
        let rig = await AstraChatRig(active: false)
        rig.w.state.withLock { $0.chat.selected = false }
        let out = await rig.rt.run(command: AstraChatRig.draft)
        #expect(out.trace.status == .succeeded, "\(out.trace.errorMessage ?? "")")
        #expect(rig.launched.withLock { $0 } == ["ru.keepcoder.Telegram"])
        #expect(rig.w.state.withLock { $0.chat.selected && $0.chat.draft == "привет" && $0.chat.writes == 1 })
        #expect(rig.w.state.withLock { $0.clicks == [7] && $0.chat.outgoing.isEmpty })
        #expect(rig.stub.requests.isEmpty && rig.asks.withLock { $0.isEmpty })
        #expect(out.trace.events.allSatisfy { $0.detail?.contains("привет") != true })
    }

    @Test func sendRequiresFreshScopeAndOneApproval() async {
        for draft in ["", "привет"] {
            let rig = await AstraChatRig()
            rig.w.state.withLock { $0.chat.draft = draft }
            let out = await rig.rt.run(command: AstraChatRig.send, voice: .init(vadPauseMs: 160, asrMs: 30))
            #expect(out.trace.status == .succeeded, "\(out.trace.errorMessage ?? "")")
            #expect(rig.w.state.withLock { $0.chat.draft.isEmpty && $0.chat.outgoing == ["привет"] && $0.clicks == [17] })
            #expect(rig.w.state.withLock { $0.chat.writes } == (draft.isEmpty ? 1 : 0))
            let questions = rig.asks.withLock { $0 }
            #expect(questions.count == 1)
            #expect(questions.first?.recipient == "Саша")
            #expect(questions.first?.detail == "привет")
            #expect(rig.stub.requests.isEmpty)
            #expect(out.trace.events.allSatisfy { $0.detail?.contains("привет") != true })
        }
    }

    @Test func literalTailIsNotAnotherInstruction() async {
        for payload in ["Привет, как ты?!", "Нажми «Удалить», а потом открой Сафари.", "Что на экране?", "Найди что-нибудь на YouTube"] {
            let rig = await AstraChatRig()
            let out = await rig.rt.run(command: "Напиши Саше: «\(payload)»")
            #expect(out.trace.status == .succeeded, "\(payload): \(out.trace.errorMessage ?? "")")
            #expect(rig.w.state.withLock { $0.chat.draft == payload && $0.clicks.isEmpty })
            #expect(rig.stub.requests.isEmpty && rig.asks.withLock { $0.isEmpty })
        }
        for nonMessage in ["Напиши мне скрипт", "Напиши текст про лето", "Не отправляй Саше привет", "Как отправить Саше привет?"] {
            #expect(TelegramIntent.parse(nonMessage, catalog: astraApps()) == nil)
        }
    }

    @Test func oldVoiceApprovalCannotAuthorizeAnotherSend() async throws {
        let rig = await AstraChatRig()
        let broker = rig.rt.broker
        await rig.rt.engine.configure(confirmation: .some(broker))
        let first = Task { await rig.rt.run(command: AstraChatRig.send) }
        #expect(await astraEventually { broker.pending != nil })
        let old = try #require(broker.pendingID)
        await rig.rt.stop()
        #expect(await first.value.trace.status == .cancelled)
        let second = Task { await rig.rt.run(command: "Отправь Саше пока") }
        #expect(await astraEventually { broker.pending?.detail == "пока" })
        #expect(broker.handleSpoken("Да", spoken: true, for: old))
        #expect(broker.pending?.detail == "пока")
        #expect(broker.answer(yes: false))
        #expect(await second.value.trace.status != .succeeded)
        #expect(rig.w.state.withLock { $0.clicks.isEmpty && $0.chat.writes == 0 })
        #expect(rig.stub.requests.isEmpty)
    }

    @Test func deniedAmbiguousOrExistingDraft() async {
        for index in 0..<6 {
            let rig = await AstraChatRig(approve: index != 0, active: index != 5)
            rig.w.state.withLock { s in
                if index == 1 { s.chat.duplicate = true }
                if index == 2 { s.chat.draft = "мой текст" }
                if index == 3 { s.permission = false }
                if index == 4 { s.chat.secure = true }
            }
            let out = await rig.rt.run(command: AstraChatRig.send)
            #expect(out.trace.status != .succeeded)
            #expect(rig.w.state.withLock { $0.clicks.isEmpty && $0.chat.writes == 0 })
            #expect(rig.asks.withLock { $0.count } == (index == 0 ? 1 : 0))
            if index == 2 { #expect(rig.w.state.withLock { $0.chat.draft } == "мой текст") }
            #expect(rig.stub.requests.isEmpty)
        }
    }

    @Test func staleConsentNeverRebinds() async {
        for index in 0..<6 {
            let rig = await AstraChatRig(change: { s in
                switch index {
                case 0: s.chat.name = "Алексей"
                case 1: s.window = UUID()
                case 2: s.chat.draft = "другой текст"
                case 3: s.chat.composerID = UUID()
                case 4: s.pid += 1
                default: s.permission = false
                }
            })
            let out = await rig.rt.run(command: AstraChatRig.send)
            #expect(out.trace.status != .succeeded)
            #expect(rig.asks.withLock { $0.count } == 1)
            #expect(rig.w.state.withLock { $0.clicks.isEmpty && $0.chat.writes == 0 })
            #expect(rig.stub.requests.isEmpty)
        }
    }

    @Test func noMediaAndNoReplayAfterLostAck() async {
        for lost in [false, true] {
            let rig = await AstraChatRig()
            rig.w.state.withLock { $0.chat.lostAck = lost; $0.chat.mediaOnly = !lost }
            let out = await rig.rt.run(command: AstraChatRig.send)
            #expect(out.trace.status == .failed)
            #expect(rig.w.state.withLock { $0.clicks } == (lost ? [17] : []))
            #expect(rig.stub.requests.isEmpty)
            #expect(rig.asks.withLock { $0.count } == 1)
            #expect(out.reply?.contains("отправлено") != true)
        }
    }
}

extension AstraTelegramTests {
    @Test func attachmentRequestsNeverSendTheirDescription() async {
        for raw in ["Отправь Саше вчерашний документ", "Отправь Саше фото с камеры", "Отправь Саше этот файл"] {
            let rig = await AstraChatRig()
            let out = await rig.rt.run(command: raw)
            #expect(out.trace.status == .failed && out.reply == nil)
            #expect(rig.w.state.withLock { $0.clicks.isEmpty && $0.chat.writes == 0 && $0.chat.outgoing.isEmpty })
            #expect(rig.asks.withLock { $0.isEmpty } && rig.stub.requests.isEmpty)
        }
        let rig = await AstraChatRig()
        let out = await rig.rt.run(command: "Отправь Саше: «фото с камеры»")
        #expect(out.trace.status == .succeeded)
        #expect(rig.w.state.withLock { $0.chat.outgoing == ["фото с камеры"] })
    }
}

extension AstraTelegramTests {
    @Test func openingTheAppDoesNotLeakTheRestOfTheUtteranceToStepLogs() async throws {
        let rig = await AstraChatRig(active: false)
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("steps.jsonl")
        let log = StepLog(url: url)
        await rig.rt.engine.configure(stepLog: .some(log))
        let out = await rig.rt.run(command: "Открой Telegram и напиши Саше зимняя мозаика")
        let contents = try String(contentsOf: url, encoding: .utf8)
        await log.clear()
        #expect(out.trace.status == .succeeded)
        #expect(contents.contains("app.open") && contents.contains("telegram.draft"))
        #expect(!contents.contains("мозаика") && !contents.contains("Саше"))
        #expect(!TracePrivacy.masked(out.trace, full: false).inputText.contains("мозаика"))
    }
}
