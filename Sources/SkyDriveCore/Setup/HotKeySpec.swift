import Foundation

/// Any shortcut for calling the island: a virtual key and Carbon modifiers (cmd 256, shift 512, option 2048, control 4096).
public struct HotKeySpec: Codable, Equatable, Sendable {
    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) {
        self.keyCode = keyCode
        self.modifiers = modifiers & Self.allModifiers
    }

    public static let command: UInt32 = 256
    public static let shift: UInt32 = 512
    public static let option: UInt32 = 2048
    public static let control: UInt32 = 4096
    static let allModifiers: UInt32 = command | shift | option | control

    public static let space: UInt32 = 49
    public static let optionSpace = HotKeySpec(keyCode: space, modifiers: option)

    // MARK: showing

    /// «⌥ Пробел», «⌃⌥ K», «⌘⇧ F5».
    public var display: String {
        var s = ""
        if modifiers & Self.control != 0 { s += "⌃" }
        if modifiers & Self.option != 0 { s += "⌥" }
        if modifiers & Self.shift != 0 { s += "⇧" }
        if modifiers & Self.command != 0 { s += "⌘" }
        return s + (s.isEmpty ? "" : " ") + (Self.keyName(keyCode) ?? "клавиша \(keyCode)")
    }

    /// Names of the keys of an ANSI keyboard (the virtual key codes do not depend on the layout the person types in).
    static let names: [UInt32: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 12: "Q", 13: "W", 14: "E", 15: "R",
        16: "Y", 17: "T", 18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9", 26: "7", 27: "-", 28: "8", 29: "0",
        30: "]", 31: "O", 32: "U", 33: "[", 34: "I", 35: "P", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";", 42: "\\", 43: ",", 44: "/",
        45: "N", 46: "M", 47: ".", 50: "`",
        36: "Return", 48: "Tab", 49: "Пробел", 51: "Delete", 53: "Esc", 117: "⌦",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8", 101: "F9", 109: "F10", 103: "F11", 111: "F12",
        123: "←", 124: "→", 125: "↓", 126: "↑",
    ]

    public static func keyName(_ code: UInt32) -> String? { names[code] }

    static let functionKeys: Set<UInt32> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]

    // MARK: checking

    public enum Verdict: Equatable, Sendable {
        case ok
        /// Without ⌘, ⌥ or ⌃ the shortcut would fire while typing.
        case needsModifier
        /// The key cannot be recognised on its own (a modifier alone, an unknown code).
        case unusableKey
        /// macOS or a common app already uses it: the name of what.
        case taken(String)
    }

    /// What macOS and the usual apps do with a shortcut: calling the island there would break something the person relies on.
    static let known: [(code: UInt32, mods: UInt32, name: String)] = [
        (49, command, "Spotlight"), (49, control, "переключение раскладки"), (49, command | option, "поиск в Finder"),
        (49, control | command, "панель символов"), (48, command, "переключение приложений"), (50, command, "переключение окон приложения"),
        (12, command, "выход из приложения"), (13, command, "закрытие окна"), (4, command, "скрытие приложения"), (46, command, "сворачивание окна"),
        (8, command, "копирование"), (9, command, "вставка"), (7, command, "вырезание"), (6, command, "отмену"), (0, command, "выделение всего"),
        (1, command, "сохранение"), (3, control | command, "полный экран"),
        (20, command | shift, "снимок экрана"), (21, command | shift, "снимок экрана"), (23, command | shift, "запись экрана"),
        (53, command | option, "принудительное завершение"),
    ]

    public static func validate(_ spec: HotKeySpec) -> Verdict {
        guard names[spec.keyCode] != nil else { return .unusableKey }
        let strong = spec.modifiers & (command | option | control)
        if functionKeys.contains(spec.keyCode) {
            // F-keys may stand alone or with anything.
        } else if strong == 0 {
            return .needsModifier
        } else if [36, 48, 51, 53, 117].contains(spec.keyCode) && spec.modifiers == control {
            return .unusableKey
        }
        if let hit = known.first(where: { $0.code == spec.keyCode && $0.mods == spec.modifiers }) { return .taken(hit.name) }
        return .ok
    }

    /// A sentence for the person when the shortcut cannot be used; nil when it can.
    public var problem: String? {
        switch Self.validate(self) {
        case .ok: return nil
        case .needsModifier: return "Добавьте ⌘, ⌥ или ⌃: без них клавиша сработает при обычном наборе"
        case .unusableKey: return "Эту клавишу нельзя использовать"
        case .taken(let what): return "Это сочетание занято: \(what)"
        }
    }

    // MARK: storing

    public static let defaultsKey = "skydrive.hotkey.custom"

    public static func stored(in d: UserDefaults = .standard) -> HotKeySpec? {
        guard let data = d.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(HotKeySpec.self, from: data)
    }

    public static func store(_ spec: HotKeySpec?, in d: UserDefaults = .standard) {
        if let spec, let data = try? JSONEncoder().encode(spec) { d.set(data, forKey: defaultsKey) } else { d.removeObject(forKey: defaultsKey) }
    }
}
