import FluidAudio
import Foundation

/// The two local voice models: Parakeet (speech to text, ~460 MB) and Silero VAD (end of speech).
/// Both live in ~/Library/Application Support/FluidAudio/Models and are downloaded once.
public enum VoiceModels {
    static var modelsDirectory: URL { AsrModels.defaultCacheDirectory(for: .v3).deletingLastPathComponent() }

    public static var isInstalled: Bool {
        guard AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3) else { return false }
        let vad = modelsDirectory.appendingPathComponent("silero-vad")
        let items = (try? FileManager.default.contentsOfDirectory(atPath: vad.path)) ?? []
        return items.contains { $0.hasSuffix(".mlmodelc") }
    }

    /// Downloads what is missing. `progress` gets 0…1, on any queue.
    public static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        progress(0.01)
        _ = try await AsrModels.download(version: .v3) { p in progress(0.01 + p.fractionCompleted * 0.94) }
        _ = try await VadManager(config: .default)
        progress(1)
    }
}
