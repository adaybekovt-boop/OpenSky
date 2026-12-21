import Foundation

/// Translate the active document using its browser's own control. A website
/// cannot contribute a button or a completion label to this operation.
struct PageTranslation: Sendable, Equatable {
    let language: String

    static func plan(_ raw: String) -> ExecutionPlan? {
        let words = Utterance(raw).words
        guard (4...9).contains(words.count), !words.contains(where: \.quoted) else { return nil }
        let parts = words.drop(while: { SimpleCommand.fillers.contains($0.token.norm) }).map(\.token.norm)
        guard parts.count >= 4, let verb = parts.first, ["переведи", "перевести"].contains(verb),
              let language = parts.last, RiskTable.translateWords.contains(language), language.hasSuffix("й"),
              parts[parts.count - 2] == "на" else { return nil }
        let object = parts.dropFirst().dropLast(2).drop(while: { ["эту", "этот", "текущую", "текущий"].contains($0) })
        guard object.count == 1, let target = object.first, ["страницу", "сайт"].contains(target) else { return nil }
        var step = PlanStep(id: "translate", action: .clickElementByName("Перевести страницу на \(language)", preferredRole: nil),
                            description: "Проверяю перевод страницы на \(language)")
        step.translation = PageTranslation(language: language)
        return ExecutionPlan(inputText: raw, routeName: "web.translate_page", confidence: 1, steps: [step])
    }

    func control(_ snapshot: WindowSnapshot, page: BrowserObservation) -> SnapshotElement? {
        let allowed = ["перевести страницу на \(language)", "перевести на \(language)"]
        let matches = snapshot.elements.filter {
            page.browserControls.contains($0.ref) && ["AXButton", "AXMenuItem"].contains($0.axRole)
                && !$0.states.contains("disabled") && allowed.contains(EverydaySpeech.clean($0.title))
        }
        return matches.count == 1 ? matches.first : nil
    }

    func confirmed(_ snapshot: WindowSnapshot, page: BrowserObservation?) -> Bool {
        let expected = ["страница переведена на \(language)", "переведено на \(language)", "переведена на \(language)"]
        return snapshot.elements.contains {
            page?.browserControls.contains($0.ref) == true && expected.contains(EverydaySpeech.clean($0.title))
        }
    }
}
