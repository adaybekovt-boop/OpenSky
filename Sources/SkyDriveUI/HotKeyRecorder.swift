import AppKit
import SkyDriveCore

extension HotKeyPreset {
    /// The old fixed choices as a shortcut: they stay the fallback when nothing of one's own is recorded.
    var spec: HotKeySpec { HotKeySpec(keyCode: keyCode, modifiers: modifiers) }
}

public extension HotKeySpec {
    /// The shortcut in use: the recorded one, else the old preset (⌥ Пробел by default).
    static var current: HotKeySpec { stored() ?? HotKeyPreset.stored.spec }

    /// Carbon modifier bits for what is held in an event.
    static func carbonModifiers(from flags: NSEvent.ModifierFlags) -> UInt32 {
        var m: UInt32 = 0
        if flags.contains(.command) { m |= command }
        if flags.contains(.shift) { m |= shift }
        if flags.contains(.option) { m |= option }
        if flags.contains(.control) { m |= control }
        return m
    }

    var menuModifiers: NSEvent.ModifierFlags {
        var f: NSEvent.ModifierFlags = []
        if modifiers & Self.command != 0 { f.insert(.command) }
        if modifiers & Self.shift != 0 { f.insert(.shift) }
        if modifiers & Self.option != 0 { f.insert(.option) }
        if modifiers & Self.control != 0 { f.insert(.control) }
        return f
    }

    /// What the menu item shows next to its title: a space, or a one-letter key; nothing for keys a menu cannot show.
    var menuKey: String {
        if keyCode == Self.space { return " " }
        guard let name = Self.keyName(keyCode), name.count == 1, name.first?.isLetter == true || name.first?.isNumber == true else { return "" }
        return name.lowercased()
    }
}
