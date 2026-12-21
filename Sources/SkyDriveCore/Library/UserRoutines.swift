import Foundation

/// One thing a routine does. `value` is a bundle id, a link, a percent, «dark» / «light» / «toggle», or «on» / «off».
public struct RoutineStep: Codable, Equatable, Sendable, Identifiable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case openApp, openURL, volume, theme, dnd, volumeDelta, brightness, timer
    }

    public var id: String
    public var kind: Kind
    public var value: String
    /// What the person sees in the list («Открыть Xcode»); kept so the list reads well even when the app is gone.
    public var label: String
    public enum Side: String, Codable, Sendable { case left, right }
    /// A missing key in a pre-existing routine means simply open the app.
    public var side: Side?

    public init(id: String = UUID().uuidString, kind: Kind, value: String, label: String = "", side: Side? = nil) {
        self.id = id
        self.kind = kind
        self.value = value
        self.label = label
        self.side = side
    }
}

/// «Когда я говорю "режим работы" — включи Не беспокоить, громкость 20, открой Xcode».
public struct UserRoutine: Codable, Equatable, Sendable, Identifiable {
    public var id: String
    public var phrase: String
    public var steps: [RoutineStep]

    public init(id: String = String(UUID().uuidString.prefix(8)).lowercased(), phrase: String = "", steps: [RoutineStep] = []) {
        self.id = id
        self.phrase = phrase
        self.steps = steps
    }
}

/// Turns the routines the person made into commands the library understands. Every argument is written in full
/// (a bundle id, a number), so nothing is guessed from speech when the routine runs, and each step still goes through
/// the same risk table as any other command.
public enum RoutineCompiler {
    public static let idPrefix = "user.routine."

    /// The phrase as it will be matched: the pattern syntax characters are gone, spaces are single.
    public static func cleanPhrase(_ raw: String) -> String {
        let bad = CharacterSet(charactersIn: "()[]{}|\n\r\t")
        let cleaned = raw.unicodeScalars.map { bad.contains($0) ? " " : String($0) }.joined()
        return cleaned.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").trimmingCharacters(in: .whitespaces)
    }

    /// What is wrong with a routine, in the person's words; empty when it can be saved.
    public static func problems(_ r: UserRoutine) -> [String] {
        var out: [String] = []
        let phrase = cleanPhrase(r.phrase)
        if phrase.isEmpty { out.append("Не сказано, на какую фразу отвечать") }
        if phrase.count > 60 { out.append("Фраза слишком длинная") }
        if r.steps.isEmpty { out.append("Нет ни одного действия") }
        for s in r.steps {
            switch s.kind {
            case .openApp: if s.value.isEmpty { out.append("Не выбрано приложение") }
            case .openURL:
                if let u = URL(string: s.value), let scheme = u.scheme?.lowercased(), ["http", "https"].contains(scheme), u.host?.isEmpty == false {} else {
                    out.append("Ссылка «\(s.value)» не подходит")
                }
            case .volume: if Int(s.value).map({ (0...100).contains($0) }) != true { out.append("Громкость от 0 до 100") }
            case .volumeDelta: if Int(s.value).map({ (-100...100).contains($0) && $0 != 0 }) != true { out.append("Изменение громкости от −100 до 100") }
            case .brightness: if Int(s.value).map({ (0...100).contains($0) }) != true { out.append("Яркость от 0 до 100") }
            case .timer: if Int(s.value).map({ (1...86400).contains($0) }) != true { out.append("Таймер от 1 секунды до суток") }
            case .theme: if !["dark", "light", "toggle"].contains(s.value) { out.append("Неизвестная тема") }
            case .dnd: if !["on", "off"].contains(s.value) { out.append("Неизвестный режим «Не беспокоить»") }
            }
        }
        return out
    }

    static func stepDef(_ s: RoutineStep, index: Int) -> StepDef {
        let id = "s\(index + 1)"
        switch s.kind {
        case .openApp:
            let caption = (s.label.isEmpty ? "Открыть приложение" : s.label) + (s.side.map { $0 == .left ? " слева" : " справа" } ?? "")
            return StepDef(id: id, op: "app.open", args: ["app": s.value], caption: caption)
        case .openURL: return StepDef(id: id, op: "url.open", args: ["url": s.value, "app": ""], caption: s.label.isEmpty ? "Открыть ссылку" : s.label)
        case .volume: return StepDef(id: id, op: "vol.set", args: ["value": s.value], caption: "Громкость \(s.value)%")
        case .volumeDelta:
            let n = Int(s.value) ?? 0
            return StepDef(id: id, op: "vol.change", args: ["delta": s.value], caption: "Громкость \(n > 0 ? "+" : "")\(n)%")
        case .brightness: return StepDef(id: id, op: "bright.set", args: ["value": s.value], caption: "Яркость \(s.value)%")
        case .timer: return StepDef(id: id, op: "timer.start", args: ["seconds": s.value], caption: "Таймер на \(SlotResolver.formatDuration(Int(s.value) ?? 0))")
        case .theme: return StepDef(id: id, op: "appearance.set", args: ["mode": s.value], caption: s.value == "dark" ? "Тёмная тема" : (s.value == "light" ? "Светлая тема" : "Переключить тему"))
        case .dnd: return StepDef(id: id, op: "dnd.set", args: ["state": s.value], caption: s.value == "on" ? "Не беспокоить" : "Не беспокоить выкл")
        }
    }

    private static func orderedSteps(_ steps: [RoutineStep]) -> [StepDef] {
        var result = [StepDef]()
        for step in steps {
            var def = stepDef(step, index: result.count)
            if let previous = result.last?.id { def.after = [previous] }
            result.append(def)
            if step.kind == .openApp, let side = step.side {
                result.append(StepDef(id: "s\(result.count + 1)", op: "win.action",
                                      args: ["app": step.value, "action": side.rawValue, "layout": "pair"],
                                      after: def.id.map { [$0] }, caption: side == .left ? "Окно слева" : "Окно справа"))
            }
        }
        return result
    }

    /// Routines with problems are left out (they cannot run); the others become one command each.
    public static func compile(_ routines: [UserRoutine]) -> CommandFile {
        var commands: [CommandDef] = []
        var seen = Set<String>()
        for r in routines where problems(r).isEmpty {
            let phrase = cleanPhrase(r.phrase)
            guard seen.insert(phrase.lowercased()).inserted else { continue }      // two routines on one phrase: the first wins
            commands.append(CommandDef(
                id: idPrefix + r.id, category: "routine", title: phrase,
                phrases: [phrase, "(запусти|включи|активируй|давай) [режим|сценарий] \(phrase)"],
                steps: orderedSteps(r.steps),
                say: "Готово: \(phrase)", priority: 20, origin: "user"))
        }
        return CommandFile(commands: commands)
    }
}

/// Where the routines live: the list the person edits, and the commands made from it (read by the library at the next start).
public struct RoutineStore: Sendable {
    public let root: URL

    public init(root: URL = CommandLibraryLocations.supportDirectory) { self.root = root }

    var listURL: URL { root.appendingPathComponent("routines.json") }
    var commandsURL: URL { root.appendingPathComponent("commands", isDirectory: true).appendingPathComponent("routines.json") }

    public func load() -> [UserRoutine] {
        guard let data = try? Data(contentsOf: listURL), let list = try? JSONDecoder().decode([UserRoutine].self, from: data) else { return [] }
        return list
    }

    // Voice edits and the editor share this lock. A stale editor cannot overwrite a new voice command.
    private static let editLock = NSLock()
    public static let didChange = Notification.Name("SkyDrive.routinesChanged")

    public func save(_ routines: [UserRoutine], replacing previous: [UserRoutine]? = nil) throws {
        try Self.editLock.withLock {
            if let previous {
                let current = try readForUpdate()
                guard current == previous else { throw HandError.actionFailed("Сценарии изменились. Открой их заново.") }
            }
            try write(routines)
        }
    }

    private func readForUpdate() throws -> [UserRoutine] {
        guard FileManager.default.fileExists(atPath: listURL.path) else { return [] }
        return try JSONDecoder().decode([UserRoutine].self, from: Data(contentsOf: listURL))
    }

    func insert(_ routine: UserRoutine, replacing expected: UserRoutine?) throws -> [UserRoutine] {
        try Self.editLock.withLock {
            var list = try readForUpdate()
            let index = list.firstIndex { EverydaySpeech.clean($0.phrase) == EverydaySpeech.clean(routine.phrase) }
            guard index.map({ list[$0] }) == expected else {
                throw HandError.actionFailed("Сценарий изменился. Повтори команду.")
            }
            if let index { list[index] = routine } else { list.append(routine) }
            try write(list)
            return list
        }
    }

    private func write(_ routines: [UserRoutine]) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: commandsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let file = RoutineCompiler.compile(routines)
        let previous = fm.fileExists(atPath: listURL.path) ? try Data(contentsOf: listURL) : nil
        try enc.encode(routines).write(to: listURL, options: .atomic)
        do {
            if file.commands.isEmpty {
                if fm.fileExists(atPath: commandsURL.path) { try fm.removeItem(at: commandsURL) }
            } else {
                try enc.encode(file).write(to: commandsURL, options: .atomic)
            }
        } catch {
            if let previous { try previous.write(to: listURL, options: .atomic) }
            else { try fm.removeItem(at: listURL) }
            throw error
        }
    }
}

public enum CommandLibraryLocations {
    /// `~/Library/Application Support/SkyDrive`.
    public static var supportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
        return base.appendingPathComponent("SkyDrive", isDirectory: true)
    }
}
