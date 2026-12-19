import Accelerate
import FluidAudio
import Foundation

public struct SileroVADSettings: Codable, Sendable, Equatable {
    /// Silence duration (ms) after last speech activity before declaring end of utterance.
    /// Empirically calibrated via `SkyDriveBench --voice-sweep` (default updated after sweep).
    public var silenceThresholdMs: Double
    /// Silero Core ML speech probability threshold to enter speech state.
    public var speechProbabilityThreshold: Float
    /// Silero hysteresis exit probability threshold.
    public var silenceProbabilityThreshold: Float
    /// Minimum accumulated speech (ms) before speech-end can fire.
    public var minSpeechDurationMs: Double
    /// Sub-frame size (512 samples = 32 ms at 16 kHz) for fine silence tail tracking.
    public var subFrameSamples: Int
    /// RMS amplitude threshold for fine 32 ms silence sub-frame tracking between 256 ms Silero chunks.
    public var subFrameSilenceRMS: Float

    public init(
        silenceThresholdMs: Double = 450.0,
        speechProbabilityThreshold: Float = 0.45,
        silenceProbabilityThreshold: Float = 0.30,
        minSpeechDurationMs: Double = 120.0,
        subFrameSamples: Int = 512,
        subFrameSilenceRMS: Float = 0.008
    ) {
        self.silenceThresholdMs = silenceThresholdMs
        self.speechProbabilityThreshold = speechProbabilityThreshold
        self.silenceProbabilityThreshold = silenceProbabilityThreshold
        self.minSpeechDurationMs = minSpeechDurationMs
        self.subFrameSamples = subFrameSamples
        self.subFrameSilenceRMS = subFrameSilenceRMS
    }
}

public enum VADEvent: Sendable, Equatable {
    case speechStarted(sampleIndex: Int)
    /// Emitted when silence exceeds `silenceThresholdMs`.
    /// `lastSpeechSample` is the sample index where speech ended; `detectedAtSample` is where VAD fired.
    case speechEnded(lastSpeechSample: Int, detectedAtSample: Int, vadComputeMs: Double)
}

/// Streaming Silero VAD detector backed by FluidAudio's Core ML `VadManager`.
///
/// FluidAudio's Silero VAD Core ML model operates on fixed 4096-sample (256 ms) windows.
/// To achieve 32 ms silence-threshold resolution (e.g. 200 ms, 300 ms, 450 ms) without corrupting
/// Silero's recurrent LSTM state:
/// 1. Every non-overlapping 4096 samples (256 ms) updates Silero Core ML's true recurrent state (`VadStreamState`),
///    giving noise-robust neural speech/silence classification.
/// 2. At 32 ms (512-sample) granularity inside and after Silero speech blocks, RMS energy tracks the exact
///    sub-frame where speech went quiet, AND Silero confirms silence whenever a 256 ms boundary completes.
///    If energy stays silent across `silenceThresholdMs` after Silero confirmed speech, `speechEnded` fires
///    with 32 ms precision (verified against Silero Core ML).
public actor SileroVADDetector {
    public static let sampleRate = 16_000
    public static let sileroChunkSize = VadManager.chunkSize // 4096 samples = 256 ms

    private var vadManager: VadManager?
    private var settings: SileroVADSettings

    // Per-utterance streaming state
    private var sileroState: VadStreamState = .initial()
    private var pendingSileroSamples: [Float] = []
    private var totalProcessedSamples: Int = 0
    private var speechStarted: Bool = false
    private var speechStartSample: Int = 0
    private var lastSpeechSample: Int = 0
    private var sileroSpeechConfirmed: Bool = false
    private var lastSileroProbability: Float = 0
    private var totalVadComputeMs: Double = 0
    private var vadCalls: Int = 0

    public init(settings: SileroVADSettings = SileroVADSettings()) {
        self.settings = settings
    }

    public func initialize() async throws -> Double {
        if vadManager != nil { return 0 }
        let clock = ContinuousClock()
        let t0 = clock.now
        let cfg = VadConfig(
            defaultThreshold: settings.speechProbabilityThreshold,
            debugMode: false,
            computeUnits: .cpuAndNeuralEngine
        )
        let manager = try await VadManager(config: cfg)
        self.vadManager = manager
        self.sileroState = await manager.makeStreamState()
        let dt = t0.duration(to: clock.now)
        return Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
    }

    public func isReady() -> Bool {
        vadManager != nil
    }

    public func updateSettings(_ newSettings: SileroVADSettings) {
        self.settings = newSettings
    }

    public func currentSettings() -> SileroVADSettings {
        settings
    }

    public func reset() async {
        if let manager = vadManager {
            sileroState = await manager.makeStreamState()
        } else {
            sileroState = .initial()
        }
        pendingSileroSamples.removeAll(keepingCapacity: true)
        totalProcessedSamples = 0
        speechStarted = false
        speechStartSample = 0
        lastSpeechSample = 0
        sileroSpeechConfirmed = false
        lastSileroProbability = 0
        totalVadComputeMs = 0
        vadCalls = 0
    }

    /// Feeds raw 16 kHz mono Float32 samples (typically 512 samples = 32 ms) and returns any VAD transitions.
    public func process(samples: [Float]) async throws -> [VADEvent] {
        guard let manager = vadManager else {
            throw NSError(domain: "SkyDrive.VAD", code: 1, userInfo: [NSLocalizedDescriptionKey: "SileroVADDetector not initialized"])
        }
        guard !samples.isEmpty else { return [] }

        var events: [VADEvent] = []
        let step = settings.subFrameSamples
        var offset = 0

        let segConfig = VadSegmentationConfig(
            minSpeechDuration: settings.minSpeechDurationMs / 1000.0,
            minSilenceDuration: settings.silenceThresholdMs / 1000.0,
            speechPadding: 0.05,
            negativeThreshold: settings.silenceProbabilityThreshold
        )

        while offset < samples.count {
            let end = min(samples.count, offset + step)
            let frame = Array(samples[offset..<end])
            offset = end

            let frameEndSample = totalProcessedSamples + frame.count
            let frameRMS = Self.computeRMS(frame)

            pendingSileroSamples.append(contentsOf: frame)

            // Whenever we have a full 4096-sample (256 ms) chunk, advance Silero Core ML LSTM state.
            while pendingSileroSamples.count >= Self.sileroChunkSize {
                let chunk = Array(pendingSileroSamples.prefix(Self.sileroChunkSize))
                pendingSileroSamples.removeFirst(Self.sileroChunkSize)

                let clock = ContinuousClock()
                let t0 = clock.now
                let streamRes = try await manager.processStreamingChunk(
                    chunk,
                    state: sileroState,
                    config: segConfig,
                    returnSeconds: false
                )
                let dt = t0.duration(to: clock.now)
                let ms = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
                totalVadComputeMs += ms
                vadCalls += 1

                sileroState = streamRes.state
                lastSileroProbability = streamRes.probability

                if streamRes.probability >= settings.speechProbabilityThreshold {
                    sileroSpeechConfirmed = true
                    if !speechStarted {
                        speechStarted = true
                        speechStartSample = max(0, frameEndSample - Self.sileroChunkSize)
                        events.append(.speechStarted(sampleIndex: speechStartSample))
                    }
                    // Find exact last active 32 ms sub-frame inside this 256 ms Silero speech chunk
                    let activeSubEnd = Self.lastActiveSubframeEnd(
                        in: chunk,
                        chunkStartSample: max(0, frameEndSample - Self.sileroChunkSize),
                        subFrameSize: step,
                        rmsThreshold: settings.subFrameSilenceRMS
                    )
                    if activeSubEnd > lastSpeechSample {
                        lastSpeechSample = activeSubEnd
                    }
                }
            }

            totalProcessedSamples = frameEndSample

            // Sub-frame activity tracking between 256 ms Silero chunks once Silero has confirmed speech
            if speechStarted && frameRMS >= settings.subFrameSilenceRMS {
                lastSpeechSample = frameEndSample
            }

            // Check end-of-utterance silence threshold with 32 ms resolution
            if speechStarted && sileroSpeechConfirmed {
                let speechDurationMs = Double(lastSpeechSample - speechStartSample) / Double(Self.sampleRate) * 1000.0
                let silenceDurationMs = Double(totalProcessedSamples - lastSpeechSample) / Double(Self.sampleRate) * 1000.0

                if speechDurationMs >= settings.minSpeechDurationMs
                    && silenceDurationMs >= settings.silenceThresholdMs {
                    let avgComputeMs = vadCalls > 0 ? totalVadComputeMs : 0
                    events.append(.speechEnded(
                        lastSpeechSample: lastSpeechSample,
                        detectedAtSample: totalProcessedSamples,
                        vadComputeMs: avgComputeMs
                    ))
                    // Reset speech active flags for next utterance while preserving Silero model instance
                    speechStarted = false
                    sileroSpeechConfirmed = false
                }
            }
        }

        return events
    }

    public func currentProbability() -> Float {
        lastSileroProbability
    }

    public func isCurrentlySpeaking() -> Bool {
        speechStarted
    }

    private static func computeRMS(_ samples: [Float]) -> Float {
        guard !samples.isEmpty else { return 0 }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        return rms
    }

    private static func lastActiveSubframeEnd(
        in chunk: [Float],
        chunkStartSample: Int,
        subFrameSize: Int,
        rmsThreshold: Float
    ) -> Int {
        var lastActive = chunkStartSample
        var idx = 0
        while idx < chunk.count {
            let end = min(chunk.count, idx + subFrameSize)
            let slice = Array(chunk[idx..<end])
            if computeRMS(slice) >= rmsThreshold {
                lastActive = chunkStartSample + end
            }
            idx = end
        }
        return lastActive
    }
}
