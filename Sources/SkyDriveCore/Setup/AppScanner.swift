import Foundation

public struct AppScanner: Sendable {
    public let searchRoots: [URL]

    public init(searchRoots: [URL] = AppScanner.defaultSearchRoots()) {
        self.searchRoots = searchRoots
    }

    public static func defaultSearchRoots() -> [URL] {
        var roots = [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            URL(fileURLWithPath: "/System/Cryptexes/App/System/Applications", isDirectory: true),
        ]
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        if FileManager.default.fileExists(atPath: userApps.path) {
            roots.append(userApps)
        }
        return roots
    }

    public func scan(progress: (@Sendable (_ done: Int, _ total: Int) -> Void)? = nil) -> AppCatalog {
        let fm = FileManager.default
        var appURLs: [URL] = []

        // Always include Finder from CoreServices.
        let finderURL = URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")
        if fm.fileExists(atPath: finderURL.path) {
            appURLs.append(finderURL)
        }

        for root in searchRoots {
            guard let items = try? fm.contentsOfDirectory(
                at: root,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for item in items where item.pathExtension.lowercased() == "app" {
                appURLs.append(item)
            }
        }

        var entriesByBundle: [String: AppEntry] = [:]
        for (i, url) in appURLs.enumerated() {
            progress?(i, appURLs.count)
            guard let entry = inspectAppBundle(at: url) else { continue }
            // Prefer /Applications over /System/Applications if bundleID collides (e.g. Safari).
            if entriesByBundle[entry.bundleID] == nil || url.path.hasPrefix("/Applications/") {
                entriesByBundle[entry.bundleID] = entry
            }
        }

        progress?(appURLs.count, appURLs.count)
        let sorted = entriesByBundle.values.sorted {
            $0.englishName.localizedCaseInsensitiveCompare($1.englishName) == .orderedAscending
        }
        return AppCatalog(entries: sorted)
    }

    private func inspectAppBundle(at appURL: URL) -> AppEntry? {
        let infoURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: infoURL),
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String,
              !bundleID.isEmpty else {
            return nil
        }

        let fallbackName = appURL.deletingPathExtension().lastPathComponent
        let englishName = (plist["CFBundleDisplayName"] as? String)
            ?? (plist["CFBundleName"] as? String)
            ?? fallbackName

        let localizedName = readRussianLocalizedName(appURL: appURL) ?? englishName

        // URL schemes
        var schemes: [String] = []
        if let urlTypes = plist["CFBundleURLTypes"] as? [[String: Any]] {
            for typeDict in urlTypes {
                if let list = typeDict["CFBundleURLSchemes"] as? [String] {
                    schemes.append(contentsOf: list.map { $0.lowercased() })
                }
            }
        }
        let uniqueSchemes = Array(Set(schemes)).sorted()

        // Scripting dictionary detection
        let appleScriptEnabled: Bool = {
            if let b = plist["NSAppleScriptEnabled"] as? Bool { return b }
            if let s = plist["NSAppleScriptEnabled"] as? String {
                return s.lowercased() == "yes" || s.lowercased() == "true"
            }
            return false
        }()
        let hasOSASdef = (plist["OSAScriptingDefinition"] as? String)?.isEmpty == false
        let hasSdefFile = Self.containsSdef(in: appURL.appendingPathComponent("Contents/Resources"))
        let hasScripting = appleScriptEnabled || hasOSASdef || hasSdefFile

        // Build alias list
        var aliases = Set<String>()
        aliases.insert(fallbackName)
        aliases.insert(englishName)
        aliases.insert(localizedName)
        if fallbackName.hasSuffix(" Browser") {
            aliases.insert(String(fallbackName.dropLast(" Browser".count)))
        }
        if let extra = Self.curatedAliases[bundleID.lowercased()] {
            for a in extra { aliases.insert(a) }
        }

        return AppEntry(
            bundleID: bundleID,
            englishName: englishName,
            localizedName: localizedName,
            aliases: Array(aliases).sorted(),
            appURL: appURL,
            urlSchemes: uniqueSchemes,
            hasScriptingDictionary: hasScripting
        )
    }

    private func readRussianLocalizedName(appURL: URL) -> String? {
        let candidates = [
            "Contents/Resources/ru.lproj/InfoPlist.strings",
            "Contents/Resources/Russian.lproj/InfoPlist.strings",
        ]
        for rel in candidates {
            let path = appURL.appendingPathComponent(rel)
            guard let dict = NSDictionary(contentsOf: path) as? [String: Any] else { continue }
            if let display = dict["CFBundleDisplayName"] as? String, !display.isEmpty {
                return display
            }
            if let name = dict["CFBundleName"] as? String, !name.isEmpty {
                return name
            }
        }
        return nil
    }

    private static func containsSdef(in resourcesURL: URL) -> Bool {
        guard let files = try? FileManager.default.contentsOfDirectory(atPath: resourcesURL.path) else {
            return false
        }
        return files.contains { $0.hasSuffix(".sdef") || $0.hasSuffix(".scriptSuite") }
    }

    static func withCurrentAliases(_ app: AppEntry) -> AppEntry {
        guard let aliases = curatedAliases[app.bundleID.lowercased()] else { return app }
        let updated = Set(app.aliases).union(aliases)
        guard updated.count > app.aliases.count else { return app }
        return AppEntry(bundleID: app.bundleID, englishName: app.englishName, localizedName: app.localizedName,
                        aliases: updated.sorted(), appURL: app.appURL, urlSchemes: app.urlSchemes,
                        hasScriptingDictionary: app.hasScriptingDictionary)
    }

    public static let curatedAliases: [String: [String]] = [
        "com.brave.browser": ["Brave", "Brave Browser", "Брейв", "Брэйв", "Браузер Брейв", "Брейв браузер"],
        "com.apple.safari": ["Safari", "Сафари"],
        "com.google.chrome": ["Chrome", "Google Chrome", "Хром", "Гугл Хром"],
        "com.apple.finder": ["Finder", "Файндер", "Финдер", "Проводник"],
        "com.apple.notes": ["Notes", "Заметки", "Заметками", "Блокнот"],
        "com.apple.calculator": ["Calculator", "Калькулятор", "Кальк"],
        "com.apple.ical": ["Calendar", "Календарь", "Календарём", "Календарем"],
        "com.apple.music": ["Music", "Музыка", "Apple Music"],
        "com.apple.maps": ["Maps", "Карты", "Apple Maps"],
        "com.apple.mail": ["Mail", "Почта", "Почту", "Почтой", "Мейл"],
        "com.apple.terminal": ["Terminal", "Терминал", "Консоль"],
        "com.apple.textedit": ["TextEdit", "Текстовый редактор", "Текстедит"],
        "com.apple.systempreferences": ["System Settings", "Settings", "Системные настройки", "Настройки", "Параметры"],
        "com.apple.activitymonitor": ["Activity Monitor", "Мониторинг системы", "Диспетчер задач"],
        "com.apple.preview": ["Preview", "Просмотр", "Предпросмотр"],
        "com.apple.reminders": ["Reminders", "Напоминания"],
        "com.apple.clock": ["Clock", "Часы", "Таймер", "Будильник"],
        "com.apple.weather": ["Weather", "Погода"],
        "com.apple.photos": ["Photos", "Фото", "Фотографии"],
        "com.apple.mobilesms": ["Messages", "Сообщения", "iMessage"],
        "com.apple.dictionary": ["Dictionary", "Словарь"],
        "com.apple.contacts": ["Contacts", "Контакты"],
        "com.apple.stickies": ["Stickies", "Записки", "Стикеры"],
        "org.telegram.desktop": ["Telegram Desktop", "Телеграм десктоп", "Телеграм", "Телега", "Телегу", "ТГ"],
        "ru.keepcoder.telegram": ["Telegram", "Телеграм", "Телеграмм", "Телега", "Телегу", "ТГ"],
        "net.whatsapp.whatsapp": ["WhatsApp", "Ватсап", "Вотсап"],
        "com.microsoft.vscode": ["VS Code", "VSCode", "Visual Studio Code", "ВС Код", "Код"],
        "com.anthropic.claudefordesktop": ["Claude", "Клод", "Клауд"],
        "com.openai.chat": ["ChatGPT", "ЧатГПТ", "Чат ГПТ"],
        "org.blenderfoundation.blender": ["Blender", "Блендер"],
        "org.godotengine.godot": ["Godot", "Годо", "Годот"],
    ]
}
