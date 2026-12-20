import Foundation
import SkyDriveCore

/// The 460 MB voice model downloads in the background, whichever window asked for it: closing the setup screen
/// does not stop it, and typed commands work meanwhile.
@MainActor
public final class VoiceInstaller: ObservableObject {
    public static let shared = VoiceInstaller()

    @Published public private(set) var state: SetupState = VoiceModels.isInstalled ? .done : .missing
    /// Called once the model is in place (the app says the voice is ready).
    public var onInstalled: (@MainActor () -> Void)?
    private var task: Task<Void, Never>?

    public var isWorking: Bool { if case .working = state { return true } else { return false } }

    /// Starts the download when the model is missing. Safe to call again while it runs.
    public func start() {
        if VoiceModels.isInstalled { state = .done; return }
        guard task == nil else { return }
        state = .working(0)
        task = Task { [weak self] in
            do {
                try await VoiceModels.install { p in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { if let self, self.isWorking { self.state = .working(p) } }
                    }
                }
                self?.state = .done
                self?.task = nil
                self?.onInstalled?()
            } catch {
                self?.state = .failed("Не скачалось. Проверьте интернет и нажмите ещё раз.")
                self?.task = nil
            }
        }
    }
}
