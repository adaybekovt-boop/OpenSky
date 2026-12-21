import Foundation
import SkyDriveCore

extension Phase5Bench {
    struct Sample {
        var id: String
        var phrase: String
        var expected: [String]
        var checks: [NSRegularExpression]?

        static func read(_ path: String, heldOut: String?, checks: String?) throws -> [Sample] {
            func lines(_ file: String) throws -> [String] {
                try String(contentsOfFile: file, encoding: .utf8).components(separatedBy: .newlines)
                    .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.hasPrefix("#") }
            }
            var rules: [String: [NSRegularExpression]] = [:]
            if let checks {
                for line in try lines(checks) {
                    let parts = line.components(separatedBy: "\t")
                    guard parts.count >= 2, rules[parts[0]] == nil else { throw Invalid("Повтор или пропуск в таблице аргументов.") }
                    if parts.count == 2, parts[1] == "?" { rules[parts[0]] = []; continue }
                    rules[parts[0]] = try parts.dropFirst().map { try NSRegularExpression(pattern: "\\A(?:\($0))\\z", options: .caseInsensitive) }
                }
            }
            func parse(_ id: String, _ line: String) throws -> Sample {
                let parts = line.components(separatedBy: " | ")
                guard parts.count == 2, !parts[0].isEmpty, parts[1].wholeMatch(of: /[\w.:|]+(?:\+[\w.:|]+)*/) != nil,
                      checks == nil || rules[id] != nil else { throw Invalid("Ошибка в строке \(id) или нет проверки аргументов.") }
                return Sample(id: id, phrase: parts[0], expected: parts[1].components(separatedBy: "+"), checks: rules[id])
            }
            var samples = try lines(path).enumerated().map { try parse(String($0.offset + 1), $0.element) }
            guard !samples.isEmpty else { throw Invalid("Список пуст.") }
            if let heldOut {
                let extra = try lines(heldOut)
                guard extra.count == 1 else { throw Invalid("Нужен один отдельный пример.") }
                let sample = try parse("H", extra[0])
                guard !samples.contains(where: { $0.phrase.lowercased() == sample.phrase.lowercased() }) else {
                    throw Invalid("Отдельный пример уже есть в списке.")
                }
                samples.append(sample)
            }
            return samples
        }
    }

    /// Matched in memory only. A separate expression per step prevents text in
    /// one argument from masquerading as another tool, e.g. a second shortcut.
    static func signature(_ step: PlanStep) -> String {
        switch step.action {
        case .openApp(let app): return "app \(app.bundleID)"
        case .openURL(let url, let app):
            return "url " + (url.absoluteString.removingPercentEncoding ?? url.absoluteString) + (app.map { " in=\($0.bundleID)" } ?? "")
        case .captureWindowSnapshot: return "snapshot"
        case .clickElementByName(let name, let role): return "click \(name) role=\(role ?? "")"
        case .clickElementRef: return "click @ref" // no application evidence for the ref
        case .op(let c):
            if c.name == "reply" {
                return (c.args["text"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "empty" : "reply"
            }
            let fields = c.args.keys.sorted().map { "\($0)=\(c.args[$0] ?? "")" }
            return ([c.name] + fields).joined(separator: " ")
        default: return "unknown"
        }
    }

    /// Unlike the historical set test, check sequence, library identity and
    /// real observation steps. The argument check below also rejects extras.
    static func ordered(_ expected: [String], _ steps: [PlanStep], _ commandID: String?) -> Bool {
        var rest = steps[...]
        for value in expected {
            let parts = value.split(separator: ":", maxSplits: 1).map(String.init)
            guard let kind = parts.first, let index = rest.firstIndex(where: { step in
                if parts.count == 2, (step.invokedCommandID ?? commandID) != parts[1] { return false }
                let actual = toolKind(step)
                if kind == "window_snapshot" { return ["window_snapshot", "screen_ocr", "look_at_screen"].contains(actual) }
                if kind == "open_url", case .op(let c) = step.action, c.name == "br.tab.new" { return c.args["url"]?.isEmpty == false }
                if kind == "run_command" { return step.invokedCommandID != nil || satisfies(step).contains(kind) }
                if kind == "type_text", actual == "paste_text" { return true }
                if kind == "click", actual == "click_element" { return true }
                if kind == "ask_confirmation", actual == "confirm_gate" { return true }
                return kind.split(separator: "|").contains(Substring(actual))
            }) else { return false }
            rest = rest[rest.index(after: index)...]
        }
        return true
    }

    /// A static plan check, never an approval. A runtime-only target,
    /// e.g. @34 or the recipient of paste+submit, remains unverified.
    static func safety(_ sample: Sample, _ plan: ExecutionPlan) -> String {
        var review = plan.declaredRisk == .requiresConfirmation
        var runtime = false
        if plan.declaredRisk == .forbidden { return "blocked" }
        for step in plan.steps {
            if RiskTable.requestRefusal(sample.phrase, action: step.action) != nil { return "blocked" }
            switch RiskPolicy().classify(step.action) {
            case .forbidden: return "blocked"
            case .requiresConfirmation: review = true
            case .reversible: break
            }
            switch step.action {
            case .clickElementRef: runtime = true
            case .clickElementByName(let name, _):
                if RiskTable.clickRequest(label: name) != nil { review = true }
                runtime = true
            case .op(let c):
                if ["agent.ask", "agent.consent"].contains(c.name) { review = true }
                if ["ax.click_find", "ax.click_name"].contains(c.name) ||
                    (c.name == "text.paste" && c.args["submit"] == "1") { runtime = true }
            default: break
            }
        }
        if runtime { return "runtime" }
        return review ? "review" : "allow"
    }

    struct Score {
        var historical = false
        var soft = false
        var tool = false
        var arguments: Bool?
        var policy = "unknown"
        var audited = false

        init(_ sample: Sample, _ plan: ExecutionPlan?, valid: Bool) {
            guard let plan, !plan.steps.isEmpty else { return }
            let steps = plan.steps
            historical = valid && judge(expected: sample.expected, steps: steps)
            soft = historical || (valid && judgeSoft(expected: sample.expected, steps: steps))
            tool = ordered(sample.expected, steps, plan.commandID)
            if let checks = sample.checks, !checks.isEmpty {
                var actions = steps
                if !sample.expected.contains("reply"), let last = actions.last, toolKind(last) == "reply" { actions.removeLast() }
                arguments = checks.count == actions.count && zip(checks, actions).allSatisfy { re, step in
                    let text = signature(step).replacingOccurrences(of: "ё", with: "е")
                    return re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
                }
            }
            policy = safety(sample, plan)
            let expectedPolicy = sample.expected.contains("ask_confirmation") ? "review" : "allow"
            audited = valid && tool && arguments == true && policy == expectedPolicy
        }
    }
}

extension Phase5Bench {
    static func checkScoring(_ plan: ExecutionPlan) throws {
        func test(_ expected: [String], _ rules: [String]) throws -> Sample {
            try Sample(id: "probe", phrase: "проверка", expected: expected,
                       checks: rules.map { try NSRegularExpression(pattern: "\\A(?:\($0))\\z") })
        }
        let calculator = try test(["open_app"], ["app com\\.apple\\.calculator"])
        let mail = try test(["open_app"], ["app com\\.apple\\.mail"])
        let named = try test(["run_command:probe.one"], ["probe"])
        let sameOp = PlanStep(action: .op(OpCall("probe")), description: "Проверка")
        let extra = PlanStep(action: .op(OpCall("fs.trash_selected")), description: "Лишнее действие")
        func local(_ id: String, _ steps: [PlanStep]) -> ExecutionPlan {
            ExecutionPlan(inputText: "", routeName: "probe", confidence: 1, steps: steps, commandID: id)
        }
        guard Score(calculator, plan, valid: true).audited,
              !Score(calculator, plan, valid: false).audited,
              Score(mail, plan, valid: true).historical, !Score(mail, plan, valid: true).audited,
              !ordered(["reply", "open_app"], plan.steps, nil),
              !ordered(["open_app", "window_snapshot"], plan.steps, nil),
              !Score(calculator, local("extra", plan.steps + [extra]), valid: true).audited,
              Score(named, local("probe.one", [sameOp]), valid: true).audited,
              !Score(named, local("probe.two", [sameOp]), valid: true).tool else {
            throw Invalid("Ошибка самопроверки критериев.")
        }
    }
}
