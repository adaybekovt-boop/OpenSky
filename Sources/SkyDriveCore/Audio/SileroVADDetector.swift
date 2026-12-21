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
    private let score: (@Sendable ([Float]) async throws -> Float)?

    // Per-utterance streaming state
    private var sileroState: VadStreamState = .initial()
    private var pendingSileroSamples: [Float] = []
    private var totalProcessedSamples: Int = 0
    private var speechStarted: Bool = false
    private var speechStartSample: Int = 0
    private var lastSpeechSample: Int = 0
    private var reportedStart = false
    private var lastSileroProbability: Float = 0
    private var totalVadComputeMs: Double = 0
    private var generation = 0
    private var evidence: SpeechEvidence
    private var activityRMS: Float?
    private var backgroundRMS: Float = 0

    // A reset can interleave with asynchronous inference. Its late result must
    // never re-arm the next capture, even if the new recording already started.
    func releaseSamples() {
        generation &+= 1
        backgroundRMS = 0
        pendingSileroSamples = []
        speechStarted = false
        reportedStart = false
        lastSpeechSample = 0
        evidence.reset()
        activityRMS = nil
    }

    public init(settings: SileroVADSettings = SileroVADSettings()) {
        self.settings = settings
        self.score = nil
        self.evidence = SpeechEvidence()
    }

    /// Substitute only neural inference. Framing, speech evidence and endpoint logic stay on the live path.
    init(settings: SileroVADSettings = SileroVADSettings(), cues: SpeechEvidence.Cues = .bundled,
         score: @escaping @Sendable ([Float]) async throws -> Float) {
        self.settings = settings
        self.evidence = SpeechEvidence(cues: cues)
        self.score = score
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
        releaseSamples()
        let id = generation
        if let manager = vadManager {
            let state = await manager.makeStreamState()
            guard id == generation else { return }
            sileroState = state
        } else {
            sileroState = .initial()
        }
        pendingSileroSamples.removeAll(keepingCapacity: true)
        totalProcessedSamples = 0
        speechStarted = false
        speechStartSample = 0
        lastSpeechSample = 0
        reportedStart = false
        lastSileroProbability = 0
        totalVadComputeMs = 0
    }

    /// Feeds raw 16 kHz mono Float32 samples (typically 512 samples = 32 ms) and returns any VAD transitions.
    public func process(samples: [Float]) async throws -> [VADEvent] {
        guard vadManager != nil || score != nil else {
            throw NSError(domain: "SkyDrive.VAD", code: 1, userInfo: [NSLocalizedDescriptionKey: "SileroVADDetector not initialized"])
        }
        guard !samples.isEmpty else { return [] }

        var events: [VADEvent] = []
        let id = generation
        let step = min(Self.sileroChunkSize, max(1, settings.subFrameSamples))
        var offset = 0

        let segConfig = VadSegmentationConfig(
            minSpeechDuration: settings.minSpeechDurationMs / 1000.0,
            minSilenceDuration: settings.silenceThresholdMs / 1000.0,
            speechPadding: 0.05,
            negativeThreshold: settings.silenceProbabilityThreshold
        )

        while offset < samples.count {
            let end = min(samples.count, offset + step, offset + Self.sileroChunkSize - pendingSileroSamples.count)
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
                let probability: Float
                if let score {
                    probability = try await score(chunk)
                } else if let manager = vadManager {
                    let result = try await manager.processStreamingChunk(
                        chunk, state: sileroState, config: segConfig, returnSeconds: false
                    )
                    guard generation == id else { throw CancellationError() }
                    sileroState = result.state
                    probability = result.probability
                } else { throw CancellationError() }
                guard generation == id else { throw CancellationError() }
                let dt = t0.duration(to: clock.now)
                let ms = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
                totalVadComputeMs += ms

                lastSileroProbability = probability

                let weak = probability < settings.speechProbabilityThreshold
                // Ambient mode's raised threshold can miss a quiet word. Allow
                // the calibrated default only with stronger acoustic evidence.
                let candidate = probability.isFinite && (!weak || (settings.speechProbabilityThreshold == 0.62 && probability >= 0.45))
                if !candidate {
                    evidence.reset()
                    if !speechStarted {
                        let rms = Self.computeRMS(chunk)
                        if rms.isFinite { backgroundRMS += (rms - backgroundRMS) * 0.25 }
                    }
                }
                if candidate, speechStarted || evidence.accepts(chunk, weak: weak) {
                    // Estimate the tail from the voice level and pre-phrase floor.
                    // A quieter block must not train the threshold down into hiss.
                    let level = Self.computeRMS(chunk)
                    if level > 0, level.isFinite {
                        let floor = min(backgroundRMS * 1.8, level * 0.7)
                        activityRMS = min(settings.subFrameSilenceRMS, max(activityRMS ?? 0, floor, level * 0.35))
                    }
                    if !speechStarted {
                        speechStarted = true
                        // A short onset can straddle two candidate blocks. Include the
                        // frames that actually supported this decision in its duration.
                        speechStartSample = max(0, frameEndSample - Self.sileroChunkSize - evidence.precedingSamples)
                        lastSpeechSample = speechStartSample
                    }
                    // Find exact last active 32 ms sub-frame inside this 256 ms Silero speech chunk
                    let activeSubEnd = Self.lastActiveSubframeEnd(
                        in: chunk,
                        chunkStartSample: max(0, frameEndSample - Self.sileroChunkSize),
                        subFrameSize: step,
                        rmsThreshold: activityRMS ?? settings.subFrameSilenceRMS
                    )
                    if activeSubEnd > lastSpeechSample, activeSubEnd > frameEndSample - Self.sileroChunkSize {
                        lastSpeechSample = activeSubEnd
                    }
                }
            }

            totalProcessedSamples = frameEndSample

            // Sub-frame activity tracking between 256 ms Silero chunks once Silero has confirmed speech
            if speechStarted && frameRMS >= (activityRMS ?? settings.subFrameSilenceRMS) {
                lastSpeechSample = frameEndSample
            }

            // Check end-of-utterance silence threshold with 32 ms resolution
            if speechStarted {
                let speechDurationMs = Double(lastSpeechSample - speechStartSample) / Double(Self.sampleRate) * 1000.0
                let silenceDurationMs = Double(totalProcessedSamples - lastSpeechSample) / Double(Self.sampleRate) * 1000.0

                // Publish only after the configured minimum. A shorter candidate
                // must not leave interim, replay or barge-in waiting indefinitely.
                if !reportedStart, speechDurationMs >= settings.minSpeechDurationMs {
                    reportedStart = true
                    events.append(.speechStarted(sampleIndex: speechStartSample))
                }
                if silenceDurationMs >= settings.silenceThresholdMs {
                    if reportedStart {
                        events.append(.speechEnded(
                            lastSpeechSample: lastSpeechSample,
                            detectedAtSample: totalProcessedSamples,
                            vadComputeMs: totalVadComputeMs
                        ))
                    }
                    // Reset speech active flags for next utterance while preserving Silero model instance
                    speechStarted = false
                    reportedStart = false
                    evidence.reset()
                    activityRMS = nil
                }
            }
        }

        return events
    }

    /// A push-to-talk release may fall between inference windows. Pad only
    /// the detector's last window, never the PCM supplied to the recognizer.
    func finishHeldSpeech() async throws -> Bool {
        if reportedStart { return true }
        guard !pendingSileroSamples.isEmpty else { return false }
        let padding = Self.sileroChunkSize - pendingSileroSamples.count
        let events = try await process(samples: Array(repeating: 0, count: padding))
        return reportedStart || !events.isEmpty
    }

    public func currentProbability() -> Float {
        lastSileroProbability
    }

    public func isCurrentlySpeaking() -> Bool {
        reportedStart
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
