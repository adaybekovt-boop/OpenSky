import AppKit
import ApplicationServices
import Foundation

// MARK: - curated deep-link table (Commands/_deeplinks.json)

public struct DeeplinkDef: Codable, Sendable, Equatable {
    public var bundle: String
    public var scheme: String?
    public var id: String
    public var title: String
    public var risk: String?
    public var slots: [String: SlotSpec]
    public var phrases: [String]
    public var url: String
    public var say: String?
}

struct DeeplinkFile: Codable { var deeplinks: [DeeplinkDef] }

// MARK: - menu index

public struct MenuEntry: Codable, Sendable, Equatable {
    public var path: [String]
    public var title: String { path.last ?? "" }
    public init(path: [String]) { self.path = path }
}

/// Where menu titles come from. The product reads them through Accessibility; tests supply a fixed tree.
public protocol MenuIndexSource: Sendable {
    /// nil ⇒ not available (no permission, app not running).
    func menuEntries(bundleID: String) async -> [MenuEntry]?
}

public struct AXMenuIndexSource: MenuIndexSource {
    public init() {}
    public func menuEntries(bundleID: String) async -> [MenuEntry]? {
        guard AXIsProcessTrusted() else { return nil }
        let pid = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first?.processIdentifier
        guard let pid, let items = try? AXMenuTools.items(pid: pid) else { return nil }
        return items.map { MenuEntry(path: $0.path) }
    }
}

// MARK: - what Setup produced

public struct AppKnowledge: Codable, Sendable, Equatable {
    public var bundleID: String
    public var name: String
    public var urlSchemes: [String]
    public var classes: [String]
    public var commands: [String]
    public var menuTop: [String]
}

public struct GeneratedLibraryReport: Codable, Sendable, Equatable {
    public var appsScanned = 0
    public var appsWithSchemes = 0
    public var appsWithDictionary = 0
    public var dictionariesParsed = 0
    public var makeCommands = 0
    public var deeplinkCommands = 0
    public var menuCommands = 0
    public var menuAppsIndexed = 0
    public var menuItemsIndexed = 0
    public var menuStatus = "не запрашивалось"
    public var totalCommands: Int { makeCommands + deeplinkCommands + menuCommands }
    public var notes: [String] = []
}

public struct GeneratedLibrary: Sendable {
    /// One file per app: bundle id → commands.
    public var files: [String: [CommandDef]]
    public var knowledge: [AppKnowledge]
    public var report: GeneratedLibraryReport
    public var menus: [String: [MenuEntry]]
    public var commands: [CommandDef] { files.values.flatMap { $0 } }
}

// MARK: - builder

public struct SetupLibraryBuilder: Sendable {
    public let catalog: AppCatalog
    public let deeplinks: [DeeplinkDef]
    public let menuSource: (any MenuIndexSource)?
    public let maxMenuItemsPerApp: Int

    public init(catalog: AppCatalog, deeplinks: [DeeplinkDef] = SetupLibraryBuilder.loadDeeplinks(), menuSource: (any MenuIndexSource)? = nil, maxMenuItemsPerApp: Int = 400) {
        self.catalog = catalog
        self.deeplinks = deeplinks
        self.menuSource = menuSource
        self.maxMenuItemsPerApp = maxMenuItemsPerApp
    }

    public static func loadDeeplinks() -> [DeeplinkDef] {
        for dir in CommandLibrary.defaultDirectories() {
            let url = dir.appendingPathComponent("_deeplinks.json")
            if let data = try? Data(contentsOf: url), let f = try? JSONDecoder().decode(DeeplinkFile.self, from: data) { return f.deeplinks }
        }
        return []
    }

    /// Classes worth a «создай …» command and how people say them.
    static let makeable: [String: (noun: String, en: String)] = [
        "document": ("документ", "document"),
        "note": ("заметку", "note"),
        "folder": ("папку", "folder"),
        "reminder": ("напоминание", "reminder"),
        "playlist": ("плейлист", "playlist"),
        "presentation": ("презентацию", "presentation"),
    ]
    /// `make new <class>` without properties is only known to work for these; other classes need names, dates or recipients.
    static func isSafeToMake(_ cls: String, bundle: String) -> Bool {
        if cls == "folder" { return bundle == "com.apple.Notes" }
        return true
    }

    public func build(progress: (@Sendable (Double, String) -> Void)? = nil) async -> GeneratedLibrary {
        var report = GeneratedLibraryReport()
        var files: [String: [CommandDef]] = [:]
        var knowledge: [AppKnowledge] = []
        var menus: [String: [MenuEntry]] = [:]
        let apps = catalog.entries
        report.appsScanned = apps.count

        for (i, app) in apps.enumerated() {
            progress?(Double(i) / Double(max(1, apps.count)), app.displayName)
            var cmds: [CommandDef] = []
            var summary: SdefSummary?
            if !app.urlSchemes.isEmpty { report.appsWithSchemes += 1 }

            // 1) scripting dictionary → «создай …»
            if app.hasScriptingDictionary {
                report.appsWithDictionary += 1
                if let url = SdefReader.sdefURL(forApp: app.appURL), let s = SdefReader.parse(fileURL: url) {
                    summary = s
                    report.dictionariesParsed += 1
                    if !app.isChromium, s.canMake {
                        for cls in Self.makeable.keys.sorted() where s.hasClass(cls) && Self.isSafeToMake(cls, bundle: app.bundleID) {
                            cmds.append(Self.makeCommand(app: app, cls: cls))
                            report.makeCommands += 1
                        }
                    }
                }
            }

            // 2) URL schemes → curated deep links, only for apps that really declare the scheme
            for d in deeplinks where d.bundle == app.bundleID {
                if let scheme = d.scheme, !app.urlSchemes.contains(where: { $0.lowercased() == scheme.lowercased() }) {
                    report.notes.append("\(d.id): приложение не объявляет схему \(scheme) — пропущено")
                    continue
                }
                cmds.append(Self.deeplinkCommand(d))
                report.deeplinkCommands += 1
            }

            // 3) menu items by name (only when a source can read them)
            var menuTop: [String] = []
            if let source = menuSource, let entries = await source.menuEntries(bundleID: app.bundleID), !entries.isEmpty {
                let limited = Array(entries.prefix(maxMenuItemsPerApp))
                menus[app.bundleID] = limited
                report.menuAppsIndexed += 1
                report.menuItemsIndexed += limited.count
                menuTop = Array(NSOrderedSet(array: limited.compactMap { $0.path.first })) as? [String] ?? []
                if let c = Self.menuCommand(app: app, entries: limited) { cmds.append(c); report.menuCommands += 1 }
            }

            if !cmds.isEmpty { files[app.bundleID] = cmds }
            if !app.urlSchemes.isEmpty || summary != nil || !menuTop.isEmpty {
                knowledge.append(AppKnowledge(
                    bundleID: app.bundleID, name: app.displayName, urlSchemes: app.urlSchemes,
                    classes: summary?.classes.map(\.name).prefix(40).map { $0 } ?? [],
                    commands: summary?.commands.prefix(40).map { $0 } ?? [], menuTop: menuTop))
            }
        }
        if menuSource == nil {
            report.menuStatus = "не запрашивалось"
        } else if report.menuAppsIndexed == 0 {
            report.menuStatus = "нет доступа: пункты меню читаются через Универсальный доступ"
        } else {
            report.menuStatus = "проиндексировано приложений: \(report.menuAppsIndexed)"
        }
        progress?(1, "")
        return GeneratedLibrary(files: files, knowledge: knowledge, report: report, menus: menus)
    }

    // MARK: command shapes

    static func appAlternatives(_ app: AppEntry) -> String {
        var names: [String] = []
        for n in [app.englishName, app.localizedName] + app.aliases.prefix(4) {
            let clean = n.lowercased().filter { !"()[]{}|\\".contains($0) }.trimmingCharacters(in: .whitespaces)
            if !clean.isEmpty, !names.contains(clean) { names.append(clean) }
        }
        return "(" + names.joined(separator: "|") + ")"
    }

    static func makeCommand(app: AppEntry, cls: String) -> CommandDef {
        let (ru, en) = makeable[cls]!
        let who = appAlternatives(app)
        let adj = "(новый|новую|новое|новая)"
        return CommandDef(
            id: "gen.\(app.bundleID).make.\(cls)", category: "generated",
            title: "\(app.displayName): создать \(ru)",
            risk: "reversible",
            phrases: [
                "(создай|сделай|добавь) [\(adj)] \(ru) в \(who)",
                "\(adj) \(ru) в \(who)",
                "(create|make|new) [a] [new] \(en) in \(who)",
            ],
            steps: [StepDef(op: "app.make", args: ["app": app.bundleID, "class": cls], caption: "\(app.displayName): новый \(en)")],
            say: "Создал в \(app.displayName)", priority: -5, needsApp: app.bundleID, origin: "generated")
    }

    static func deeplinkCommand(_ d: DeeplinkDef) -> CommandDef {
        CommandDef(
            id: "gen.\(d.id)", category: "generated", title: d.title, risk: d.risk ?? "reversible",
            slots: d.slots, phrases: d.phrases,
            steps: [StepDef(op: "url.open", args: ["url": d.url, "app": d.bundle], caption: d.title)],
            say: d.say, priority: -2, needsApp: d.bundle, origin: "generated")
    }

    static func menuCommand(app: AppEntry, entries: [MenuEntry]) -> CommandDef? {
        var values: [String: [String]] = [:]
        for e in entries {
            let t = e.title.trimmingCharacters(in: .whitespaces).replacingOccurrences(of: "…", with: "")
            guard t.count >= 2, values[t] == nil else { continue }
            var syn = [t.lowercased()]
            if e.path.count >= 2 { syn.append((e.path[e.path.count - 2] + " " + t).lowercased()) }
            values[t] = syn
        }
        guard !values.isEmpty else { return nil }
        let who = appAlternatives(app)
        return CommandDef(
            id: "gen.\(app.bundleID).menu", category: "generated", title: "\(app.displayName): пункты меню",
            risk: "reversible", slots: ["item": SlotSpec(type: "enum", values: values)],
            phrases: ["в \(who) (нажми|выбери|открой|жми) [пункт] [меню] {item}", "\(who) (нажми|выбери|жми) {item}"],
            steps: [StepDef(op: "menu.click", args: ["app": app.bundleID, "item": "{item}"], caption: "Меню: {item}")],
            priority: -3, needsApp: app.bundleID, origin: "generated")
    }

    // MARK: persistence

    public static func supportDirectory() -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            .appendingPathComponent("SkyDrive", isDirectory: true)
    }

    /// Writes one JSON per app into `<support>/commands/generated`, knowledge and menu caches into `<support>/cache`.
    @discardableResult
    public func write(_ lib: GeneratedLibrary, supportDirectory: URL = SetupLibraryBuilder.supportDirectory()) throws -> URL {
        let fm = FileManager.default
        let gen = supportDirectory.appendingPathComponent("commands/generated", isDirectory: true)
        let cache = supportDirectory.appendingPathComponent("cache", isDirectory: true)
        try fm.createDirectory(at: gen, withIntermediateDirectories: true)
        try fm.createDirectory(at: cache.appendingPathComponent("menus", isDirectory: true), withIntermediateDirectories: true)
        for f in (try? fm.contentsOfDirectory(at: gen, includingPropertiesForKeys: nil)) ?? [] where f.pathExtension == "json" { try? fm.removeItem(at: f) }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        for (bundle, cmds) in lib.files {
            try enc.encode(CommandFile(commands: cmds)).write(to: gen.appendingPathComponent("\(bundle).json"), options: .atomic)
        }
        try enc.encode(lib.knowledge).write(to: cache.appendingPathComponent("app-knowledge.json"), options: .atomic)
        try enc.encode(lib.report).write(to: cache.appendingPathComponent("setup-report.json"), options: .atomic)
        for (bundle, entries) in lib.menus {
            try enc.encode(entries).write(to: cache.appendingPathComponent("menus/\(bundle).json"), options: .atomic)
        }
        return gen
    }
}
