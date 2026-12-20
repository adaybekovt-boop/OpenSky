import Foundation
import SkyDriveCore

/// Newline-delimited input -> JSONL route descriptions only. Never creates a runtime, scanner,
/// execution engine or model provider. Safe to use for a blind corpus in both source revisions.
enum DialogueProbe {
    static func run() {
        let names = [
            ("com.apple.Notes", "Notes", "Заметки", ["Notes"]),
            ("com.apple.Safari", "Safari", "Safari", ["Сафари"]),
            ("com.apple.finder", "Finder", "Finder", ["Файндер"]),
            ("com.apple.calculator", "Calculator", "Калькулятор", ["Кальк"]),
            ("com.apple.mail", "Mail", "Почта", ["Мейл"]),
            ("com.apple.iCal", "Calendar", "Календарь", ["Календарь"]),
            ("com.google.Chrome", "Google Chrome", "Google Chrome", ["Chrome", "Хром"]),
            ("org.mozilla.firefox", "Firefox", "Firefox", ["Фаерфокс"]),
            ("com.brave.Browser", "Brave Browser", "Brave Browser", ["Brave", "Брейв"]),
            ("test.studio.blue", "Studio Blue", "Studio Blue", ["Студия"]),
            ("test.studio.green", "Studio Green", "Studio Green", ["Студия"])
        ]
        let entries = names.map { id, en, ru, aliases in
            AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: aliases,
                     appURL: URL(fileURLWithPath: "/fixtures/\(id).app"), urlSchemes: [], hasScriptingDictionary: false)
        }
        let lib = CommandLibrary.load(directories: [URL(fileURLWithPath: "Commands", isDirectory: true)], includeUser: false)
        // As in the app with a model configured: only plain commands stay local.
        let router = CommandRouter(catalog: AppCatalog(entries: entries), library: lib,
                                   policy: RoutingPolicy(simpleOnly: ProcessInfo.processInfo.environment["PROBE_NO_MODEL"] == nil))
        // «label<TAB>phrase» lines carry the expected decision (local / model / cancel); a summary goes to stderr.
        var total = 0, right = 0, local = 0
        var misses: [String] = []
        while let raw = readLine() {
            if raw.trimmingCharacters(in: .whitespaces).isEmpty || raw.hasPrefix("#") { continue }
            let parts = raw.split(separator: "\t", maxSplits: 1).map(String.init)
            let expected = parts.count == 2 ? parts[0] : nil
            let line = parts.count == 2 ? parts[1] : raw
            // The same order as SkyDriveRuntime.run with a model configured.
            let decision: String
            let p: ExecutionPlan?
            if case .aborted = SpeechTextProcessor.resolveSelfCorrection(line) { decision = "cancel"; p = nil }
            else if JudgementGate.needsJudgement(line) { p = router.localDialoguePlan(line); decision = p == nil ? "model" : "local" }
            else { p = router.route(line); decision = p == nil ? "model" : "local" }
            if decision == "local" { local += 1 }
            if let expected {
                total += 1
                if expected == decision { right += 1 } else { misses.append("\(expected)→\(decision): \(line)") }
            }
            var actions: [[String: Any]] = []
            for step in p?.steps ?? [] {
                var row: [String: Any] = ["step": step.id, "after": step.dependsOn]
                switch step.action {
                case .openApp(let a): row["op"] = "app.open"; row["target"] = a.bundleID
                case .hideApp(let a): row["op"] = "app.hide"; row["target"] = a.bundleID
                case .op(let op) where op.name == "say": row["op"] = "say"; row["reply"] = op.args["text"] ?? ""
                case .op(let op): row["op"] = op.name
                case .blockedAction: row["op"] = "blocked"
                case .confirmableAction: row["op"] = "confirmOnly"
                default: row["op"] = "other"
                }
                actions.append(row)
            }
            let cancelled: Bool
            if case .aborted = SpeechTextProcessor.resolveSelfCorrection(line) { cancelled = true } else { cancelled = false }
            var row: [String: Any] = ["input": line, "route": p?.routeName ?? "", "actions": actions, "cancelled": cancelled, "decision": decision]
            if p == nil, decision == "model", let loose = CommandRouter(catalog: router.catalog, library: router.library).route(line) {
                row["why"] = SimpleCommand.rejection(loose, raw: line) ?? (JudgementGate.needsJudgement(line) ? "judgement" : "no match")
                row["route"] = loose.routeName
                if ProcessInfo.processInfo.environment["PROBE_ARGS"] != nil {
                    row["args"] = loose.steps.map { st -> String in if case .op(let c) = st.action { return "\(c.name) \(c.args)" } else { return st.description } }
                    row["inputSeen"] = loose.inputText
                }
            }
            if let d = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
               let json = String(data: d, encoding: .utf8) { print(json) }
        }
        if total > 0 {
            FileHandle.standardError.write(Data("decisions: \(right)/\(total) as expected, local \(local)\n".utf8))
            for m in misses { FileHandle.standardError.write(Data("  miss \(m)\n".utf8)) }
        }
    }
}
