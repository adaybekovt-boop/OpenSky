import Foundation
import Testing
@testable import SkyDriveCore

/// MVP-1: a button asks only when pressing it sends, pays, deletes or throws work away.
/// Section names, folders and tabs that merely contain such a word open without a question.
@Suite("Risk table: which buttons ask")
struct RiskTableButtonTests {
    @Test("harmless labels never ask", arguments: [
        "Information", "Shared with me", "Отправленные", "Отправлено", "Перевести на английский", "Перевести страницу",
        "Posts", "Payments", "Remove filter", "Сбросить фильтр", "Очистить поиск", "Удалить фильтр", "Remove search", "Готово", "Поиск", "Отмена",
        "Format", "Sent", "Downloads", "Sharing", "Reposts", "Подписаться", "Subscribe", "Clear", "Paywall settings",
    ])
    func harmless(_ label: String) {
        #expect(RiskTable.clickRequest(label: label) == nil, "\(label)")
    }

    @Test("sending, paying, deleting and quitting ask", arguments: [
        "Отправить", "Send", "Send message", "Submit", "Купить", "Buy", "Buy now", "Оплатить заказ", "Pay now", "Delete", "Удалить",
        "Удалить файл", "Удалить историю", "Опубликовать", "Publish", "Post", "Очистить корзину", "Empty Trash", "Не сохранять", "Don't save",
        "Don’t Save", "Перевести деньги", "Перевести на карту", "Перевести", "Перевести Анне", "Удалить историю поиска", "Delete search history",
        "Удалить выделение", "Remove selection", "Удалить всё", "Delete all", "Remove all", "Очистить всё", "Удали все", "Перевести 500 ₸", "Перевод по номеру телефона", "Transfer",
        "Форматировать диск", "Format disk", "Quit", "Log out", "Sign Out", "Выйти из аккаунта", "Remove", "Оформить заказ", "Place order",
        "Checkout", "Подтвердить", "Confirm", "Поделиться", "Share", "Discard",
    ])
    func risky(_ label: String) {
        #expect(RiskTable.clickRequest(label: label) != nil, "\(label)")
    }

    @Test("a tab, a row or a heading only switches the view, whatever its label")
    func viewRoles() {
        for role in ["AXTab", "AXRow", "AXRadioButton", "AXHeading"] {
            #expect(RiskTable.clickRequest(label: "Отправить", axRole: role) == nil, "\(role)")
            #expect(RiskTable.clickRequest(label: "Format", axRole: role) == nil, "\(role)")
        }
        // Buttons, links, menu items and web groups (web apps make buttons of them) still ask.
        for role in ["AXButton", "AXLink", "AXMenuItem", "AXGroup", "AXStaticText", "AXImage", "AXCell"] {
            #expect(RiskTable.clickRequest(label: "Отправить", axRole: role) != nil, "\(role)")
        }
    }

    @Test("ё and punctuation do not hide a word")
    func normalized() {
        #expect(RiskTable.words("Ещё раз — Отправить!") == ["еще", "раз", "отправить"])
        #expect(RiskTable.clickRequest(label: "«Удалить»") != nil)
        #expect(RiskTable.clickRequest(label: "Send→") != nil)
    }

    @Test("a tab called «Отправить» in the window is pressed with no question; a button with the same label asks")
    func engineUsesRole() async {
        let mock = MockSnapshotEngine(elements: [
            SnapshotElement(ref: 1, axRole: "AXTab", russianRole: "вкладка", title: "Отправить"),
            SnapshotElement(ref: 2, axRole: "AXButton", russianRole: "кнопка", title: "Отправить"),
        ])
        _ = try? mock.captureActiveWindow(maxElements: 300)
        func press(_ ref: Int) async -> (ExecutionOutcome, ScriptedConfirmation) {
            let engine = ExecutionEngine(axHand: AccessibilityHand(snapshotEngine: mock), traceRecorder: TraceRecorder(logFileURL: nil))
            await engine.useFixtureFront()
            let conf = ScriptedConfirmation(answer: false)
            await engine.configure(confirmation: .some(conf))
            let plan = ExecutionPlan(inputText: "нажми", routeName: "t", confidence: 1, steps: [
                PlanStep(id: "c", action: .clickElementRef(ref), description: "Нажать")])
            return (await engine.execute(plan: plan, session: TraceSession(inputText: "нажми")), conf)
        }
        let (tab, askedTab) = await press(1)
        #expect(askedTab.asked.isEmpty && tab.trace.status == .succeeded)
        let (button, askedButton) = await press(2)
        #expect(askedButton.asked.count == 1 && button.trace.status != .succeeded)
        #expect(mock.clickedRefs == [1])
    }

    @Test("the five tab-closing commands ask nothing; closing a window or all windows still does")
    func libraryRisks() {
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        func risk(_ id: String) -> String? { library.commands.first { $0.id == id }?.risk }
        for id in ["br.tabs.close_all", "br.tabs.close_others", "br.tabs.close_word", "br.tabs.close_site", "br.tabs.close_duplicates"] {
            #expect(library.commands.contains { $0.id == id }, "\(id)")
            #expect(risk(id) != "confirm", "\(id)")
        }
        #expect(risk("br.window.close") == "confirm")
        #expect(risk("win.close_all") == "confirm")
        #expect(RiskTable.classify(OpCall("br.window.close")) == .requiresConfirmation)
        #expect(RiskTable.classify(OpCall("br.tabs.close", ["scope": "all"])) == .reversible)
    }
}
