import SkyDriveCore
import SwiftUI

/// What is missing right now, one action each. Nothing missing: the block is not there.
struct SettingsAttention: View {
    @ObservedObject var model: SettingsModel
    @ObservedObject private var voice = VoiceInstaller.shared

    var body: some View {
        if !model.missingAccess.isEmpty || voice.state != .done {
            SettingsBlock("Нужно внимание") {
                ForEach(model.missingAccess, id: \.self) { kind in
                    access(kind)
                    if kind != model.missingAccess.last || voice.state != .done { Divider() }
                }
                voiceRow
            }
        }
    }

    private func access(_ kind: PermissionKind) -> some View {
        SettingsLine(kind == .microphone ? "Микрофон выключен для SkyDrive" : "Нет Универсального доступа",
                     kind == .microphone ? "Печатать команды можно и без него."
                        : "Без него SkyDrive не нажимает кнопки в других приложениях.") {
            Button("Открыть настройки macOS") { model.open(kind) }
                .buttonStyle(SettingsActionStyle(primary: true))
                .accessibilityLabel("Открыть настройки macOS — \(kind.title)")
        }
    }

    @ViewBuilder private var voiceRow: some View {
        switch voice.state {
        case .missing:
            SettingsLine("Голосовая модель не скачана", "460 МБ, распознаёт речь на этом Mac. Печатать можно и без неё.") {
                Button("Скачать") { voice.start() }.buttonStyle(SettingsActionStyle())
            }
        case .working(let progress):
            SettingsLine("Скачиваю голосовую модель",
                         progress.map { "\(Int($0 * 100))% из 460 МБ. Печатать можно уже сейчас." } ?? "Печатать можно уже сейчас.") {
                ProgressView(value: progress ?? 0)
                    .frame(width: 120)
                    .accessibilityLabel("Загрузка голосовой модели")
            }
        case .failed(let message):
            SettingsLine("Голосовая модель не скачана", message) {
                Button("Повторить") { voice.start() }.buttonStyle(SettingsActionStyle(primary: true))
            }
        case .done:
            EmptyView()
        }
    }
}
