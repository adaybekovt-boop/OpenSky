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
        let router = CommandRouter(catalog: AppCatalog(entries: entries), library: lib)
        while let line = readLine() {
            let p = router.route(line)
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
            let row: [String: Any] = ["input": line, "route": p?.routeName ?? "", "actions": actions, "cancelled": cancelled]
            if let d = try? JSONSerialization.data(withJSONObject: row, options: [.sortedKeys]),
               let json = String(data: d, encoding: .utf8) { print(json) }
        }
    }
}
