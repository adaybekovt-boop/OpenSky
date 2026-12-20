import Foundation

// MARK: - Command definitions (data, loaded from Commands/*.json)

public struct SlotSpec: Codable, Sendable, Equatable {
    /// app, apps, browser, site, url, query, text, number, percent, duration, enum, folder, key, city, unit, lang, expr, pane
    public var type: String
    public var min: Int?
    public var max: Int?
    /// For `enum`: canonical value → spoken synonyms.
    public var values: [String: [String]]?
    /// Used when the slot is optional in the pattern and absent in the phrase.
    public var `default`: String?
    /// For `app`: restrict to a kind ("chromium", "any").
    public var kind: String?
    /// For `text`: refuse a value that starts with «это / его / туда / выделенное…» (a pointer to something, not the text itself).
    public var noDeictic: Bool?

    public init(type: String, min: Int? = nil, max: Int? = nil, values: [String: [String]]? = nil, default: String? = nil, kind: String? = nil, noDeictic: Bool? = nil) {
        self.type = type
        self.min = min
        self.max = max
        self.values = values
        self.default = `default`
        self.kind = kind
        self.noDeictic = noDeictic
    }
}

public struct StepDef: Codable, Sendable, Equatable {
    public var id: String?
    public var op: String
    public var args: [String: String]?
    public var after: [String]?
    /// Slot name holding a comma-separated list; the step is expanded once per item (`{item}` inside args).
    public var foreach: String?
    /// Step is only built when this slot is bound.
    public var when: String?
    public var caption: String?

    public init(id: String? = nil, op: String, args: [String: String]? = nil, after: [String]? = nil, foreach: String? = nil, when: String? = nil, caption: String? = nil) {
        self.id = id
        self.op = op
        self.args = args
        self.after = after
        self.foreach = foreach
        self.when = when
        self.caption = caption
    }
}

public struct CommandDef: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var category: String
    public var title: String
    /// Declared expectation: reversible | confirm | forbidden. The engine's RiskTable is authoritative and may only raise it.
    public var risk: String?
    public var slots: [String: SlotSpec]?
    public var phrases: [String]
    public var steps: [StepDef]
    /// Reply template shown in the panel after success, e.g. "Громкость {n}%".
    public var say: String?
    public var priority: Int?
    public var examples: [String]?
    /// Bundle id that must be installed for the command to be active (app-specific commands).
    public var needsApp: String?
    /// Where the command came from: "curated" or "generated".
    public var origin: String?

    public init(
        id: String, category: String, title: String, risk: String? = nil, slots: [String: SlotSpec]? = nil,
        phrases: [String], steps: [StepDef], say: String? = nil, priority: Int? = nil,
        examples: [String]? = nil, needsApp: String? = nil, origin: String? = nil
    ) {
        self.id = id
        self.category = category
        self.title = title
        self.risk = risk
        self.slots = slots
        self.phrases = phrases
        self.steps = steps
        self.say = say
        self.priority = priority
        self.examples = examples
        self.needsApp = needsApp
        self.origin = origin
    }
}

public struct CommandFile: Codable, Sendable {
    public var commands: [CommandDef]
}

// MARK: - Shared tables (Commands/tables.json, sites.json)

public struct SiteDef: Codable, Sendable, Equatable {
    public var id: String
    public var title: String
    public var names: [String]
    public var home: String
    /// URL template with `{q}` (percent-encoded query).
    public var search: String?
}

public struct FolderDef: Codable, Sendable, Equatable {
    public var id: String
    public var display: String
    public var path: String
    public var names: [String]
}

public struct CityDef: Codable, Sendable, Equatable {
    public var display: String
    public var tz: String
    public var names: [String]
}

public struct UnitDef: Codable, Sendable, Equatable {
    public var id: String
    public var kind: String
    public var names: [String]
    /// value_in_base = value * factor + offset
    public var factor: Double
    public var offset: Double?
}

public struct LangDef: Codable, Sendable, Equatable {
    public var code: String
    public var display: String
    public var names: [String]
}

public struct PaneDef: Codable, Sendable, Equatable {
    public var id: String
    public var display: String
    public var url: String
    public var names: [String]
}

public struct KeyNameDef: Codable, Sendable, Equatable {
    public var key: String
    public var names: [String]
}

public struct LibraryTables: Codable, Sendable {
    public var folders: [FolderDef]
    public var cities: [CityDef]
    public var units: [UnitDef]
    public var languages: [LangDef]
    public var panes: [PaneDef]
    public var modifiers: [String: [String]]
    public var keys: [KeyNameDef]
    public var sites: [SiteDef]

    public static let empty = LibraryTables(folders: [], cities: [], units: [], languages: [], panes: [], modifiers: [:], keys: [], sites: [])
}
