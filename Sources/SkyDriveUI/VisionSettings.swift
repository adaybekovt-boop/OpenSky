import SkyDriveCore
import SwiftUI

/// Only the status and the user's choice are published. Frames stay off the UI thread.
struct VisionSettings: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var vision = LiveScreenController.shared

    var body: some View {
        SettingsBlock("Активное окно") {
            SettingsSwitch("Видеть активное окно",
                           "До четырёх кадров за 20 секунд в памяти Mac. При смене окна история очищается.",
                           Binding(get: { vision.enabled }, set: vision.setByUser))
            Divider()
            SettingsLine(vision.status.label, statusHint) {
                if vision.status == .permission {
                    Button("Разрешить…") { model.open(.screenRecording) }
                        .buttonStyle(SettingsActionStyle(primary: true))
                } else {
                    Image(systemName: vision.status == .active ? "eye.fill" : "eye.slash")
                        .font(.system(size: 16))
                        .foregroundStyle(vision.status == .active ? Color.green : SettingsInk.muted)
                        .accessibilityHidden(true)
                }
            }
            Divider()
            SettingsLine("Исключения", "Закройте доступ к отдельным приложениям и окнам.") {
                Button("Настроить…") { model.selectedTab = .privacy }
                    .buttonStyle(SettingsActionStyle())
            }
        }

        SettingsBlock("Что можно спросить") {
            example("Что под курсором?", "Читает подпись элемента или текст рядом с указателем.", icon: "cursorarrow")
            Divider()
            example("Что изменилось на экране?", "Сравнивает текст с предыдущим кадром этого окна.", icon: "rectangle.on.rectangle")
            Divider()
            example("Объясни ошибку на экране", model.providerEnabled
                    ? "По этой команде модель получит короткий фрагмент текста. Фоновые кадры остаются на Mac."
                    : "Сейчас доступно чтение текста. Для объяснений включите внешнюю модель в разделе «Модели».",
                    icon: "text.bubble")
        }
    }

    private var statusHint: String {
        switch vision.status {
        case .off: return "Разовые команды работают и при выключенном зрении."
        case .waiting: return "Перейдите в окно, о котором хотите спросить."
        case .permission: return "Разрешите SkyDrive запись экрана в системных настройках macOS."
        case .shielded: return "Снимки и чтение текста для этого окна недоступны."
        case .active: return "Скажите «Что было на экране?» для чтения предыдущего кадра."
        default: return "Когда окно станет доступно, зрение возобновится автоматически."
        }
    }

    private func example(_ title: String, _ detail: String, icon: String) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon).frame(width: 24).foregroundStyle(SettingsInk.muted)
                .accessibilityHidden(true)
            SettingsLine("«\(title)»", detail) { EmptyView() }
        }
    }
}
