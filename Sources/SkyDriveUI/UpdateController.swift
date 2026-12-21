import AppKit
import Foundation
import SkyDriveCore

/// Checks GitHub at launch and every 6 hours, downloads and verifies a newer build by itself,
/// and restarts into it at the first quiet moment (nothing running, not listening, setup closed).
@MainActor
public final class UpdateController {
    public var canRestartNow: () -> Bool = { true }
    public var onNote: (String) -> Void = { _ in }

    public static let autoKey = "skydrive.update.auto"
    static let installedKey = "skydrive.update.installed"
    public static var automatic: Bool { UserDefaults.standard.object(forKey: autoKey) as? Bool ?? true }

    private var timer: Timer?
    private var busy = false
    private var ready: (app: URL, version: AppVersion)?
    /// Notes of the downloaded release, and the version whose changes were already shown.
    private var readyNotes = ""
    private var announced: String?

    public init() {}

    public func start() {
        if let v = UserDefaults.standard.string(forKey: Self.installedKey), v == AppVersion.current?.description {
            UserDefaults.standard.removeObject(forKey: Self.installedKey)
            onNote("Обновлено до \(v)")
        }
        guard Self.automatic else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.check(manual: false) }
        timer = Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.check(manual: false) }
        }
        // A downloaded update waits for a quiet moment.
        Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.installIfQuiet() }
        }
    }

    public func check(manual: Bool) {
        if let ready, manual { installNowOrLater(ready.app, ready.version); return }
        guard !busy, let current = AppVersion.current else { return }
        busy = true
        Task {
            defer { busy = false }
            do {
                guard let release = try await AppUpdater.latest(current: current) else {
                    if manual { onNote("Установлена последняя версия \(current)") }
                    return
                }
                _ = try AppUpdater.installLocation()      // fails before downloading when it could not be installed
                if manual { onNote("Скачиваю \(release.version)…") }
                let app = try await AppUpdater.prepare(release)
                ready = (app, release.version)
                readyNotes = release.notes
                if manual { installNowOrLater(app, release.version) } else { installIfQuiet() }
            } catch {
                if manual { onNote(error.localizedDescription) }
            }
        }
    }

    /// «Проверить обновления» by hand: restarts at once only when nothing is running; otherwise the update waits
    /// for the quiet moment (the timer above installs it) instead of cutting a command off.
    private func installNowOrLater(_ app: URL, _ version: AppVersion) {
        guard canRestartNow() else { onNote("Обновление \(version) готово. Установлю, когда агент закончит"); return }
        // The changes are shown first; the restart follows a few seconds later, and only if the agent is still idle.
        onNote(ReleaseNotes.announcement(version: version.description, notes: readyNotes))
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            MainActor.assumeIsolated { if self?.canRestartNow() == true { self?.install(app, version) } }
        }
    }

    /// The quiet moment comes twice: the first time the changes are shown, the next one (30 s later) restarts.
    private func installIfQuiet() {
        guard let ready, canRestartNow() else { return }
        if announced != ready.version.description {
            announced = ready.version.description
            onNote(ReleaseNotes.announcement(version: ready.version.description, notes: readyNotes))
            return
        }
        install(ready.app, ready.version)
    }

    private func install(_ app: URL, _ version: AppVersion) {
        do {
            let location = try AppUpdater.installLocation()
            try AppUpdater.install(app, over: location)
            UserDefaults.standard.set(version.description, forKey: Self.installedKey)
            ready = nil
            NSApp.terminate(nil)
        } catch {
            ready = nil
            onNote(error.localizedDescription)
        }
    }
}
