import FluidAudio
import Foundation

public struct InterimUpdate: Sendable, Equatable {
    public let rawText: String
    public let normalizedText: String
    public let routeName: String?
    public let isReversible: Bool
    public let isIncomplete: Bool
    public let asrDurationMs: Double
    public let audioSeconds: Double
}

public struct VoiceSessionConfig: Codable, Sendable, Equatable {
    public var vadSettings: SileroVADSettings
    /// How often (ms) the accumulated audio buffer is re-transcribed while speaking.
    public var interimIntervalMs: Double
    /// Minimum buffered speech (ms) before running the first interim re-transcription.
    public var minInterimAudioMs: Double
    /// Permit early execution on an incomplete/interim utterance ONLY for reversible commands
    /// after `earlyStartStableCount` identical consecutive interim matches and no incomplete cues.
    /// Off by default until verified safe against self-corrections.
    public var allowEarlyStart: Bool
    public var earlyStartStableCount: Int

    public init(
        vadSettings: SileroVADSettings = SileroVADSettings(),
        interimIntervalMs: Double = 300.0,
        minInterimAudioMs: Double = 700.0,
        allowEarlyStart: Bool = false,
        earlyStartStableCount: Int = 2
    ) {
        self.vadSettings = vadSettings
        self.interimIntervalMs = interimIntervalMs
        self.minInterimAudioMs = minInterimAudioMs
        self.allowEarlyStart = allowEarlyStart
        self.earlyStartStableCount = earlyStartStableCount
    }
}

public struct VoiceCommandOutcome: Sendable {
    public let rawTranscript: String
    public let finalTranscript: String
    public let selfCorrection: SelfCorrectionResult
    public let interimUpdates: [InterimUpdate]
    public let vadPauseMs: Double
    public let vadComputeMs: Double
    public let asrDurationMs: Double
    public let triggeredEarly: Bool
    public let execution: ExecutionOutcome?
    /// The phrase was «да» / «нет» to an open question, not a command.
    public var answeredConfirmation = false
}

/// Orchestrates WarmMicrophone -> SileroVADDetector -> ParakeetASR (interim + final) -> CommandRouter -> ExecutionEngine.
public actor VoiceSessionController {
    public let microphone: WarmMicrophone
    public let vad: SileroVADDetector
    public let asr: ParakeetASR
    public let runtime: SkyDriveRuntime
    public var config: VoiceSessionConfig

    private var activeRecordingBuffer: [Float] = []
    private var recordingStartInstant: ContinuousClock.Instant?
    private var captureTimeline = AudioCaptureTimeline()
    private var previewMemo = InterimPreviewMemo<ExecutionPlan?>()
    private var lastSpeechInstant: ContinuousClock.Instant?
    private var interimTask: Task<Void, Never>?
    private var isListening = false
    private var captureID = 0
    private var chunks: AsyncStream<AudioChunk>.Continuation?
    private var onFailure: (@Sendable (String) -> Void)?
    private var beforeExecution: (@MainActor @Sendable () -> Void)?
    private var reuseContext: BatchWindowReuseContext?
    private var interimHistory: [InterimUpdate] = []
    private var lastInterimRouteKey: String?
    private var stableRouteStreak: Int = 0
    private var earlyStarted: Bool = false
    private var lastInterimSampleCount = 0

    private var onInterimCallback: (@Sendable (InterimUpdate) -> Void)?
    private var onFinalCallback: (@Sendable (VoiceCommandOutcome) -> Void)?
    private var onStatusCallback: (@Sendable (String) -> Void)?

    public init(
        runtime: SkyDriveRuntime,
        microphone: WarmMicrophone = WarmMicrophone(),
        vad: SileroVADDetector = SileroVADDetector(),
        asr: ParakeetASR = ParakeetASR(),
        config: VoiceSessionConfig = VoiceSessionConfig()
    ) {
        self.runtime = runtime
        self.microphone = microphone
        self.vad = vad
        self.asr = asr
        self.config = config
    }

    public func updateConfig(_ newConfig: VoiceSessionConfig) async {
        self.config = newConfig
        await vad.updateSettings(newConfig.vadSettings)
    }

    public func setCallbacks(
        onInterim: (@Sendable (InterimUpdate) -> Void)? = nil,
        onFinal: (@Sendable (VoiceCommandOutcome) -> Void)? = nil,
        onStatus: (@Sendable (String) -> Void)? = nil,
        onFailure: (@Sendable (String) -> Void)? = nil,
        beforeExecution: (@MainActor @Sendable () -> Void)? = nil
    ) {
        self.onInterimCallback = onInterim
        self.onFinalCallback = onFinal
        self.onStatusCallback = onStatus
        self.onFailure = onFailure
        self.beforeExecution = beforeExecution
    }

    /// Pre-loads Silero VAD + Parakeet v3 Core ML and warms up the microphone engine ahead of hotkey press.
    public func prepareAll(warmMic: Bool = true) async throws -> (vadLoadMs: Double, asrLoadMs: Double, asrWarmupMs: Double, micWarmMs: Double) {
        onStatusCallback?("Загрузка Silero VAD и Parakeet v3 (Core ML)…")
        await vad.updateSettings(config.vadSettings)
        let vadLoadMs = try await vad.initialize()
        let (asrLoadMs, asrWarmupMs) = try await asr.initialize(catalog: runtime.catalog)
        var micWarmMs: Double = 0
        if warmMic {
            micWarmMs = try microphone.warmUp()
        }
        onStatusCallback?("Голос готов (Silero VAD + Parakeet v3)")
        return (vadLoadMs, asrLoadMs, asrWarmupMs, micWarmMs)
    }

    /// Hotkey start: flips warm microphone capture ON without waiting for hardware startup.
    @discardableResult
    public func startListening() async throws -> Double {
        let mic = microphone
        return try await startListening(using: { try mic.startRecording(onChunk: $0) })
    }

    // The input boundary is injectable so tests never have to start the hardware.
    typealias CaptureStart = @Sendable (@escaping @Sendable (AudioChunk) -> Void) throws -> Double
    @discardableResult
    func startListening(using start: CaptureStart) async throws -> Double {
        if isListening { return 0 }
        captureID += 1
        let id = captureID
        await vad.reset()
        guard id == captureID else { throw CancellationError() }
        try Task.checkCancellation()
        activeRecordingBuffer.removeAll(keepingCapacity: true)
        interimHistory.removeAll(keepingCapacity: true)
        lastInterimRouteKey = nil
        stableRouteStreak = 0
        earlyStarted = false
        reuseContext = BatchWindowReuseContext()
        recordingStartInstant = ContinuousClock().now
        lastSpeechInstant = nil
        captureTimeline.reset()
        previewMemo.reset()
        // A single consumer preserves tap order across VAD awaits, including the pre-roll.
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream()
        let toggleMs = try start { chunk in continuation.yield(chunk) }
        chunks = continuation
        isListening = true
        Task { [weak self] in
            for await chunk in stream {
                guard let self, await self.consume(chunk, id: id) else { break }
            }
        }
        startInterimLoop()
        onStatusCallback?("Слушаю… (старт записи \(String(format: "%.2f", toggleMs)) мс)")
        return toggleMs
    }

    /// Stops active capture while keeping the microphone warm.
    public func stopListening() {
        captureID += 1
        endCapture()
    }

    private func endCapture() {
        chunks?.finish()
        chunks = nil
        isListening = false
        microphone.stopRecording()
        interimTask?.cancel()
        interimTask = nil
    }

    public func isCurrentlyListening() -> Bool {
        isListening
    }

    // MARK: - Live microphone ingestion

    private func consume(_ chunk: AudioChunk, id: Int) async -> Bool {
        guard isListening, id == captureID else { return false }
        activeRecordingBuffer.append(contentsOf: chunk.samples)
        captureTimeline.append(count: chunk.samples.count, capturedAt: chunk.capturedAt)

        do {
            let events = try await vad.process(samples: chunk.samples)
            let vadReturned = ContinuousClock.now
            let speaking = await vad.isCurrentlySpeaking()
            guard isListening, id == captureID else { return false }
            if speaking { lastSpeechInstant = chunk.capturedAt }
            for event in events {
                switch event {
                case .speechStarted:
                    lastSpeechInstant = chunk.capturedAt
                case .speechEnded(let lastSpeechSample, let detectedAtSample, let vadComputeMs):
                    let audioSamples = activeRecordingBuffer
                    let vadPauseMs = Double(detectedAtSample - lastSpeechSample) / 16.0
                    let speechEndInstant = captureTimeline.instant(endSample: lastSpeechSample)
                    endCapture()
                    await finalizeUtterance(
                        id: id, samples: audioSamples,
                        vadPauseMs: vadPauseMs,
                        vadComputeMs: vadComputeMs,
                        speechEndInstant: speechEndInstant, vadDetected: vadReturned
                    )
                    return false
                }
            }
            // Hands-free mode can wait minutes for the first word: silence before speech keeps only its last second.
            if lastSpeechInstant == nil, !speaking, activeRecordingBuffer.count > 32_000 {
                activeRecordingBuffer.removeFirst(activeRecordingBuffer.count - 16_000)
            }
            return true
        } catch {
            guard id == captureID else { return false }
            endCapture()
            fail("Ошибка VAD: \(error.localizedDescription)")
            return false
        }
    }

    private func fail(_ message: String) {
        onStatusCallback?(message)
        onFailure?(message)
    }

    private func startInterimLoop() {
        interimTask?.cancel()
        lastInterimSampleCount = 0
        interimTask = Task { [weak self] in
            while !Task.isCancelled {
                // The pace follows heat, battery and Low Power Mode; «минимум» ⇒ no live text, only the final read.
                let governed = LoadGovernor.now().interimIntervalMs
                let base = await self?.config.interimIntervalMs ?? 300
                let intervalMs = Int(max(base, governed ?? 1000))
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard !Task.isCancelled, let self else { break }
                if governed != nil { await self.runInterimPass() }
            }
        }
    }

    private func runInterimPass() async {
        guard isListening, !earlyStarted else { return }
        let id = captureID
        let minimum = max(config.minInterimAudioMs, LoadGovernor.now().minInterimAudioMs)
        // Power mode may change while the interim loop sleeps (minimal uses infinity).
        guard minimum.isFinite else { return }
        let minSamples = Int(minimum * 16.0)
        guard activeRecordingBuffer.count >= minSamples else { return }
        // Nothing said yet (leading silence) or nothing new since the last pass: reading it again would only burn power.
        guard lastSpeechInstant != nil, activeRecordingBuffer.count - lastInterimSampleCount >= 2400 else { return }
        lastInterimSampleCount = activeRecordingBuffer.count
        let snapshotSamples = activeRecordingBuffer

        guard let transcription = try? await asr.transcribe(snapshotSamples, reuse: reuseContext) else { return }
        guard id == captureID, isListening, !Task.isCancelled, !transcription.normalizedText.isEmpty else { return }

        let router = runtime.router
        // Only memoize a passive preview. If the user enabled early execution
        // every candidate still takes the original full routing/safety path.
        let plan = config.allowEarlyStart ? router.route(transcription.normalizedText)
            : previewMemo.preview(transcription.normalizedText, using: router.route)
        let incomplete = SpeechTextProcessor.isLikelyIncomplete(transcription.normalizedText)
        let isReversible = plan.map { p in
            p.steps.allSatisfy { runtime.engine.riskPolicy.classify($0.action) == .reversible }
        } ?? false

        let update = InterimUpdate(
            rawText: transcription.rawText,
            normalizedText: transcription.normalizedText,
            routeName: plan?.routeName,
            isReversible: isReversible,
            isIncomplete: incomplete,
            asrDurationMs: transcription.durationMs,
            audioSeconds: transcription.audioDurationSeconds
        )
        interimHistory.append(update)
        onInterimCallback?(update)

        // Optional early start: strictly reversible, complete, stable across consecutive interim passes
        if config.allowEarlyStart, let plan, !plan.routeName.hasPrefix("dialogue."), isReversible, !incomplete {
            let key = "\(plan.routeName)::\(plan.steps.map(\.description).joined(separator: "|"))"
            if key == lastInterimRouteKey {
                stableRouteStreak += 1
            } else {
                lastInterimRouteKey = key
                stableRouteStreak = 1
            }
            if stableRouteStreak >= config.earlyStartStableCount {
                earlyStarted = true
                stopListening()
                let outcome = await runtime.engine.executeVoice(
                    text: transcription.normalizedText,
                    vadPauseMs: 0,
                    asrMs: transcription.durationMs,
                    interimCount: interimHistory.count,
                    using: runtime.router
                )
                let voiceOutcome = VoiceCommandOutcome(
                    rawTranscript: transcription.rawText,
                    finalTranscript: transcription.normalizedText,
                    selfCorrection: SpeechTextProcessor.resolveSelfCorrection(transcription.normalizedText),
                    interimUpdates: interimHistory,
                    vadPauseMs: 0,
                    vadComputeMs: 0,
                    asrDurationMs: transcription.durationMs,
                    triggeredEarly: true,
                    execution: outcome
                )
                onFinalCallback?(voiceOutcome)
            }
        }
    }

    private func finalizeUtterance(
        id: Int, samples: [Float],
        vadPauseMs: Double,
        vadComputeMs: Double,
        speechEndInstant: ContinuousClock.Instant?, vadDetected: ContinuousClock.Instant
    ) async {
        guard !earlyStarted else { return }
        let epochAtStart = await runtime.engine.stopEpoch
        do {
            let asrStarted = ContinuousClock.now
            let transcription = try await asr.transcribe(samples, reuse: reuseContext)
            let textReady = ContinuousClock.now
            // «Стоп» pressed while the phrase was being recognised: the phrase is dropped, not run.
            guard id == captureID else { return }
            if await runtime.engine.stopEpoch != epochAtStart {
                onStatusCallback?("Остановлено")
                return
            }
            // A cough or a door: nothing was said. Not a command (an empty text would reach the model), but the
            // hands-free session still has to hear the next phrase, so the UI gets an outcome without a run.
            if transcription.normalizedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                onFinalCallback?(VoiceCommandOutcome(
                    rawTranscript: transcription.rawText, finalTranscript: "", selfCorrection: .unchanged(""),
                    interimUpdates: interimHistory, vadPauseMs: vadPauseMs, vadComputeMs: vadComputeMs,
                    asrDurationMs: transcription.durationMs, triggeredEarly: false, execution: nil))
                return
            }
            // A question is waiting for «да» / «нет»: this phrase is the answer and is not a command.
            if runtime.broker.pending != nil, runtime.broker.handleSpoken(transcription.normalizedText) {
                onStatusCallback?("Ответ: «\(transcription.normalizedText)»")
                var answered = VoiceCommandOutcome(
                    rawTranscript: transcription.rawText, finalTranscript: transcription.normalizedText,
                    selfCorrection: .unchanged(transcription.normalizedText), interimUpdates: interimHistory,
                    vadPauseMs: vadPauseMs, vadComputeMs: vadComputeMs, asrDurationMs: transcription.durationMs,
                    triggeredEarly: false, execution: nil)
                answered.answeredConfirmation = true
                onFinalCallback?(answered)
                return
            }
            let correction = SpeechTextProcessor.resolveSelfCorrection(transcription.normalizedText)
            let resolvedText: String
            switch correction {
            case .unchanged(let t): resolvedText = t
            case .corrected(_, let t, _): resolvedText = t
            case .aborted:
                let abortedOutcome = VoiceCommandOutcome(
                    rawTranscript: transcription.rawText,
                    finalTranscript: transcription.normalizedText,
                    selfCorrection: correction,
                    interimUpdates: interimHistory,
                    vadPauseMs: vadPauseMs,
                    vadComputeMs: vadComputeMs,
                    asrDurationMs: transcription.durationMs,
                    triggeredEarly: false,
                    execution: nil
                )
                onStatusCallback?("Отменено самопоправкой: «\(transcription.rawText)»")
                onFinalCallback?(abortedOutcome)
                return
            }

            // The same path as typed text: router → remembered plan → model. The voice timings stay in the Trace.
            await beforeExecution?()
            let epoch = await runtime.engine.stopEpoch
            guard id == captureID, epoch == epochAtStart else { return }
            var timing = SkyDriveRuntime.VoiceTiming(vadPauseMs: vadPauseMs, asrMs: transcription.durationMs,
                                                  interimCount: interimHistory.count)
            timing.capture = LiveVoiceMarks(speechEnd: speechEndInstant, vadDetected: vadDetected,
                                            asrStarted: asrStarted, textReady: textReady)
            let execOutcome = await runtime.run(command: resolvedText, voice: timing)
            let voiceOutcome = VoiceCommandOutcome(
                rawTranscript: transcription.rawText,
                finalTranscript: resolvedText,
                selfCorrection: correction,
                interimUpdates: interimHistory,
                vadPauseMs: vadPauseMs,
                vadComputeMs: vadComputeMs,
                asrDurationMs: transcription.durationMs,
                triggeredEarly: false,
                execution: execOutcome
            )
            onFinalCallback?(voiceOutcome)
        } catch {
            guard id == captureID else { return }
            fail("Ошибка Parakeet v3: \(error.localizedDescription)")
        }
    }

    // MARK: - Deterministic audio stream replay (for 20-command Russian benchmark & VAD sweep)

    /// Replays a 16 kHz Float32 audio buffer frame-by-frame through the EXACT real Silero VAD +
    /// real Parakeet v3 Core ML + real CommandRouter + optional real ExecutionEngine pipeline.
    public func replayAudioStream(
        samples16k: [Float],
        executeAction: Bool = true,
        runInterimPasses: Bool = true
    ) async throws -> [VoiceCommandOutcome] {
        await vad.reset()
        await vad.updateSettings(config.vadSettings)

        let step = config.vadSettings.subFrameSamples // 512 samples = 32 ms
        let interimStepSamples = Int(config.interimIntervalMs * 16.0)
        let minInterimSamples = Int(config.minInterimAudioMs * 16.0)

        var outcomes: [VoiceCommandOutcome] = []
        var utteranceBuffer: [Float] = []
        var lastInterimSampleCount = 0
        var localInterims: [InterimUpdate] = []
        var localReuse = BatchWindowReuseContext()
        var speechActive = false
        var localEarlyTriggered = false
        var localStreak = 0
        var localLastKey: String?

        var offset = 0
        while offset < samples16k.count {
            let end = min(samples16k.count, offset + step)
            let frame = Array(samples16k[offset..<end])
            offset = end

            utteranceBuffer.append(contentsOf: frame)
            let events = try await vad.process(samples: frame)

            for ev in events {
                switch ev {
                case .speechStarted:
                    speechActive = true
                case .speechEnded(let lastSpeechSample, let detectedAtSample, let vadComputeMs):
                    if localEarlyTriggered {
                        // Already triggered early on this segment; reset for any trailing speech (e.g. self-correction!)
                        utteranceBuffer.removeAll(keepingCapacity: true)
                        localInterims.removeAll(keepingCapacity: true)
                        localReuse = BatchWindowReuseContext()
                        lastInterimSampleCount = 0
                        speechActive = false
                        localEarlyTriggered = false
                        localStreak = 0
                        localLastKey = nil
                        continue
                    }

                    let vadPauseMs = Double(detectedAtSample - lastSpeechSample) / 16.0
                    let transcription = try await asr.transcribe(utteranceBuffer, reuse: localReuse)
                    let correction = SpeechTextProcessor.resolveSelfCorrection(transcription.normalizedText)

                    let execOutcome: ExecutionOutcome?
                    let finalText: String
                    switch correction {
                    case .unchanged(let t):
                        finalText = t
                        execOutcome = executeAction
                            ? await runtime.engine.executeVoice(
                                text: finalText,
                                vadPauseMs: vadPauseMs,
                                asrMs: transcription.durationMs,
                                interimCount: localInterims.count,
                                using: runtime.router
                            )
                            : nil
                    case .corrected(_, let t, _):
                        finalText = t
                        execOutcome = executeAction
                            ? await runtime.engine.executeVoice(
                                text: finalText,
                                vadPauseMs: vadPauseMs,
                                asrMs: transcription.durationMs,
                                interimCount: localInterims.count,
                                using: runtime.router
                            )
                            : nil
                    case .aborted:
                        finalText = transcription.normalizedText
                        execOutcome = nil
                    }

                    outcomes.append(VoiceCommandOutcome(
                        rawTranscript: transcription.rawText,
                        finalTranscript: finalText,
                        selfCorrection: correction,
                        interimUpdates: localInterims,
                        vadPauseMs: vadPauseMs,
                        vadComputeMs: vadComputeMs,
                        asrDurationMs: transcription.durationMs,
                        triggeredEarly: false,
                        execution: execOutcome
                    ))

                    utteranceBuffer.removeAll(keepingCapacity: true)
                    localInterims.removeAll(keepingCapacity: true)
                    localReuse = BatchWindowReuseContext()
                    lastInterimSampleCount = 0
                    speechActive = false
                    localStreak = 0
                    localLastKey = nil
                }
            }

            // Periodic interim re-transcription while speaking (mirrors live microphone interim loop)
            if runInterimPasses, speechActive, !localEarlyTriggered,
               utteranceBuffer.count >= minInterimSamples,
               utteranceBuffer.count - lastInterimSampleCount >= interimStepSamples {
                lastInterimSampleCount = utteranceBuffer.count
                if let interimASR = try? await asr.transcribe(utteranceBuffer, reuse: localReuse),
                   !interimASR.normalizedText.isEmpty {
                    let plan = runtime.router.route(interimASR.normalizedText)
                    let incomplete = SpeechTextProcessor.isLikelyIncomplete(interimASR.normalizedText)
                    let isReversible = plan.map { p in
                        p.steps.allSatisfy { runtime.engine.riskPolicy.classify($0.action) == .reversible }
                    } ?? false
                    let upd = InterimUpdate(
                        rawText: interimASR.rawText,
                        normalizedText: interimASR.normalizedText,
                        routeName: plan?.routeName,
                        isReversible: isReversible,
                        isIncomplete: incomplete,
                        asrDurationMs: interimASR.durationMs,
                        audioSeconds: interimASR.audioDurationSeconds
                    )
                    localInterims.append(upd)

                    if config.allowEarlyStart, let plan, !plan.routeName.hasPrefix("dialogue."), isReversible, !incomplete {
                        let key = "\(plan.routeName)::\(plan.steps.map(\.description).joined(separator: "|"))"
                        if key == localLastKey {
                            localStreak += 1
                        } else {
                            localLastKey = key
                            localStreak = 1
                        }
                        if localStreak >= config.earlyStartStableCount {
                            localEarlyTriggered = true
                            let execOutcome = executeAction
                                ? await runtime.engine.executeVoice(
                                    text: interimASR.normalizedText,
                                    vadPauseMs: 0,
                                    asrMs: interimASR.durationMs,
                                    interimCount: localInterims.count,
                                    using: runtime.router
                                )
                                : nil
                            outcomes.append(VoiceCommandOutcome(
                                rawTranscript: interimASR.rawText,
                                finalTranscript: interimASR.normalizedText,
                                selfCorrection: SpeechTextProcessor.resolveSelfCorrection(interimASR.normalizedText),
                                interimUpdates: localInterims,
                                vadPauseMs: 0,
                                vadComputeMs: 0,
                                asrDurationMs: interimASR.durationMs,
                                triggeredEarly: true,
                                execution: execOutcome
                            ))
                        }
                    }
                }
            }
        }

        return outcomes
    }
}
