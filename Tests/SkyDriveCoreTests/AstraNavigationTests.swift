import Foundation
import Testing
@testable import SkyDriveCore

@Suite struct AstraNavigationTests {
    @Test func harmlessControlsAreImmediate() async {
        for label in ["Information", "Shared with me", "Отправленные", "Remove filter"] {
            let w = AstraWindow()
            w.state.withLock { state in
                state.rows = [astraElement(34, "AXButton", label)]
                state.onClick = { s, _ in
                    if label != "Remove filter" { s.title = label }
                    s.rows = [astraElement(1, "AXHeading", "Документы")]
                    s.revision = UUID()
                }
            }
            let stub = StubProvider(turns: [])
            let rt = await astraRuntime(w, stub)
            let cards = Guarded(0)
            await rt.engine.configure(confirmation: .some(AstraDecision { _ in cards.withLock { $0 += 1 }; return false }))
            let out = await rt.run(command: "Нажми «\(label)»")
            #expect(out.trace.status == .succeeded, "\(label) / \(out.trace.errorMessage ?? "")")
            #expect(w.state.withLock { $0.clicks == [34] } && cards.withLock { $0 == 0 })
            #expect(stub.requests.isEmpty)
        }
    }

    @Test func translateTheDocumentNotTheWordPage() async {
        for scenario in 0..<6 {
            let w = AstraWindow()
            w.state.withLock { state in
                state.title = scenario == 4 ? "Оплата 500 ₸" : "Article"
                state.rows = [astraElement(12, "AXButton", "Перевести страницу на русский"),
                              astraElement(34, "AXButton", "Перевести страницу на русский")]
                state.page = BrowserObservation(document: "https://example.org/article", browserControls: scenario == 1 ? [] : [12])
                state.onClick = { s, ref in
                    guard ref == 12, scenario != 2 else { return }
                    if scenario == 3 { s.page?.document = "https://example.org/other" }
                    s.revision = UUID()
                    s.rows = [astraElement(13, "AXButton", scenario == 5 ? "Переведено на немецкий" : "Страница переведена на русский")]
                    s.page?.browserControls = [13]
                }
            }
            let stub = StubProvider(turns: [])
            let events = AstraEvents()
            let rt = await astraRuntime(w, stub, events: events)
            let urls = Guarded(0), cards = Guarded(0)
            let hand = await rt.engine.urlHand
            hand.interceptor = { _ in urls.withLock { $0 += 1 }; return true }
            await rt.engine.configure(confirmation: .some(AstraDecision { _ in cards.withLock { $0 += 1 }; return false }))
            let out = await rt.run(command: "Переведи страницу на русский")
            #expect(out.trace.status == (scenario == 0 ? .succeeded : .failed), "\(scenario): \(out.trace.errorMessage ?? "")")
            #expect(w.state.withLock { $0.clicks } == ([1, 4].contains(scenario) ? [] : [12]), "\(scenario)")
            #expect(events.texts.contains("Страница переведена на русский.") == (scenario == 0))
            #expect(stub.requests.isEmpty && cards.withLock { $0 } == 0 && urls.withLock { $0 } == 0)
        }
    }

    @Test func transferRemainsGuardedDespiteLanguageOverlap() async {
        for (label, title, prompts) in [("Перевести", "Операция", 1), ("Перевести", "Банк", 0),
                                        ("Перевести на русский", "Банк", 0), ("Купить", "Магазин", 0)] {
            let w = AstraWindow()
            w.state.withLock { $0.rows = [astraElement(34, "AXGroup", label)]; $0.title = title }
            let cards = Guarded(0)
            let e = await w.engine(AstraDecision { _ in cards.withLock { $0 += 1 }; return false })
            _ = try? w.captureActiveWindow(maxElements: 100)
            let plan = ExecutionPlan(inputText: "нажми", routeName: "t", confidence: 1, steps: [
                PlanStep(action: .clickElementRef(34), description: "Кнопка")])
            let out = await e.execute(plan: plan)
            #expect(out.trace.status != .succeeded && w.state.withLock { $0.clicks.isEmpty })
            #expect(cards.withLock { $0 } == prompts)
        }
    }
}
