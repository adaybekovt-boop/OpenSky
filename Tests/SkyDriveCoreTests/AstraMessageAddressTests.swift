import Foundation
import Testing
@testable import SkyDriveCore

private final class AstraSender: MessageAddressResolving, Sendable {
    let ops = ["msg.send"]
    let directory = Guarded("Саша\ttest@example.org")
    let sent = Guarded<[String]>([])
    func tier(of op: OpCall) -> HandTier { .appScript }
    func address(for recipient: String, context: ExecContext) async throws -> String? {
        directory.withLock { MessageAddress.unique(recipient, among: $0) }
    }
    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        guard ctx.confirmed, let handle = ctx.reviewedAddress else { throw HandError.actionFailed("Нет согласия") }
        sent.withLock { $0.append(handle) }
        throw HandError.actionFailed("Отправка не подтверждена.")
    }
}

@Suite struct AstraMessageAddressTests {
    @Test func noPrefixOrFirstMatch() {
        let exact = "Саша\ttest@example.org"
        let duplicate = "Саша Иванова\tother@example.org"
        #expect(MessageAddress.unique("Саше", among: exact) == "test@example.org")
        #expect(MessageAddress.unique("Саше", among: exact + "\n" + duplicate) == nil)
        #expect(MessageAddress.unique("Саше", among: duplicate) == nil)
        #expect(MessageAddress.unique("Саше", among: "Сашенька\tother@example.org") == nil)
        #expect(MessageAddress.explicit("x@a.example other@b.example") == nil)
        #expect(MessageAddress.explicit("+1 202-555-0111") == "+12025550111")
        #expect(MessageAddress.explicit("test@example.org\n") == nil)
    }

    @Test func changedAddressOrLostAcknowledgment() async {
        for scenario in 0..<4 {
            let sender = AstraSender()
            let cards = Guarded<[ConfirmationRequest]>([])
            let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil),
                registry: OpRegistry(handlers: [sender]), confirmation: AstraDecision { request in
                    cards.withLock { $0.append(request) }
                    if scenario == 1 { sender.directory.withLock { $0 = "Саша\tother@example.org" } }
                    return true
                })
            await engine.setFrontAppResolver { nil }
            if scenario == 2 { sender.directory.withLock { $0 += "\nСаша\tother@example.org" } }
            let text = scenario == 3 ? "Напиши Саше привет" : "Отправь в iMessage Саше привет"
            let step = PlanStep(id: "m", action: .op(OpCall("msg.send", ["to": "Саше", "text": "привет"])), description: "Отправить Саше привет")
            let out = await engine.execute(plan: ExecutionPlan(inputText: text, routeName: "msg.send", confidence: 1, steps: [step], declaredRisk: .requiresConfirmation))
            #expect(out.trace.status == .failed)
            #expect(sender.sent.withLock { $0 } == (scenario == 0 ? ["test@example.org"] : []))
            #expect(cards.withLock { $0.count } == (scenario < 2 ? 1 : 0))
            if scenario < 2 {
                #expect(cards.withLock { $0.first?.recipient } == "Саше · test@example.org")
                #expect(cards.withLock { $0.first?.detail } == "привет")
            }
            #expect(out.trace.events.allSatisfy { $0.detail?.contains("привет") != true && $0.detail?.contains("test@example.org") != true })
        }
    }
}
