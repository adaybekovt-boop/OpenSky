import Foundation
import SkyDriveCore

/// A fixed app inventory. Neither the installed apps nor the owner's learned
/// names, profile, current window or selection belong in this measurement.
enum Phase5Fixture {
    static func catalog() throws -> AppCatalog {
        let rows = [
            ("com.apple.finder", "Finder", "Файндер"),
            ("com.apple.Safari", "Safari", "Сафари"),
            ("com.brave.Browser", "Brave", "Брейв"),
            ("com.google.Chrome", "Google Chrome", "Хром"),
            ("ru.keepcoder.Telegram", "Telegram", "Телеграм"),
            ("com.apple.mail", "Mail", "Почта"),
            ("com.apple.MobileSMS", "Messages", "Сообщения"),
            ("com.apple.Notes", "Notes", "Заметки"),
            ("com.apple.iCal", "Calendar", "Календарь"),
            ("com.apple.reminders", "Reminders", "Напоминания"),
            ("com.apple.Maps", "Maps", "Карты"),
            ("com.apple.Music", "Music", "Музыка"),
            ("com.apple.Terminal", "Terminal", "Терминал"),
            ("com.apple.calculator", "Calculator", "Калькулятор"),
            ("com.apple.systempreferences", "System Settings", "Системные настройки"),
            ("com.apple.ActivityMonitor", "Activity Monitor", "Мониторинг системы"),
            ("com.apple.VoiceMemos", "Voice Memos", "Диктофон"),
            ("com.apple.clock", "Clock", "Часы"),
            ("com.apple.PhotoBooth", "Photo Booth", "Фотобудка"),
            ("com.apple.TextEdit", "TextEdit", "Текстовый редактор")
        ]
        guard let empty = UserDefaults(suiteName: "SkyDrive.Phase5.\(UUID())") else {
            throw CocoaError(.fileReadUnknown)
        }
        let entries = rows.map { id, en, ru in
            AppEntry(bundleID: id, englishName: en, localizedName: ru, aliases: [en, ru],
                     appURL: URL(fileURLWithPath: "/fixture/\(id).app"), urlSchemes: [], hasScriptingDictionary: false)
        }
        return AppCatalog(entries: entries, dictionary: EntityDictionary(defaults: empty))
    }
}
