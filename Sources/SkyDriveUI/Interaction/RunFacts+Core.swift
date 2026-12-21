import SkyDriveCore

extension RunFacts {
    init(_ outcome: ExecutionOutcome) {
        self.init(
            status: outcome.trace.status,
            planned: outcome.plan?.steps.map { Self.opName($0.action) } ?? [],
            results: outcome.stepResults.map {
                StepFact(summary: $0.summary, confirmed: $0.visibleConfirmed, observed: $0.visualEvidence != nil,
                         keyEvents: $0.tier == .keyEvents)
            },
            reply: outcome.reply,
            summary: outcome.trace.outputSummary,
            statusText: StatusLine.text(for: outcome.trace))
    }

    static func opName(_ action: StepAction) -> String {
        switch action {
        case .op(let call): return call.name
        case .openApp: return "app.open"
        case .hideApp: return "app.hide"
        case .openURL: return "url.open"
        case .runScript: return "script.run"
        case .captureWindowSnapshot: return "ax.snapshot"
        case .clickElementRef: return "ax.click_ref"
        case .clickElementByName: return "ax.click_name"
        case .blockedAction: return "blocked"
        case .confirmableAction: return "confirmable"
        }
    }
}
