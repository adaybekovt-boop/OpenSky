import FluidAudio
import Foundation

/// The local voice models: speech to text (GigaAM-v4, ~240 MB, or the older Parakeet, ~460 MB) and Silero VAD (end of speech).
/// GigaAM lives in ~/Library/Application Support/SkyDrive/GigaAM, the others in …/FluidAudio/Models. Downloaded once.
public enum VoiceModels {
    static var modelsDirectory: URL { AsrModels.defaultCacheDirectory(for: .v3).deletingLastPathComponent() }

    /// Where the app downloads GigaAM-v4 from (a release asset of the project).
    public static let gigaURL = URL(string: "https://github.com/adaybekovt-boop/SKYNT/releases/download/models-gigaam-v4/v4_ctc_int8.onnx")!

    static var vadInstalled: Bool {
        let vad = modelsDirectory.appendingPathComponent("silero-vad")
        let items = (try? FileManager.default.contentsOfDirectory(atPath: vad.path)) ?? []
        return items.contains { $0.hasSuffix(".mlmodelc") }
    }

    public static var isInstalled: Bool {
        let speech = GigaAMASR.isInstalled || AsrModels.modelsExist(at: AsrModels.defaultCacheDirectory(for: .v3), version: .v3)
        return speech && vadInstalled
    }

    /// Downloads what is missing: GigaAM-v4 first; if it cannot be had, Parakeet. `progress` gets 0…1, on any queue.
    public static func install(progress: @escaping @Sendable (Double) -> Void) async throws {
        progress(0.01)
        if !GigaAMASR.isInstalled {
            do { try await installGiga(progress: { progress(0.01 + $0 * 0.9) }) }
            catch {
                _ = try await AsrModels.download(version: .v3) { p in progress(0.01 + p.fractionCompleted * 0.9) }
            }
        }
        _ = try await VadManager(config: .default)
        progress(1)
    }

    /// The model file, checked by its SHA-256 before it is put in place.
    static func installGiga(progress: @escaping @Sendable (Double) -> Void) async throws {
        let (tmp, response) = try await URLSession.shared.download(from: gigaURL)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw GigaAMASR.error("модель не скачалась") }
        progress(0.9)
        let data = try Data(contentsOf: tmp, options: .mappedIfSafe)
        let digest = SHA256Hex.of(data)
        guard digest == GigaAMASR.modelSHA256 else { throw GigaAMASR.error("модель повреждена") }
        try FileManager.default.createDirectory(at: GigaAMASR.directory, withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: GigaAMASR.modelURL)
        try FileManager.default.moveItem(at: tmp, to: GigaAMASR.modelURL)
        progress(1)
    }
}

import CryptoKit

enum SHA256Hex {
    static func of(_ data: Data) -> String { SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
}
