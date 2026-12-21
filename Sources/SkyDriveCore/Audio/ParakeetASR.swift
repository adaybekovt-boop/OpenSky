import FluidAudio
import Foundation

public struct ASRTranscription: Sendable, Equatable {
    public let rawText: String
    public let normalizedText: String
    public let durationMs: Double
    public let confidence: Float
    public let audioDurationSeconds: Double

    public init(
        rawText: String,
        normalizedText: String,
        durationMs: Double,
        confidence: Float,
        audioDurationSeconds: Double
    ) {
        self.rawText = rawText
        self.normalizedText = normalizedText
        self.durationMs = durationMs
        self.confidence = confidence
        self.audioDurationSeconds = audioDurationSeconds
    }
}

public protocol SpeechRecognizer: Sendable {
    func isReady() async -> Bool
    func transcribe(_ samples16k: [Float], reuse: BatchWindowReuseContext?) async throws -> ASRTranscription
}

/// Local Parakeet TDT v3 (Core ML on Apple Neural Engine) via FluidAudio.
/// Supports Russian + 24 other European languages with decode-time hotword biasing
/// populated directly from `AppCatalog`.
/// When GigaAM-v4 is installed (GigaAMASR.isInstalled) it does the recognition instead: much better Russian.
public actor ParakeetASR: SpeechRecognizer {
    private var asrManager: AsrManager?
    private var customVocabularyTerms: [CustomVocabularyTerm] = []
    private var giga: GigaAMASR?

    public init() {}

    public func isReady() -> Bool {
        giga != nil || asrManager != nil
    }

    /// Which recogniser answers: "GigaAM-v4" or "Parakeet v3".
    public var engineName: String { giga != nil ? "GigaAM-v4" : "Parakeet v3" }

    /// Downloads (if not cached locally in ~/Library/Application Support/FluidAudio) and loads Parakeet TDT v3 Core ML.
    /// Also applies `AppCatalog` hotword biasing and runs a quick ANE warm-up pass.
    public func initialize(catalog: AppCatalog? = nil) async throws -> (loadMs: Double, warmupMs: Double) {
        if asrManager != nil || giga != nil { return (0, 0) }
        if GigaAMASR.isInstalled {
            let g = GigaAMASR()
            do {
                let ms = try await g.load()
                giga = g
                return (ms, 0)
            } catch {
                // A broken model or runtime: speech still works through Parakeet.
                FileHandle.standardError.write(Data("GigaAM: \(error.localizedDescription); Parakeet instead\n".utf8))
            }
        }

        let clock = ContinuousClock()
        let t0 = clock.now
        let models = try await AsrModels.downloadAndLoad(version: .v3)
        let manager = AsrManager(config: .default, models: models)
        let loadDt = t0.duration(to: clock.now)
        let loadMs = Double(loadDt.components.seconds) * 1000.0 + Double(loadDt.components.attoseconds) / 1e15

        // Build decode-time hotword biasing terms from AppCatalog + common sites/commands
        var terms: [CustomVocabularyTerm] = [
            CustomVocabularyTerm(text: "Brave", weight: 2.5),
            CustomVocabularyTerm(text: "Safari", weight: 2.5),
            CustomVocabularyTerm(text: "YouTube", weight: 2.5),
            CustomVocabularyTerm(text: "Unreal Engine", weight: 2.5),
            CustomVocabularyTerm(text: "SwiftUI", weight: 2.5),
            CustomVocabularyTerm(text: "GitHub", weight: 2.5),
            CustomVocabularyTerm(text: "Google", weight: 2.0),
            CustomVocabularyTerm(text: "Finder", weight: 2.5),
            CustomVocabularyTerm(text: "AXTerminator", weight: 2.5),
            CustomVocabularyTerm(text: "Apple Silicon", weight: 2.0),
            CustomVocabularyTerm(text: "macOS Accessibility", weight: 2.0),
            CustomVocabularyTerm(text: "apple.com", weight: 2.0),
        ]
        if let catalog {
            var seen = Set(terms.map { $0.text.lowercased() })
            for entry in catalog.entries {
                for name in [entry.englishName, entry.localizedName] where name.count >= 3 {
                    let key = name.lowercased()
                    if seen.insert(key).inserted {
                        terms.append(CustomVocabularyTerm(text: name, weight: 1.8))
                    }
                }
            }
        }
        self.customVocabularyTerms = terms
        await manager.setCustomVocabulary(terms)
        self.asrManager = manager

        // Warm-up pass on 1.1 s of silence so first real voice command doesn't pay Core ML cold-compile penalty
        let w0 = clock.now
        let dummy = Array(repeating: Float(0), count: 17_600)
        var warmState = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        _ = try? await manager.transcribe(dummy, decoderState: &warmState, language: nil)
        let wDt = w0.duration(to: clock.now)
        let warmupMs = Double(wDt.components.seconds) * 1000.0 + Double(wDt.components.attoseconds) / 1e15

        return (loadMs, warmupMs)
    }

    public func transcribe(
        _ samples16k: [Float],
        reuse: BatchWindowReuseContext? = nil
    ) async throws -> ASRTranscription {
        if let giga {
            let clock = ContinuousClock()
            let t0 = clock.now
            let raw = try await giga.transcribe(samples16k)
            let dt = t0.duration(to: clock.now)
            let ms = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
            return ASRTranscription(
                rawText: raw,
                normalizedText: SpeechTextProcessor.normalizeASRPhonetics(raw),
                durationMs: ms,
                confidence: 1,
                audioDurationSeconds: Double(samples16k.count) / 16_000.0
            )
        }
        guard let manager = asrManager else {
            throw NSError(domain: "SkyDrive.ASR", code: 1, userInfo: [NSLocalizedDescriptionKey: "ParakeetASR not initialized"])
        }
        // Parakeet TDT requires at least ~1.0s (16,000 samples); pad short utterances cleanly with trailing zeros.
        let minSamples = 16_000
        let inputSamples: [Float]
        if samples16k.count < minSamples {
            var padded = samples16k
            padded.append(contentsOf: Array(repeating: Float(0), count: minSamples - samples16k.count))
            inputSamples = padded
        } else {
            inputSamples = samples16k
        }

        let clock = ContinuousClock()
        let t0 = clock.now
        var state = TdtDecoderState.make(decoderLayers: await manager.decoderLayerCount)
        // Use language: nil (multilingual v3) so Russian speech + Latin app names ("Brave", "YouTube", "Safari") both decode cleanly.
        let result = try await manager.transcribe(
            inputSamples,
            decoderState: &state,
            language: nil,
            reuse: reuse
        )
        let dt = t0.duration(to: clock.now)
        let ms = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15

        let raw = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = SpeechTextProcessor.normalizeASRPhonetics(raw)

        return ASRTranscription(
            rawText: raw,
            normalizedText: normalized,
            durationMs: ms,
            confidence: result.confidence,
            audioDurationSeconds: Double(samples16k.count) / 16_000.0
        )
    }
}
