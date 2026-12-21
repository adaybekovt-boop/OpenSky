import Foundation

/// «Cmd+T», «enter», «esc», «Alt+Tab»: the names people and models write for keys, as the key table spells them.
public enum KeyComboAliases {
    static let names: [String: String] = [
        "command": "cmd", "⌘": "cmd", "super": "cmd", "meta": "cmd",
        "control": "ctrl", "⌃": "ctrl",
        "opt": "option", "alt": "option", "⌥": "option",
        "⇧": "shift",
        "enter": "return", "↩": "return", "esc": "escape", "⎋": "escape",
        "backspace": "delete", "⌫": "delete", "del": "forwarddelete", "⌦": "forwarddelete",
        "pgup": "pageup", "pgdn": "pagedown", "pagedn": "pagedown",
        "arrowleft": "left", "arrowright": "right", "arrowup": "up", "arrowdown": "down",
        "spacebar": "space", "-": "minus", "=": "equal", ",": "comma", ".": "period", "/": "slash", ";": "semicolon", "'": "quote",
        "[": "lbracket", "]": "rbracket", "\\": "backslash", "`": "backquote",
    ]

    /// One part of a combination: lower case, aliases resolved.
    public static func canonical(_ part: String) -> String {
        let p = part.trimmingCharacters(in: .whitespaces).lowercased()
        return names[p] ?? p
    }

    /// The whole combination written the way `KeyOps` reads it.
    public static func canonical(combo: String) -> String {
        combo.split(separator: "+", omittingEmptySubsequences: true).map { canonical(String($0)) }.joined(separator: "+")
    }
}
