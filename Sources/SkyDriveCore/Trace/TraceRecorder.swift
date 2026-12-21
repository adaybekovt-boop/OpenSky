import Foundation

public final class TraceSession: Sendable {
    private struct State {
        var trace: CommandTrace
        var markedFirstAction = false
        var markedFirstEffect = false
    }
    private let clock = ContinuousClock()
    private let startInstant: ContinuousClock.Instant
    private let baseOffsetMs: Double
    private let state: Guarded<State>

    public init(inputText: String, includeSpeechEnd: Bool = false) {
        self.startInstant = clock.now
        self.baseOffsetMs = 0
        let nowDate = Date()
        var initialEvents: [TraceEvent] = []
        if includeSpeechEnd {
            initialEvents.append(TraceEvent(stage: .speechEnd, offsetMs: 0, timestamp: nowDate, detail: nil))
        }
        initialEvents.append(TraceEvent(stage: .textReady, offsetMs: 0, timestamp: nowDate, detail: "chars=\(inputText.count)"))
        self.state = Guarded(State(trace: CommandTrace(
            inputText: inputText,
            startedAt: nowDate,
            events: initialEvents
        )))
    }

    /// Creates a voice-anchored TraceSession where `speech_end = 0.00 ms`,
    /// `vad_pause_end = vadPauseMs`, `text_ready = vadPauseMs + asrMs`,
    /// and subsequent stages (`plan_selected`, `first_action`, `visible_result`) accumulate from `text_ready`.
    public init(voiceInputText: String, vadPauseMs: Double, asrMs: Double, interimCount: Int = 0) {
        self.startInstant = clock.now
        let textReadyOffset = max(0, vadPauseMs) + max(0, asrMs)
        self.baseOffsetMs = textReadyOffset
        let nowDate = Date()
        let speechEndDate = nowDate.addingTimeInterval(-textReadyOffset / 1000.0)
        let vadEndDate = nowDate.addingTimeInterval(-max(0, asrMs) / 1000.0)
        let initialEvents: [TraceEvent] = [
            TraceEvent(stage: .speechEnd, offsetMs: 0, timestamp: speechEndDate, detail: "estimated_from_durations"),
            TraceEvent(stage: .vadPauseEnd, offsetMs: max(0, vadPauseMs), timestamp: vadEndDate, detail: String(format: "vad_pause=%.2fms", vadPauseMs)),
            TraceEvent(stage: .textReady, offsetMs: textReadyOffset, timestamp: nowDate, detail: String(format: "asr=%.2fms interims=%d chars=%d", asrMs, interimCount, voiceInputText.count)),
        ]
        self.state = Guarded(State(trace: CommandTrace(
            inputText: voiceInputText,
            startedAt: speechEndDate,
            events: initialEvents
        )))
    }

    /// Capture callbacks and ASR use the same monotonic clock as the hands. Never
    /// reconstruct this origin from transcription duration; doing so loses queue time.
    init(voiceInputText: String, capture: LiveVoiceMarks, interimCount: Int) {
        self.startInstant = capture.speechEnd
        self.baseOffsetMs = 0
        let now = ContinuousClock.now
        let originDate = Date().addingTimeInterval(-LiveVoiceMarks.ms(capture.speechEnd, now) / 1000)
        func event(_ stage: TraceStage, _ when: ContinuousClock.Instant, _ note: String? = nil) -> TraceEvent {
            let offset = LiveVoiceMarks.ms(capture.speechEnd, when)
            return TraceEvent(stage: stage, offsetMs: offset,
                              timestamp: originDate.addingTimeInterval(offset / 1000), detail: note)
        }
        self.state = Guarded(State(trace: CommandTrace(inputText: voiceInputText, startedAt: originDate, events: [
            event(.speechEnd, capture.speechEnd, "last_speech_sample/capture_callback"),
            event(.vadPauseEnd, capture.vadDetected, "detector_returned"),
            event(.asrStarted, capture.asrStarted),
            event(.textReady, capture.textReady, "interims=\(interimCount) chars=\(voiceInputText.count)")
        ])))
    }

    public var id: UUID { state.withLock { $0.trace.id } }
    public var inputText: String { state.withLock { $0.trace.inputText } }
    public var routeName: String { state.withLock { $0.trace.routeName ?? "" } }

    public func mark(_ stage: TraceStage, detail: String? = nil) {
        state.withLock { s in
            if stage == .firstAction {
                guard !s.markedFirstAction else { return }
                s.markedFirstAction = true
            } else if stage == .visibleResult {
                guard !s.markedFirstEffect else { return }
                s.markedFirstEffect = true
            }
            s.trace.events.append(TraceEvent(stage: stage, offsetMs: elapsedMs(), timestamp: Date(), detail: detail))
        }
    }

    /// Marks something that happened at `instant` (e.g. during speech, before this session existed). The offset may be negative.
    func mark(_ stage: TraceStage, at instant: ContinuousClock.Instant, detail: String? = nil) {
        let d = startInstant.duration(to: instant).components
        let offset = baseOffsetMs + Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
        let date = Date().addingTimeInterval(-LiveVoiceMarks.ms(instant, clock.now) / 1000)
        state.withLock { s in
            // Kept in time order: the timeline reads top to bottom even though the step happened before speech_end.
            let at = s.trace.events.firstIndex { $0.offsetMs > offset } ?? s.trace.events.endIndex
            s.trace.events.insert(TraceEvent(stage: stage, offsetMs: offset, timestamp: date, detail: detail), at: at)
        }
    }

    public func setSource(_ source: PlanSource) {
        state.withLock { $0.trace.planSource = source.rawValue }
    }

    /// Offset (ms from the session origin) of now.
    public func nowOffsetMs() -> Double { elapsedMs() }

    public func setRoute(name: String, handTier: Int?) {
        state.withLock { s in
            s.trace.routeName = name
            s.trace.handTier = handTier
        }
    }

    public func finish(status: TraceStatus, summary: String? = nil, error: String? = nil) -> CommandTrace {
        let elapsed = elapsedMs()
        let nowDate = Date()
        return state.withLock { s in
            s.trace.status = status
            s.trace.outputSummary = summary
            s.trace.errorMessage = error
            switch status {
            case .succeeded:
                if !s.trace.events.contains(where: { $0.stage == .completed }) {
                    s.trace.events.append(TraceEvent(stage: .completed, offsetMs: elapsed, timestamp: nowDate, detail: summary))
                }
            case .failed:
                s.trace.events.append(TraceEvent(stage: .failed, offsetMs: elapsed, timestamp: nowDate, detail: error))
            case .cancelled:
                s.trace.events.append(TraceEvent(stage: .cancelled, offsetMs: elapsed, timestamp: nowDate, detail: error))
            case .requiresConfirmation:
                s.trace.events.append(TraceEvent(stage: .completed, offsetMs: elapsed, timestamp: nowDate, detail: "requires_confirmation: \(summary ?? "")"))
            case .running:
                break
            }
            return s.trace
        }
    }

    public func snapshot() -> CommandTrace { state.withLock { $0.trace } }

    private func elapsedMs() -> Double {
        let duration = startInstant.duration(to: clock.now)
        let seconds = Double(duration.components.seconds)
        let attoseconds = Double(duration.components.attoseconds)
        return baseOffsetMs + seconds * 1_000.0 + attoseconds / 1_000_000_000_000_000.0
    }
}

public actor TraceRecorder {
    private var traces: [CommandTrace] = []
    private let maxInMemory: Int
    private let logFileURL: URL?
    private let encoder: JSONEncoder
    private var listeners: [UUID: @Sendable (CommandTrace) -> Void] = [:]
    /// traces.jsonl is rotated past this size: one older file (traces.1.jsonl) is kept, nothing more.
    private let maxFileBytes: Int

    public init(logFileURL: URL? = TraceRecorder.defaultLogURL(), maxInMemory: Int = 500, maxFileBytes: Int = 5_000_000) {
        self.logFileURL = logFileURL
        self.maxInMemory = maxInMemory
        self.maxFileBytes = maxFileBytes
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        self.encoder = enc

        if let url = logFileURL {
            let dir = url.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }

    public static func defaultLogURL() -> URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return appSupport
            .appendingPathComponent("SkyDrive", isDirectory: true)
            .appendingPathComponent("traces.jsonl")
    }

    public func record(_ trace: CommandTrace) {
        traces.append(trace)
        if traces.count > maxInMemory {
            traces.removeFirst(traces.count - maxInMemory)
        }
        if let url = logFileURL {
            // On disk without dictated texts and keys (TracePrivacy); in memory, for this session's journal, as is.
            appendJSONLine(TracePrivacy.masked(trace), to: url)
        }
        let callbacks = Array(listeners.values)
        for callback in callbacks {
            callback(trace)
        }
    }

    public func recent(limit: Int = 100) -> [CommandTrace] {
        Array(traces.suffix(limit).reversed())
    }

    public func all() -> [CommandTrace] {
        traces
    }

    public func clear() {
        traces.removeAll()
    }

    /// «Очистить всю историю и логи»: memory and both files.
    public func clearAll() {
        traces.removeAll()
        guard let url = logFileURL else { return }
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: Self.rotated(url))
    }

    static func rotated(_ url: URL) -> URL { url.deletingPathExtension().appendingPathExtension("1.jsonl") }

    public func addListener(_ callback: @escaping @Sendable (CommandTrace) -> Void) -> UUID {
        let id = UUID()
        listeners[id] = callback
        return id
    }

    public func removeListener(_ id: UUID) {
        listeners.removeValue(forKey: id)
    }

    public func logPath() -> String? {
        logFileURL?.path
    }

    private func appendJSONLine(_ trace: CommandTrace, to url: URL) {
        guard var data = try? encoder.encode(trace) else { return }
        data.append(0x0A) // newline
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size + data.count > maxFileBytes {
            let old = Self.rotated(url)
            try? FileManager.default.removeItem(at: old)
            try? FileManager.default.moveItem(at: url, to: old)
        }
        if FileManager.default.fileExists(atPath: url.path) {
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            }
        } else {
            try? data.write(to: url, options: .atomic)
        }
    }
}
