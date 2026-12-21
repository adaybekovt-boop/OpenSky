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
    /// Early start = speculative execution: while the phrase is still being spoken, its interim transcripts may
    /// run only the allowed reversible part early (quiet app launch, tab search, window read, element lookup).
    /// The capture keeps listening; the final transcript always runs the normal way and is reconciled with what
    /// ran early. A launch waits for `earlyStartStableCount` identical consecutive interim plans and a complete phrase.
    /// Self-corrections and negations void the current plan version. No interims (LoadGovernor) ⇒ no speculation.
    public var allowEarlyStart: Bool
    public var earlyStartStableCount: Int

    public init(
        vadSettings: SileroVADSettings = SileroVADSettings(),
        interimIntervalMs: Double = 300.0,
        minInterimAudioMs: Double = 700.0,
        allowEarlyStart: Bool = true,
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

    private let decode: @Sendable ([Float], BatchWindowReuseContext?) async throws -> ASRTranscription
    private let bargeInput: CaptureStart
    private var activeRecordingBuffer: [Float] = []
    private var recordingStartInstant: ContinuousClock.Instant?
    private var captureTimeline = AudioCaptureTimeline()
    private var previewMemo = InterimPreviewMemo<ExecutionPlan?>()
    private var lastSpeechInstant: ContinuousClock.Instant?
    private var interimTask: Task<Void, Never>?
    private var isListening = false
    private var captureID = 0
    private var questionID: Int?
    private var reader: Task<Void, Never>?
    private var release: Task<Void, Never>?
    private var executionID = 0
    private static let maximumSamples = 16_000 * 120
    private static let preRoll = BargeBuffer.preRollSamples
    var bufferedSamples: Int { activeRecordingBuffer.count }

    private var chunks: AsyncStream<AudioChunk>.Continuation?
    private var onFailure: (@Sendable (String) -> Void)?
    private var beforeExecution: (@MainActor @Sendable () -> Void)?
    private var reuseContext: BatchWindowReuseContext?
    private var interimHistory: [InterimUpdate] = []
    /// Speculative execution of the current phrase: plan versions, what ran, the gate the engine checks.
    private var speculation = SpeculationLedger()
    /// A new gate per phrase: a step of an old phrase can never pass the gate of the next one.
    private var speculationGate = SpeculationGate()
    /// Planned steps waiting for the one worker; `speculationInFlight` is the step handed to the engine now.
    private var speculationQueue: [(kind: SpeculativeKind, revision: Int)] = []
    private var speculationWorker: Task<Void, Never>?
    private var speculationInFlight: SpeculativeKind?
    /// Bumped whenever the speculation of a phrase is settled or dropped: a step that lands later is undone, not kept.
    private var speculationGeneration = 0
    /// The engine's stop count when this phrase began: any stop during the phrase ends its speculation for good.
    private var speculationEpoch = 0
    private var lastInterimSampleCount = 0
    /// Push-to-talk: the end of the phrase is the key being let go (`finishNow`), never a pause.
    private var pushToTalk = false

    private var listeningSettings: SileroVADSettings {
        var value = config.vadSettings
        // Raise the speech-onset bar only for ambient listening. Keep the
        // calibrated end-of-phrase delay and sensitivity for short confirmations.
        if !pushToTalk && runtime.broker.pending == nil && value.speechProbabilityThreshold == 0.45 {
            value.speechProbabilityThreshold = 0.62
        }
        return value
    }

    private func ignoreVoice(_ raw: String) -> Bool {
        let text = SpeechTextProcessor.withoutAddress(raw)
        if YesNo.ignoreVoice(text, awaitingAnswer: questionID != nil) { return true }
        return !pushToTalk && questionID == nil && RiskTable.words(text) == ["нет"]
    }

    private static func trimIdle(_ buffer: inout [Float]) {
        if buffer.count > preRoll + 1_024 { buffer.removeFirst(buffer.count - preRoll) }
    }

    private func releaseVAD() {
        release = Task { [vad, previous = release] in
            await previous?.value
            await vad.releaseSamples()
        }
    }

    /// The end-of-phrase pause chosen from the latest interim text (EndpointPolicy).
    private var endpointKind: EndpointPolicy.Kind = .normal
    /// Barge-in: while a spoken command runs, the same warm microphone listens for «стоп».
    private var bargeActive = false
    private var bargeID = 0
    private struct Redirect {
        let capture: Int
        let expectedEpoch: Int
        let heard: ASRTranscription
        let pauseMs: Double
        let plan: ExecutionPlan
        let stopped: Task<Void, Never>
    }
    private var redirect: Redirect?
    private var bargeBuffer = BargeBuffer()
    private var bargeChunks: AsyncStream<AudioChunk>.Continuation?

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
        self.decode = { try await asr.transcribe($0, reuse: $1) }
        self.bargeInput = { try microphone.startRecording(includePreRoll: false, onChunk: $0) }
    }

    /// Offline input boundaries. A fixture can never fall through to a real microphone for barge-in.
    init(runtime: SkyDriveRuntime, vad: SileroVADDetector, config: VoiceSessionConfig = VoiceSessionConfig(),
         bargeInput: @escaping CaptureStart = { _ in throw CancellationError() },
         decode: @escaping @Sendable ([Float]) async throws -> ASRTranscription) {
        self.runtime = runtime
        self.microphone = WarmMicrophone()
        self.vad = vad
        self.asr = ParakeetASR()
        self.config = config
        self.decode = { samples, _ in try await decode(samples) }
        self.bargeInput = bargeInput
    }

    public func updateConfig(_ newConfig: VoiceSessionConfig) async {
        self.config = newConfig
        endpointKind = .normal
        await vad.updateSettings(listeningSettings)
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
        onStatusCallback?("Загрузка распознавания речи…")
        await vad.updateSettings(config.vadSettings)
        let vadLoadMs = try await vad.initialize()
        let (asrLoadMs, asrWarmupMs) = try await asr.initialize(catalog: runtime.catalog)
        var micWarmMs: Double = 0
        if warmMic {
            micWarmMs = try microphone.warmUp()
        }
        onStatusCallback?("Голос готов (Silero VAD + \(await asr.engineName))")
        return (vadLoadMs, asrLoadMs, asrWarmupMs, micWarmMs)
    }

    /// Hotkey start: flips warm microphone capture ON without waiting for hardware startup.
    /// `pushToTalk`: pauses do not end the phrase; `finishNow()` does (the hotkey let go).
    @discardableResult
    public func startListening(pushToTalk: Bool = false) async throws -> Double {
        let mic = microphone
        let includePreRoll = runtime.broker.pendingID == nil
        return try await startListening(pushToTalk: pushToTalk, using: {
            try mic.startRecording(includePreRoll: includePreRoll, onChunk: $0)
        })
    }

    // The input boundary is injectable so tests never have to start the hardware.
    typealias CaptureStart = @Sendable (@escaping @Sendable (AudioChunk) -> Void) throws -> Double
    @discardableResult
    func startListening(pushToTalk: Bool = false, using start: CaptureStart) async throws -> Double {
        if isListening { return 0 }
        // An answer capture is part of the running command. A new independent
        // command supersedes it, so its late callback cannot replace the input.
        if runtime.broker.pendingID == nil { executionID &+= 1 }
        self.pushToTalk = pushToTalk
        redirect = nil
        endBargeIn()        // a question's answer or the next phrase takes the microphone over
        captureID += 1
        let id = captureID
        questionID = runtime.broker.pendingID
        await release?.value
        guard id == captureID else { throw CancellationError() }
        let epoch = await runtime.engine.stopEpoch
        guard id == captureID else { throw CancellationError() }
        await vad.reset()
        guard id == captureID else { throw CancellationError() }
        try Task.checkCancellation()
        activeRecordingBuffer.removeAll(keepingCapacity: true)
        interimHistory.removeAll(keepingCapacity: true)
        resetSpeculation()
        speculationEpoch = epoch
        reuseContext = BatchWindowReuseContext()
        endpointKind = .normal
        await vad.updateSettings(listeningSettings)
        guard id == captureID, !Task.isCancelled else { throw CancellationError() }
        recordingStartInstant = ContinuousClock().now
        lastSpeechInstant = nil
        captureTimeline.reset()
        previewMemo.reset()
        // A single consumer preserves tap order across VAD awaits, including the pre-roll.
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingOldest(192))
        let overflow = Guarded(false)
        let toggleMs: Double
        do {
            toggleMs = try start { chunk in
                if case .dropped = continuation.yield(chunk) {
                    overflow.withLock { $0 = true }
                    continuation.finish()
                }
            }
        } catch {
            continuation.finish()
            reuseContext = nil
            throw error
        }
        chunks = continuation
        isListening = true
        reader = Task { [weak self] in
            for await chunk in stream {
                guard let self, !Task.isCancelled else { break }
                if overflow.withLock({ $0 }) {
                    await self.captureOverflow(id: id)
                    break
                }
                guard await self.consume(chunk, id: id) else { break }
            }
        }
        startInterimLoop()
        onStatusCallback?("Слушаю… (старт записи \(String(format: "%.2f", toggleMs)) мс)")
        return toggleMs
    }

    /// Stops active capture while keeping the microphone warm. Speculation of the dropped phrase is cancelled and undone.
    public func stopListening() {
        redirect = nil
        if questionID == nil { executionID &+= 1 }
        captureID += 1
        reader?.cancel()
        endBargeIn()
        endCapture()
        reuseContext = nil
        interimHistory = []
        previewMemo.reset()
        discardSpeculation()
    }

    private func captureOverflow(id: Int) {
        guard isListening, captureID == id else { return }
        stopListening()
        fail("Запись прервалась. Повторите команду.")
    }

    private func endCapture() {
        chunks?.finish()
        reader = nil
        activeRecordingBuffer = []
        captureTimeline.reset()
        lastSpeechInstant = nil
        releaseVAD()
        chunks = nil
        isListening = false
        microphone.stopRecording()
        interimTask?.cancel()
        interimTask = nil
    }

    public func isCurrentlyListening() -> Bool {
        isListening
    }

    /// Push-to-talk released: the phrase ends now and runs at once — no 480 ms of silence to wait for.
    /// Nothing said (or a tap shorter than a tenth of a second): the capture ends without a command.
    public func finishNow() async {
        guard isListening else { return }
        let id = captureID
        // Drain already delivered tap buffers in order. A fast release must not
        // discard a final sub-window or leave transcription racing the reader.
        chunks?.finish()
        microphone.stopRecording()
        await reader?.value
        guard isListening, id == captureID else { return }
        let samples = activeRecordingBuffer
        var heard = lastSpeechInstant != nil
        if !heard, samples.count >= 1_600 { heard = (try? await vad.finishHeldSpeech()) == true }
        guard isListening, id == captureID else { return }
        let now = ContinuousClock.now
        let speechEnd = lastSpeechInstant ?? now
        endCapture()
        guard heard, samples.count >= 1_600 else {
            reuseContext = nil
            discardSpeculation()
            onFinalCallback?(VoiceCommandOutcome(
                rawTranscript: "", finalTranscript: "", selfCorrection: .unchanged(""), interimUpdates: interimHistory,
                vadPauseMs: 0, vadComputeMs: 0, asrDurationMs: 0, triggeredEarly: false, execution: nil))
            return
        }
        await finalizeUtterance(id: id, samples: samples, vadPauseMs: 0, vadComputeMs: 0, speechEndInstant: speechEnd, vadDetected: now)
    }

    // MARK: - Live microphone ingestion

    private func consume(_ chunk: AudioChunk, id: Int) async -> Bool {
        guard isListening, id == captureID else { return false }
        guard chunk.samples.count <= Self.maximumSamples - activeRecordingBuffer.count else {
            captureOverflow(id: id)
            return false
        }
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
                case .speechEnded where pushToTalk:
                    // Thinking pauses are part of a held phrase: only letting go of the key ends it.
                    continue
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
            // Keep the unscored part of the current block and a short lead-in, independent of idle time.
            if lastSpeechInstant == nil, !speaking { Self.trimIdle(&activeRecordingBuffer) }
            return true
        } catch {
            guard id == captureID else { return false }
            endCapture()
            reuseContext = nil
            discardSpeculation()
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
                let governor = LoadGovernor.now()
                let governed = governor.interimIntervalMs
                let intervalMs = await self?.nextInterimDelay(governor) ?? 1000
                try? await Task.sleep(for: .milliseconds(intervalMs))
                guard !Task.isCancelled, let self else { break }
                if governed != nil { await self.runInterimPass() }
            }
        }
    }

    /// Schedule the first pass at the actual audio threshold (e.g. 700 ms), instead of
    /// missing it at 600 ms and waking up after a short address has already ended.
    private func nextInterimDelay(_ governor: LoadGovernor) -> Int {
        guard let cadence = governor.interimIntervalMs else { return 1000 }
        let bufferedMs = Double(activeRecordingBuffer.count) / 16
        let interval = max(cadence, EndpointPolicy.interimIntervalMs(
            bufferSeconds: bufferedMs / 1000, base: config.interimIntervalMs))
        let remaining = max(config.minInterimAudioMs, governor.minInterimAudioMs) - bufferedMs
        if lastInterimSampleCount == 0, remaining.isFinite, remaining > 0 {
            return Int(min(max(remaining, 32), 1000))
        }
        return Int(interval)
    }

    /// The pause that ends the phrase follows what was heard so far.
    private func adaptEndpoint(text: String, plan: ExecutionPlan?) async {
        let kind = EndpointPolicy.kind(text: text, plan: plan)
        guard kind != endpointKind else { return }
        endpointKind = kind
        var settings = listeningSettings
        settings.silenceThresholdMs = EndpointPolicy.silenceMs(kind, base: config.vadSettings.silenceThresholdMs)
        await vad.updateSettings(settings)
    }

    private func runInterimPass() async {
        guard isListening else { return }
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

        guard let transcription = try? await decode(snapshotSamples, reuseContext) else { return }
        guard id == captureID, isListening, !Task.isCancelled, runtime.broker.pendingID == questionID else { return }
        guard !ignoreVoice(transcription.normalizedText) else {
            discardSpeculation()
            return
        }

        // The preview is memoized per text. Speculation only ever runs its allowed part early, and the final
        // transcript is always routed afresh, so the memo never decides what the command does.
        let plan = await previewPlan(transcription.normalizedText)
        guard id == captureID, isListening, !Task.isCancelled, runtime.broker.pendingID == questionID else { return }
        let update = interimUpdate(transcription, plan: plan)
        await adaptEndpoint(text: transcription.normalizedText, plan: plan)
        guard id == captureID, isListening else { return }
        interimHistory.append(update)
        onInterimCallback?(update)
        if config.allowEarlyStart {
            await speculate(on: transcription.normalizedText, plan: plan, incomplete: update.isIncomplete, id: id, inline: false)
        }
    }

    /// The router's plan for the words heard so far. A repeated text is answered from the memo; a new one is routed on a
    /// background thread, so the actor that takes the microphone samples is never held by the router while it works.
    private func previewPlan(_ text: String) async -> ExecutionPlan? {
        if let hit = previewMemo.cached(text) { return hit }
        let rt = runtime
        let id = captureID
        let plan = await Task.detached(priority: .userInitiated) { rt.previewSpeech(text) }.value
        if id == captureID { previewMemo.store(text, plan) }
        return plan
    }

    private func interimUpdate(_ t: ASRTranscription, plan: ExecutionPlan?) -> InterimUpdate {
        let isReversible = plan.map { p in
            p.steps.allSatisfy { runtime.engine.riskPolicy.classify($0.action) == .reversible }
        } ?? false
        return InterimUpdate(
            rawText: t.rawText,
            normalizedText: t.normalizedText,
            routeName: plan?.routeName,
            isReversible: isReversible,
            isIncomplete: SpeechTextProcessor.isLikelyIncomplete(t.normalizedText),
            asrDurationMs: t.durationMs,
            audioSeconds: t.audioDurationSeconds
        )
    }

    // MARK: - Speculative execution

    /// Tests have no ASR: they feed an interim transcript here and it takes the same path as a live interim pass.
    func feedInterimForTesting(_ text: String, inline: Bool = true) async {
        guard isListening, !ignoreVoice(text) else { return }
        let id = captureID
        let plan = await previewPlan(text)
        await speculate(on: text, plan: plan, incomplete: SpeechTextProcessor.isLikelyIncomplete(text), id: id, inline: inline)
    }

    /// Tests: what the final transcript would be reconciled with.
    func settleSpeculationForTesting() async -> SpeculationReport { await settleSpeculation() }

    /// One interim revision: local intent → preliminary plan version → only its allowed steps start, tied to the version.
    /// The capture is not touched: the user keeps talking and the next interim may revise or void this version.
    /// `inline`: wait for the steps (deterministic replay) instead of running them beside the capture.
    private func speculate(on text: String, plan: ExecutionPlan?, incomplete: Bool, id: Int, inline: Bool) async {
        let engine = runtime.engine
        guard id == captureID, isListening || inline else { return }
        // Window reads cost CPU: only when the governor allows full speed (no heat, no battery saving).
        let windowReads = LoadGovernor.now().level == .full && runtime.axHand.isTrusted()
        let intent: SpeculativeIntent = runtime.awaitingRoutineSteps || questionID != nil || runtime.broker.pending != nil
            ? .invalidate("confirming")
            : SpeculativePlanner.intent(text: text, plan: plan, router: runtime.router, risk: engine.riskPolicy,
                                               axTrusted: windowReads)
        let (start, invalidated) = speculation.observe(intent, text: text, incomplete: incomplete, stableCount: config.earlyStartStableCount)
        speculationGate.set(revision: speculation.revision)
        if invalidated {
            // The version these steps belong to is void: queued ones never start, the one in flight fails the gate.
            speculationQueue.removeAll()
        }
        guard !start.isEmpty else { return }
        speculationQueue.append(contentsOf: start.map { ($0, speculation.revision) })
        if speculationWorker == nil {
            let generation = speculationGeneration
            speculationWorker = Task { [weak self] in await self?.drainSpeculation(generation: generation) }
        }
        if inline { await speculationWorker?.value }
    }

    /// One speculative step at a time, in order, for one phrase (`generation`). Every await is followed by a check
    /// that the phrase still owns the state; a result that lands after that is undone (a launch) or dropped (a read).
    private func drainSpeculation(generation: Int) async {
        let engine = runtime.engine
        while generation == speculationGeneration, !Task.isCancelled, !speculationQueue.isEmpty {
            let (kind, revision) = speculationQueue.removeFirst()
            speculation.dispatch(kind)
            speculationInFlight = kind
            let rec = await engine.speculate(kind, revision: revision, gate: speculationGate, epoch: speculationEpoch)
            guard generation == speculationGeneration else {
                if let rec, rec.launchedApp { await engine.undoSpeculativeLaunch(rec) }
                return
            }
            speculationInFlight = nil
            if let rec { speculation.finish(rec) } else { speculation.refused(kind) }
        }
        if generation == speculationGeneration { speculationWorker = nil }
    }

    /// Speech is over: no new speculative effect may start. A read still in flight gets ~150 ms, a launch up to 2 s
    /// (the final step would wait for it anyway); whatever lands later is undone or dropped, never reconciled.
    /// If the phrase lost the state meanwhile (Stop, a new capture), an empty report is returned and nothing is reset.
    private func settleSpeculation() async -> SpeculationReport {
        let generation = speculationGeneration
        speculationGate.close()
        speculationQueue.removeAll()
        speculation.dropPlanned()
        let began = ContinuousClock.now
        while generation == speculationGeneration, speculationWorker != nil, !Task.isCancelled {
            let launching = speculationInFlight.map { !$0.isReadOnly } ?? false
            if began.duration(to: .now) >= (launching ? .seconds(2) : .milliseconds(150)) { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard generation == speculationGeneration else { return SpeculationReport(records: []) }
        let report = speculation.report()
        endPhrase(cancel: false)
        return report
    }

    /// Hands the speculation state to the next phrase. The old worker is cancelled or left to finish; either way its
    /// late result sees a different generation.
    private func endPhrase(cancel: Bool) {
        if cancel { speculationWorker?.cancel() }
        speculationGate.close()
        speculationGate = SpeculationGate()
        speculationWorker = nil
        speculationInFlight = nil
        speculationQueue.removeAll()
        speculation.reset()
        speculationGeneration += 1
    }

    private func resetSpeculation() { endPhrase(cancel: true) }

    /// The phrase will not become a command (stop, withdrawal, silence, a «да»): cancel and undo everything early.
    private func discardSpeculation() {
        let report = speculation.report()
        endPhrase(cancel: true)
        guard !report.launches.isEmpty else { return }
        let rt = runtime
        Task { await rt.discardSpeculation(report) }
    }

    private func finalizeUtterance(
        id: Int, samples: [Float],
        vadPauseMs: Double,
        vadComputeMs: Double,
        speechEndInstant: ContinuousClock.Instant?, vadDetected: ContinuousClock.Instant
    ) async {
        let epochAtStart = speculationEpoch
        let context = reuseContext
        reuseContext = nil
        let question = questionID
        // Speech is over: speculation stops starting steps now; in-flight ones are awaited before the final run.
        speculationGate.close()
        do {
            let asrStarted = ContinuousClock.now
            let transcription = try await decode(samples, context)
            let textReady = ContinuousClock.now
            // «Стоп» pressed while the phrase was being recognised: the phrase is dropped, not run.
            let currentEpoch = await runtime.engine.stopEpoch
            guard id == captureID, !Task.isCancelled else { return }
            if currentEpoch != epochAtStart {
                discardSpeculation()
                onStatusCallback?("Остановлено")
                return
            }
            // A cough or a door: nothing was said. Not a command (an empty text would reach the model), but the
            // hands-free session still has to hear the next phrase, so the UI gets an outcome without a run.
            // Noise the Russian recogniser writes as English («Yeah, yeah.», «No key.») is dropped the same way.
            let heard = transcription.normalizedText
            let corrected = SpeechTextProcessor.resolveSelfCorrection(heard)
            let noiseCandidate: String
            if case .corrected(_, let final, _) = corrected { noiseCandidate = final }
            else { noiseCandidate = heard }
            if question != runtime.broker.pendingID || (question == nil && ignoreVoice(noiseCandidate)) {
                discardSpeculation()
                onFinalCallback?(VoiceCommandOutcome(
                    rawTranscript: transcription.rawText, finalTranscript: "", selfCorrection: .unchanged(""),
                    interimUpdates: interimHistory, vadPauseMs: vadPauseMs, vadComputeMs: vadComputeMs,
                    asrDurationMs: transcription.durationMs, triggeredEarly: false, execution: nil))
                return
            }
            // A question is waiting for «да» / «нет»: this phrase is the answer and is not a command.
            if let question, runtime.broker.handleSpoken(transcription.normalizedText, spoken: true, for: question) {
                discardSpeculation()
                if YesNo.isStopAll(transcription.normalizedText) { await runtime.stop() }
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
            // «отмени» on its own is a withdrawn phrase, unless there is a command to take back: then it is an undo.
            let wantsUndo = runtime.wantsUndo(transcription.normalizedText)
            let correction: SelfCorrectionResult = wantsUndo ? .unchanged(transcription.normalizedText) : corrected
            let resolvedText: String
            switch correction {
            case .unchanged(let t): resolvedText = t
            case .corrected(_, let t, _): resolvedText = t
            case .aborted:
                runtime.engine.conversation.resetFollowUp()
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
                discardSpeculation()
                onStatusCallback?("Отменено самопоправкой: «\(transcription.rawText)»")
                onFinalCallback?(abortedOutcome)
                return
            }

            // The same path as typed text: router → remembered plan → model. The voice timings stay in the Trace.
            await beforeExecution?()
            guard id == captureID, !Task.isCancelled else { return }
            let report = await settleSpeculation()
            let epoch = await runtime.engine.stopEpoch
            guard id == captureID, epoch == epochAtStart else {
                if !report.launches.isEmpty { await runtime.discardSpeculation(report) }
                return
            }
            var timing = SkyDriveRuntime.VoiceTiming(vadPauseMs: vadPauseMs, asrMs: transcription.durationMs,
                                                  interimCount: interimHistory.count)
            timing.capture = LiveVoiceMarks(speechEnd: speechEndInstant, vadDetected: vadDetected,
                                            asrStarted: asrStarted, textReady: textReady)
            await beginBargeIn(epoch: epochAtStart)
            // Starting the barge-in listener waits on the VAD: a stop or a newer capture in that gap still wins.
            let epochNow = await runtime.engine.stopEpoch
            guard id == captureID, epochNow == epochAtStart else {
                endBargeIn()
                if !report.launches.isEmpty { await runtime.discardSpeculation(report) }
                return
            }
            let listener = bargeID
            executionID &+= 1
            let run = executionID
            let history = interimHistory
            let execOutcome = await runtime.run(command: resolvedText, voice: timing, speculation: report)
            guard run == executionID else { return }
            if listener == bargeID { endBargeIn() }
            // Finish cancelling the previous command before activating the corrected target.
            // A newer capture, a confirmation or another Stop always takes precedence.
            if let next = redirect, next.capture == id {
                redirect = nil
                await next.stopped.value
                if captureID == id, runtime.broker.pending == nil,
                   let result = await runtime.engine.executeRedirect(next.plan, afterStop: next.expectedEpoch,
                                                                   vadMs: next.pauseMs, asrMs: next.heard.durationMs) {
                    guard captureID == id, run == executionID else { return }
                    onFinalCallback?(VoiceCommandOutcome(
                        rawTranscript: next.heard.rawText, finalTranscript: next.plan.inputText,
                        selfCorrection: .corrected(original: resolvedText, resolvedText: next.plan.inputText, marker: "лучше"),
                        interimUpdates: [], vadPauseMs: next.pauseMs, vadComputeMs: 0,
                        asrDurationMs: next.heard.durationMs, triggeredEarly: false, execution: result))
                    return
                }
            }
            guard run == executionID, !Task.isCancelled else { return }
            let voiceOutcome = VoiceCommandOutcome(
                rawTranscript: transcription.rawText,
                finalTranscript: resolvedText,
                selfCorrection: correction,
                interimUpdates: history,
                vadPauseMs: vadPauseMs,
                vadComputeMs: vadComputeMs,
                asrDurationMs: transcription.durationMs,
                triggeredEarly: report.records.contains(where: \.ok),
                execution: execOutcome
            )
            onFinalCallback?(voiceOutcome)
        } catch {
            guard id == captureID else { return }
            discardSpeculation()
            fail("Ошибка распознавания: \(error.localizedDescription)")
        }
    }

    // MARK: - Barge-in

    /// On by default; `skydrive.voice.bargeIn = false` turns it off.
    static var bargeInEnabled: Bool { UserDefaults.standard.object(forKey: "skydrive.voice.bargeIn") as? Bool ?? true }

    /// Words that stop the task when they are all the phrase holds: «стоп», «хватит уже», «нет, отмена».
    /// «напиши слово стоп» has other words in it and is not a stop.
    static let bargeStops: Set<String> = ["стоп", "хватит", "остановись", "останови", "прекрати", "отмена", "отмени", "отбой", "стой",
                                          "подожди", "погоди", "stop", "cancel", "wait"]
    static let bargeFillers: Set<String> = ["всё", "все", "это", "уже", "пожалуйста", "нет", "агент", "скайдрайв", "skydrive", "ну", "так", "ой"]

    public static func isBargeStop(_ text: String) -> Bool {
        let command = SpeechTextProcessor.withoutAddress(text)
        let tokens = FuzzyMatcher.normalize(command).split(whereSeparator: { $0 == " " || $0 == "." }).map(String.init)
        guard !tokens.isEmpty, tokens.count <= 4, tokens.contains(where: bargeStops.contains) else { return false }
        return tokens.allSatisfy { bargeStops.contains($0) || bargeFillers.contains($0) }
    }

    /// During a task, accept only an explicit correction to an exact, locally known target.
    /// Dictation, short fragments, fuzzy matches, URLs and multi-step requests cannot steer a live task.
    nonisolated static func redirectPlan(_ raw: String, runtime: SkyDriveRuntime) -> ExecutionPlan? {
        let words = EverydaySpeech.clean(SpeechTextProcessor.withoutAddress(raw))
        guard let m = words.wholeMatch(of: /(?:нет лучше|ой лучше|стой лучше|стоп лучше|нет давай) ((?:открой|запусти) (.+)|(?:сделай )?(?:потише|тише|погромче|громче))/),
              let plan = runtime.routeOnce(String(m.1)), plan.steps.count == 1,
              let action = plan.steps.first?.action else { return nil }
        switch action {
        case .openApp(let app):
            guard let target = m.2, plan.routeName == "app.open", plan.confidence >= 0.9,
                  (app.aliases + [app.englishName, app.localizedName]).contains(where: {
                      FuzzyMatcher.normalize($0) == FuzzyMatcher.normalize(String(target))
                  }) else { return nil }
        case .op(let call):
            guard m.2 == nil, call.name == "vol.change" else { return nil }
        default: return nil
        }
        return plan
    }

    /// While the command runs: VAD on the same warm microphone, one short local read at the end of speech, no model.
    private func beginBargeIn(epoch: Int) async {
        guard Self.bargeInEnabled, !bargeActive, !isListening else { return }
        bargeID += 1
        let id = bargeID
        await release?.value
        guard id == bargeID, !isListening else { return }
        await vad.reset()
        await vad.updateSettings(config.vadSettings)
        guard id == bargeID, !isListening else { return }
        bargeBuffer = BargeBuffer()
        let (stream, continuation) = AsyncStream<AudioChunk>.makeStream(bufferingPolicy: .bufferingOldest(128))
        let overflow = Guarded(false)
        do {
            _ = try bargeInput { chunk in
                if case .dropped = continuation.yield(chunk) {
                    overflow.withLock { $0 = true }
                    continuation.finish()
                }
            }
        } catch { return }
        bargeChunks = continuation
        bargeActive = true
        Task { [weak self] in
            for await chunk in stream {
                guard let self, !overflow.withLock({ $0 }), await self.consumeBarge(chunk, id: id, epoch: epoch) else { break }
            }
        }
    }

    private func endBargeIn() {
        // Also invalidate a listener still waiting on vad.reset().
        bargeID += 1
        guard bargeActive else { return }
        bargeActive = false
        bargeChunks?.finish()
        bargeChunks = nil
        bargeBuffer = BargeBuffer()
        releaseVAD()
        if !isListening { microphone.stopRecording() }
    }

    private func consumeBarge(_ chunk: AudioChunk, id: Int, epoch: Int) async -> Bool {
        guard bargeActive, id == bargeID else { return false }
        guard let events = try? await vad.process(samples: chunk.samples), bargeActive, id == bargeID else { return bargeActive && id == bargeID }
        for speech in bargeBuffer.feed(chunk.samples, events: events) {
            guard let t = try? await decode(speech, nil) else { continue }
            guard bargeActive, id == bargeID else { return false }
            guard await runtime.engine.stopEpoch == epoch, bargeActive, id == bargeID else { return false }
            if Self.isBargeStop(t.normalizedText) {
                onStatusCallback?("Остановлено голосом: «\(t.normalizedText)»")
                endBargeIn()
                await runtime.stop()
                return false
            }
            guard !pushToTalk, !ignoreVoice(t.normalizedText) else { continue }
            let ordinal = PlaybackIntent.ordinal(t.normalizedText)?.correction == true
            let replacement = ordinal ? await runtime.engine.playbackCorrection(t.normalizedText)
                                      : Self.redirectPlan(t.normalizedText, runtime: runtime)
            guard await runtime.engine.stopEpoch == epoch, bargeActive, id == bargeID else { return false }
            if ordinal && replacement == nil {
                endBargeIn()
                await runtime.stop()
                onStatusCallback?("Выдача изменилась. Повтори поиск.")
                return false
            }
            guard let plan = replacement, ordinal || runtime.broker.pending == nil else { continue }
            let pause = events.compactMap { event -> Double? in
                if case .speechEnded(let last, let end, _) = event { return Double(end - last) / 16 }
                return nil
            }.last ?? config.vadSettings.silenceThresholdMs
            let rt = runtime
            redirect = Redirect(capture: captureID, expectedEpoch: epoch + 1, heard: t,
                                pauseMs: pause, plan: plan, stopped: Task { await rt.stop() })
            endBargeIn()
            return false
        }
        return true
    }

    // MARK: - Deterministic audio stream replay (for 20-command Russian benchmark & VAD sweep)

    /// Replays a 16 kHz Float32 audio buffer frame-by-frame through the EXACT real Silero VAD +
    /// the installed recognizer and the same dialogue pipeline as a live utterance. Fixed pauses remain available for calibration.
    public func replayAudioStream(
        samples16k: [Float],
        executeAction: Bool = true,
        runInterimPasses: Bool = true,
        adaptiveEndpoint: Bool = false
    ) async throws -> [VoiceCommandOutcome] {
        guard !isListening, !bargeActive else { throw CancellationError() }
        captureID &+= 1
        let id = captureID
        questionID = runtime.broker.pendingID
        pushToTalk = false
        await release?.value
        guard id == captureID else { throw CancellationError() }
        await vad.reset()
        await vad.updateSettings(listeningSettings)

        endpointKind = .normal
        let step = max(1, config.vadSettings.subFrameSamples) // 512 samples = 32 ms
        let interimStepSamples = Int(config.interimIntervalMs * 16.0)
        let minInterimSamples = Int(config.minInterimAudioMs * 16.0)

        var outcomes: [VoiceCommandOutcome] = []
        var utteranceBuffer: [Float] = []
        var lastInterimSampleCount = 0
        var localInterims: [InterimUpdate] = []
        var localReuse = BatchWindowReuseContext()
        var speechActive = false
        // Speculation mirrors the live loop, inline: the same planner, plan versions, gate and reconciliation.
        let speculating = config.allowEarlyStart && executeAction && runInterimPasses
        resetSpeculation()
        speculationEpoch = await runtime.engine.stopEpoch

        var offset = 0
        let epoch = speculationEpoch
        defer {
            if id == captureID {
                discardSpeculation()
                releaseVAD()
            }
        }
        while offset < samples16k.count {
            try Task.checkCancellation()
            let end = min(samples16k.count, offset + step)
            guard id == captureID, end - offset <= Self.maximumSamples - utteranceBuffer.count else { throw CancellationError() }
            let frame = Array(samples16k[offset..<end])
            offset = end

            utteranceBuffer.append(contentsOf: frame)
            let events = try await vad.process(samples: frame)
            guard id == captureID else { throw CancellationError() }
            if !speechActive, events.isEmpty { Self.trimIdle(&utteranceBuffer) }

            for ev in events {
                switch ev {
                case .speechStarted:
                    speechActive = true
                case .speechEnded(let lastSpeechSample, let detectedAtSample, let vadComputeMs):
                    let vadPauseMs = Double(detectedAtSample - lastSpeechSample) / 16.0
                    speculationGate.close()
                    let transcription = try await decode(utteranceBuffer, localReuse)
                    guard await runtime.engine.stopEpoch == epoch, id == captureID, !Task.isCancelled else { throw CancellationError() }
                    let correction = SpeechTextProcessor.resolveSelfCorrection(transcription.normalizedText)
                    let report = await settleSpeculation()
                    guard await runtime.engine.stopEpoch == epoch, id == captureID, !Task.isCancelled else {
                        await runtime.discardSpeculation(report)
                        throw CancellationError()
                    }

                    let execOutcome: ExecutionOutcome?
                    let finalText: String
                    switch correction {
                    case .unchanged(let t), .corrected(_, let t, _):
                        let consumed = executeAction && questionID.map {
                            runtime.broker.handleSpoken(transcription.normalizedText, spoken: true, for: $0)
                        } == true
                        finalText = consumed || ignoreVoice(t) || runtime.broker.pendingID != nil ? "" : t
                        if finalText.isEmpty {
                            if !report.launches.isEmpty { await runtime.discardSpeculation(report) }
                            execOutcome = nil
                        } else if !executeAction {
                            execOutcome = nil
                        } else {
                            execOutcome = await runtime.run(
                                command: finalText,
                                voice: .init(vadPauseMs: vadPauseMs, asrMs: transcription.durationMs, interimCount: localInterims.count),
                                speculation: report)
                        }
                    case .aborted:
                        if executeAction { runtime.engine.conversation.resetFollowUp() }
                        finalText = transcription.normalizedText
                        execOutcome = nil
                        if !report.launches.isEmpty { await runtime.discardSpeculation(report) }
                    }

                    outcomes.append(VoiceCommandOutcome(
                        rawTranscript: transcription.rawText,
                        finalTranscript: finalText,
                        selfCorrection: correction,
                        interimUpdates: localInterims,
                        vadPauseMs: vadPauseMs,
                        vadComputeMs: vadComputeMs,
                        asrDurationMs: transcription.durationMs,
                        triggeredEarly: report.records.contains(where: \.ok),
                        execution: execOutcome
                    ))

                    guard id == captureID, await runtime.engine.stopEpoch == epoch else { throw CancellationError() }
                    questionID = runtime.broker.pendingID
                    utteranceBuffer.removeAll(keepingCapacity: true)
                    localInterims.removeAll(keepingCapacity: true)
                    localReuse = BatchWindowReuseContext()
                    lastInterimSampleCount = 0
                    speechActive = false
                    if adaptiveEndpoint {
                        endpointKind = .normal
                        await vad.updateSettings(listeningSettings)
                    }
                    resetSpeculation()
                }
            }

            // Periodic interim re-transcription while speaking (mirrors live microphone interim loop)
            if runInterimPasses, speechActive,
               utteranceBuffer.count >= minInterimSamples,
               utteranceBuffer.count - lastInterimSampleCount >= interimStepSamples {
                lastInterimSampleCount = utteranceBuffer.count
                if let interimASR = try? await decode(utteranceBuffer, localReuse),
                   id == captureID, !ignoreVoice(interimASR.normalizedText), runtime.broker.pendingID == questionID {
                    let plan = runtime.previewSpeech(interimASR.normalizedText)
                    if adaptiveEndpoint { await adaptEndpoint(text: interimASR.normalizedText, plan: plan) }
                    let upd = interimUpdate(interimASR, plan: plan)
                    localInterims.append(upd)
                    if speculating {
                        await speculate(on: interimASR.normalizedText, plan: plan, incomplete: upd.isIncomplete, id: id, inline: true)
                    }
                }
            }
        }
        return outcomes
    }
}
