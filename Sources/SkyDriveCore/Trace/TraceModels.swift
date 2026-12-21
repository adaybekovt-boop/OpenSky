import Foundation

public enum TraceStage: String, Codable, Sendable, CaseIterable {
    case speechEnd = "speech_end"
    case vadPauseEnd = "vad_pause_end"
    case asrStarted = "asr_started"
    case interimTranscript = "interim_transcript"
    case textReady = "text_ready"
    case planSelected = "plan_selected"
    case firstAction = "first_action"
    case visibleResult = "visible_result"
    case snapshotCollected = "snapshot_collected"
    case stepStarted = "step_started"
    case stepFinished = "step_finished"
    case stopRequested = "stop_requested"
    case userPause = "user_pause"
    case userResume = "user_resume"
    case modelCall = "model_call"
    case modelFirstEvent = "model_first_event"
    case modelResponse = "model_response"
    case confirmationAsked = "confirmation_asked"
    case confirmationResult = "confirmation_result"
    /// A step that ran while the user was still speaking (offset is before speech_end when it was early).
    case speculativeStep = "speculative_step"
    /// A step of the final plan that speculation had already done: not repeated.
    case speculativeReused = "speculative_reused"
    /// Something speculation did that the final command did not need, taken back (an app hidden).
    case speculativeUndone = "speculative_undone"
    /// A plan version dropped mid-phrase: a self-correction, a negation, a revision.
    case speculativeInvalidated = "speculative_invalidated"
    case completed = "completed"
    case failed = "failed"
    case cancelled = "cancelled"
}

public enum TraceStatus: String, Codable, Sendable, Equatable {
    case running
    case succeeded
    case failed
    case cancelled
    case requiresConfirmation = "requires_confirmation"
}

public struct TraceEvent: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let stage: TraceStage
    /// Elapsed milliseconds since `textReady` (or session start).
    public let offsetMs: Double
    public let timestamp: Date
    public let detail: String?

    public init(
        id: UUID = UUID(),
        stage: TraceStage,
        offsetMs: Double,
        timestamp: Date = Date(),
        detail: String? = nil
    ) {
        self.id = id
        self.stage = stage
        self.offsetMs = offsetMs
        self.timestamp = timestamp
        self.detail = detail
    }
}

public struct CommandTrace: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public let inputText: String
    public let startedAt: Date
    public var routeName: String?
    public var handTier: Int?
    public var status: TraceStatus
    public var outputSummary: String?
    public var errorMessage: String?
    public var events: [TraceEvent]
    /// reflex / memory / model — where the plan came from.
    public var planSource: String?
    /// Absent on old JSONL. v2 does not treat completion as proof of a visible change.
    public var latencySchemaVersion: Int?

    /// How many model requests this command cost (0 for reflex and memory plans).
    public var modelCalls: Int { events.filter { $0.stage == .modelCall }.count }

    public init(
        id: UUID = UUID(),
        inputText: String,
        startedAt: Date = Date(),
        routeName: String? = nil,
        handTier: Int? = nil,
        status: TraceStatus = .running,
        outputSummary: String? = nil,
        errorMessage: String? = nil,
        events: [TraceEvent] = [],
        planSource: String? = nil
    ) {
        self.latencySchemaVersion = 2
        self.planSource = planSource
        self.id = id
        self.inputText = inputText
        self.startedAt = startedAt
        self.routeName = routeName
        self.handTier = handTier
        self.status = status
        self.outputSummary = outputSummary
        self.errorMessage = errorMessage
        self.events = events
    }

    public func offsetMs(for stage: TraceStage) -> Double? {
        events.first(where: { $0.stage == stage })?.offsetMs
    }

    public var isVoiceTrace: Bool {
        offsetMs(for: .speechEnd) != nil
    }

    public var speechToVadEndMs: Double? {
        guard let t0 = offsetMs(for: .speechEnd), let t1 = offsetMs(for: .vadPauseEnd) else { return nil }
        return max(0, t1 - t0)
    }

    public var vadEndToTextReadyMs: Double? {
        guard let t0 = offsetMs(for: .vadPauseEnd), let t1 = offsetMs(for: .textReady) else { return nil }
        return max(0, t1 - t0)
    }

    public var speechToFirstActionMs: Double? {
        guard let t0 = offsetMs(for: .speechEnd), let t1 = offsetMs(for: .firstAction) else { return nil }
        return max(0, t1 - t0)
    }

    public var speechToVisibleResultMs: Double? {
        guard let t0 = offsetMs(for: .speechEnd), let tv = offsetMs(for: .visibleResult) else { return nil }
        return max(0, tv - t0)
    }

    /// How long before the end of speech the first speculative step started (positive = earlier).
    public var speculativeLeadMs: Double? {
        guard let t0 = offsetMs(for: .speechEnd), let ts = offsetMs(for: .speculativeStep) else { return nil }
        return t0 - ts
    }

    public var textToPlanMs: Double? {
        guard let t0 = offsetMs(for: .textReady), let t1 = offsetMs(for: .planSelected) else { return nil }
        return max(0, t1 - t0)
    }

    public var textToFirstActionMs: Double? {
        guard let t0 = offsetMs(for: .textReady), let t1 = offsetMs(for: .firstAction) else { return nil }
        return max(0, t1 - t0)
    }

    public var textToVisibleResultMs: Double? {
        guard let t0 = offsetMs(for: .textReady), let tv = offsetMs(for: .visibleResult) else { return nil }
        return max(0, tv - t0)
    }

    public var speechToCompletedMs: Double? {
        guard status == .succeeded, let t0 = offsetMs(for: .speechEnd), let tc = offsetMs(for: .completed) else { return nil }
        return max(0, tc - t0)
    }

    public var textToCompletedMs: Double? {
        guard status == .succeeded, let t0 = offsetMs(for: .textReady), let tc = offsetMs(for: .completed) else { return nil }
        return max(0, tc - t0)
    }

    public func formattedTimeline() -> String {
        let header = "[\(status.rawValue)] «\(inputText)» route=\(routeName ?? "-") tier=\(handTier.map(String.init) ?? "-")"
        let lines = events.map { ev in
            let ms = String(format: "%7.2f ms", ev.offsetMs)
            let suffix = ev.detail.map { " — \($0)" } ?? ""
            return "  +\(ms)  \(ev.stage.rawValue)\(suffix)"
        }
        return ([header] + lines).joined(separator: "\n")
    }
}

public struct LatencyStats: Codable, Sendable, Equatable {
    public let count: Int
    public let minMs: Double
    public let medianMs: Double
    public let p95Ms: Double
    public let worstMs: Double
    public let meanMs: Double

    public static func compute(from values: [Double]) -> LatencyStats? {
        guard !values.isEmpty else { return nil }
        let sorted = values.sorted()
        let count = sorted.count
        let median: Double
        if count % 2 == 1 {
            median = sorted[count / 2]
        } else {
            median = (sorted[count / 2 - 1] + sorted[count / 2]) / 2.0
        }
        let p95Index = min(count - 1, Int(ceil(Double(count) * 0.95)) - 1)
        let mean = sorted.reduce(0, +) / Double(count)
        return LatencyStats(
            count: count,
            minMs: sorted[0],
            medianMs: median,
            p95Ms: sorted[max(0, p95Index)],
            worstMs: sorted[count - 1],
            meanMs: mean
        )
    }
}
