import AppKit
import Foundation

/// How verbose the user prefers SKYNT's spoken/card replies to be.
public enum ReplyStyle: String, Codable, CaseIterable, Identifiable, Sendable {
    case brief
    case natural
    case detailed

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .brief: return "Кратко"
        case .natural: return "Естественно"
        case .detailed: return "Подробно"
        }
    }

    var promptNote: String {
        switch self {
        case .brief: return "very brief (a few words)"
        case .natural: return "natural, concise everyday Russian (1-2 short sentences)"
        case .detailed: return "helpful with key details (2-3 short sentences)"
        }
    }
}

/// Opt-in, local-only personalization profile stored on this Mac (`~/Library/Application Support/SkyDrive/profile.json`).
/// Never sent anywhere except as a compact `<user_profile>` context block to the user's configured model when enabled.
public struct UserProfile: Codable, Equatable, Sendable {
    public var enabled: Bool
    public var homeCity: String
    /// Bundle IDs or display names of the user's habitual work apps («Давай поработаем»).
    public var workApps: [String]
    public var documentsFolder: String
    public var musicPreference: String
    public var watchPreference: String
    public var replyStyle: ReplyStyle
    /// Default hour (0-23) for «утром» reminders when the user doesn't specify an exact hour.
    public var morningHour: Int
    /// Short personal preferences explicitly saved by the user («Запомни, что ...»).
    public var notes: [String]

    public init(
        enabled: Bool = true,
        homeCity: String = "",
        workApps: [String] = [],
        documentsFolder: String = "~/Documents",
        musicPreference: String = "",
        watchPreference: String = "",
        replyStyle: ReplyStyle = .natural,
        morningHour: Int = 9,
        notes: [String] = []
    ) {
        self.enabled = enabled
        self.homeCity = homeCity
        self.workApps = workApps
        self.documentsFolder = documentsFolder
        self.musicPreference = musicPreference
        self.watchPreference = watchPreference
        self.replyStyle = replyStyle
        self.morningHour = min(23, max(0, morningHour))
        self.notes = notes
    }

    public var isEmpty: Bool {
        homeCity.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && workApps.isEmpty
            && musicPreference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && watchPreference.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && notes.isEmpty
            && replyStyle == .natural
            && documentsFolder == "~/Documents"
    }

    /// Compact block injected into the model's user message (keeps the system prompt cache-stable).
    public func renderForModel() -> String? {
        guard enabled else { return nil }
        var lines: [String] = []
        let city = homeCity.trimmingCharacters(in: .whitespacesAndNewlines)
        if !city.isEmpty { lines.append("home_city: \(Self.clean(city))") }
        if !workApps.isEmpty { lines.append("work_apps: \(workApps.map(Self.clean).joined(separator: ", "))") }
        let docs = documentsFolder.trimmingCharacters(in: .whitespacesAndNewlines)
        if !docs.isEmpty && docs != "~/Documents" { lines.append("documents_folder: \(Self.clean(docs))") }
        let music = musicPreference.trimmingCharacters(in: .whitespacesAndNewlines)
        if !music.isEmpty { lines.append("music_preference: \(Self.clean(music))") }
        let watch = watchPreference.trimmingCharacters(in: .whitespacesAndNewlines)
        if !watch.isEmpty { lines.append("watch_preference: \(Self.clean(watch))") }
        lines.append("reply_style: \(replyStyle.promptNote)")
        if morningHour != 9 { lines.append("morning_hour: \(morningHour):00") }
        if !notes.isEmpty {
            let trimmedNotes = notes.suffix(8).map(Self.clean).filter { !$0.isEmpty }
            if !trimmedNotes.isEmpty { lines.append("notes: " + trimmedNotes.joined(separator: "; ")) }
        }
        guard !lines.isEmpty else { return nil }
        return "<user_profile>\n" + lines.joined(separator: "\n") + "\n</user_profile>"
    }

    private static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "</user_profile>", with: "")
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Applies one key/value update cleanly (used by `profile.set` op and `remember_preference` tool).
    public mutating func apply(key: String, value: String) -> String {
        let v = value.trimmingCharacters(in: .whitespacesAndNewlines)
        switch key.lowercased() {
        case "city", "home_city", "город":
            homeCity = v
            return v.isEmpty ? "Город очищен" : "Запомнил город: \(v)"
        case "work_apps", "workspace", "работа":
            let list = v.split(whereSeparator: { $0 == "," || $0 == ";" }).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            workApps = list
            return list.isEmpty ? "Рабочее окружение очищено" : "Запомнил рабочие приложения: \(list.joined(separator: ", "))"
        case "documents", "documents_folder", "папка":
            documentsFolder = v.isEmpty ? "~/Documents" : v
            return "Запомнил папку документов: \(documentsFolder)"
        case "music", "music_preference", "музыка":
            musicPreference = v
            return "Запомнил музыкальные предпочтения: \(v)"
        case "watch", "watch_preference", "видео", "контент":
            watchPreference = v
            return "Запомнил предпочтения для просмотра: \(v)"
        case "reply_style", "style", "стиль":
            switch v.lowercased() {
            case "brief", "short", "кратко", "коротко": replyStyle = .brief
            case "detailed", "long", "подробно": replyStyle = .detailed
            default: replyStyle = .natural
            }
            return "Стиль ответов: \(replyStyle.title)"
        case "morning_hour", "утро":
            if let h = Int(v.filter(\.isNumber)), (4...12).contains(h) {
                morningHour = h
                return "Запомнил утреннее время: \(h):00"
            }
            return "Утреннее время: \(morningHour):00"
        default:
            if !v.isEmpty {
                let entry = key.isEmpty || key == "note" ? v : "\(key): \(v)"
                if !notes.contains(entry) { notes.append(entry) }
                if notes.count > 20 { notes.removeFirst(notes.count - 20) }
                return "Запомнил: \(entry)"
            }
            return "Ничего не изменено"
        }
    }
}

/// Thread-safe persistence for `UserProfile`.
public final class UserProfileStore: Sendable {
    public static let shared = UserProfileStore()
    public let fileURL: URL
    private let cache: Guarded<UserProfile?>

    public init(root: URL = CommandLibraryLocations.supportDirectory) {
        self.fileURL = root.appendingPathComponent("profile.json")
        self.cache = Guarded(nil)
    }

    public func load() -> UserProfile {
        if let hit = cache.withLock({ $0 }) { return hit }
        let loaded: UserProfile
        if let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(UserProfile.self, from: data) {
            loaded = decoded
        } else {
            loaded = UserProfile()
        }
        cache.withLock { $0 = loaded }
        return loaded
    }

    public func save(_ profile: UserProfile) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(profile).write(to: fileURL, options: .atomic)
        cache.withLock { $0 = profile }
    }

    @discardableResult
    public func update(_ mutate: (inout UserProfile) -> Void) throws -> UserProfile {
        var profile = load()
        mutate(&profile)
        try save(profile)
        return profile
    }

    public func reset() {
        try? FileManager.default.removeItem(at: fileURL)
        cache.withLock { $0 = UserProfile() }
    }
}

/// Operations for reading/updating personalization preferences and triggering habitual workspace modes.
struct ProfileOps: OperationHandler {
    let ops = ["profile.set", "profile.get", "profile.work_mode", "profile.wrap_up"]
    let store: UserProfileStore

    init(store: UserProfileStore = .shared) {
        self.store = store
    }

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        switch op.name {
        case "profile.set":
            guard store.load().enabled else {
                throw HandError.actionFailed("Персонализация выключена. Включи её в настройках, чтобы сохранить предпочтения.")
            }
            let key = op.args["key"] ?? "note"
            let value = op.args["value"] ?? ""
            var msg = ""
            _ = try store.update { profile in
                msg = profile.apply(key: key, value: value)
            }
            var res = HandActionResult(tier: .urlAndWorkspace, summary: msg, reply: msg)
            res.keepNote = true
            return res

        case "profile.get":
            let p = store.load()
            let text: String
            if p.isEmpty {
                text = "Персональных настроек пока нет. Можно сказать, например: «Я живу в Алматы»."
            } else {
                var parts: [String] = []
                if !p.homeCity.isEmpty { parts.append("Город: \(p.homeCity)") }
                if !p.workApps.isEmpty { parts.append("Работа: \(p.workApps.joined(separator: ", "))") }
                if !p.musicPreference.isEmpty { parts.append("Музыка: \(p.musicPreference)") }
                if !p.watchPreference.isEmpty { parts.append("Просмотр: \(p.watchPreference)") }
                parts.append("Стиль ответов: \(p.replyStyle.title)")
                text = parts.joined(separator: " · ")
            }
            var res = HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
            res.keepNote = true
            return res

        case "profile.work_mode":
            let p = store.load()
            var appsToOpen: [AppEntry] = []
            for raw in p.enabled ? p.workApps : [] {
                if let app = ctx.catalog.app(bundleID: raw) ?? ctx.catalog.bestMatch(for: raw, threshold: 0.72)?.app {
                    if !appsToOpen.contains(where: { $0.bundleID == app.bundleID }) {
                        appsToOpen.append(app)
                    }
                }
            }
            guard !appsToOpen.isEmpty else {
                var res = HandActionResult(
                    tier: .urlAndWorkspace,
                    summary: "Рабочие приложения не настроены",
                    reply: "Укажи любимые рабочие приложения в Настройках или скажи «Запомни, что для работы мне нужны …»."
                )
                res.keepNote = true
                return res
            }
            for app in appsToOpen {
                _ = try await ctx.hands.url.openApp(app, onFirstAction: nil)
            }
            let names = appsToOpen.map(\.displayName).joined(separator: ", ")
            let text = "Открыл рабочее окружение: \(names)."
            var res = HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
            res.keepNote = true
            return res

        case "profile.wrap_up":
            let running = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular && $0.processIdentifier != getpid() && !$0.isHidden }
                .compactMap(\.localizedName)
            let timers = TimerCenter.shared.status()
            var parts: [String] = []
            if running.isEmpty {
                parts.append("Открытых рабочих окон почти нет.")
            } else {
                let sample = running.prefix(5).joined(separator: ", ")
                let extra = running.count > 5 ? " и ещё \(running.count - 5)" : ""
                parts.append("Сейчас открыты: \(sample)\(extra).")
            }
            if !timers.isEmpty { parts.append("Активные таймеры: \(timers.joined(separator: ", ")).") }
            parts.append("Свернуть все окна, включить сон или проверить планы на завтра?")
            let text = parts.joined(separator: " ")
            var res = HandActionResult(tier: .urlAndWorkspace, summary: "Завершение дня", reply: text)
            res.keepNote = true
            return res

        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }
}
