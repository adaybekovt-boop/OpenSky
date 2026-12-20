import Foundation

public final class TraceSession: @unchecked Sendable {
    private let lock = NSLock()
    private let clock = ContinuousClock()
    private let startInstant: ContinuousClock.Instant
    private let baseOffsetMs: Double
    private var trace: CommandTrace

    public init(inputText: String, includeSpeechEnd: Bool = false) {
        self.startInstant = clock.now
        self.baseOffsetMs = 0
        let nowDate = Date()
        var initialEvents: [TraceEvent] = []
        if includeSpeechEnd {
            initialEvents.append(TraceEvent(stage: .speechEnd, offsetMs: 0, timestamp: nowDate, detail: nil))
        }
        initialEvents.append(TraceEvent(stage: .textReady, offsetMs: 0, timestamp: nowDate, detail: "chars=\(inputText.count)"))
        self.trace = CommandTrace(
            inputText: inputText,
            startedAt: nowDate,
            events: initialEvents
        )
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
            TraceEvent(stage: .speechEnd, offsetMs: 0, timestamp: speechEndDate, detail: "voice"),
            TraceEvent(stage: .vadPauseEnd, offsetMs: max(0, vadPauseMs), timestamp: vadEndDate, detail: String(format: "vad_pause=%.2fms", vadPauseMs)),
            TraceEvent(stage: .textReady, offsetMs: textReadyOffset, timestamp: nowDate, detail: String(format: "asr=%.2fms interims=%d chars=%d", asrMs, interimCount, voiceInputText.count)),
        ]
        self.trace = CommandTrace(
            inputText: voiceInputText,
            startedAt: speechEndDate,
            events: initialEvents
        )
    }

    public var id: UUID { trace.id }
    public var inputText: String { lock.lock(); defer { lock.unlock() }; return trace.inputText }
    public var routeName: String { lock.lock(); defer { lock.unlock() }; return trace.routeName ?? "" }

    public func mark(_ stage: TraceStage, detail: String? = nil) {
        let elapsed = elapsedMs()
        let nowDate = Date()
        lock.lock()
        defer { lock.unlock() }
        // Avoid duplicating firstAction if parallel steps mark it simultaneously; keep earliest.
        if stage == .firstAction && trace.events.contains(where: { $0.stage == .firstAction }) {
            return
        }
        trace.events.append(TraceEvent(stage: stage, offsetMs: elapsed, timestamp: nowDate, detail: detail))
    }

    public func setSource(_ source: PlanSource) {
        lock.lock()
        defer { lock.unlock() }
        trace.planSource = source.rawValue
    }

    /// Offset (ms from the session origin) of now.
    public func nowOffsetMs() -> Double { elapsedMs() }

    public func setRoute(name: String, handTier: Int?) {
        lock.lock()
        defer { lock.unlock() }
        trace.routeName = name
        trace.handTier = handTier
    }

    public func finish(status: TraceStatus, summary: String? = nil, error: String? = nil) -> CommandTrace {
        let elapsed = elapsedMs()
        let nowDate = Date()
        lock.lock()
        defer { lock.unlock() }
        trace.status = status
        trace.outputSummary = summary
        trace.errorMessage = error
        switch status {
        case .succeeded:
            if !trace.events.contains(where: { $0.stage == .completed }) {
                trace.events.append(TraceEvent(stage: .completed, offsetMs: elapsed, timestamp: nowDate, detail: summary))
            }
        case .failed:
            trace.events.append(TraceEvent(stage: .failed, offsetMs: elapsed, timestamp: nowDate, detail: error))
        case .cancelled:
            trace.events.append(TraceEvent(stage: .cancelled, offsetMs: elapsed, timestamp: nowDate, detail: error))
        case .requiresConfirmation:
            trace.events.append(TraceEvent(stage: .completed, offsetMs: elapsed, timestamp: nowDate, detail: "requires_confirmation: \(summary ?? "")"))
        case .running:
            break
        }
        return trace
    }

    public func snapshot() -> CommandTrace {
        lock.lock()
        defer { lock.unlock() }
        return trace
    }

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

    public init(logFileURL: URL? = TraceRecorder.defaultLogURL(), maxInMemory: Int = 500) {
        self.logFileURL = logFileURL
        self.maxInMemory = maxInMemory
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
            appendJSONLine(trace, to: url)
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
