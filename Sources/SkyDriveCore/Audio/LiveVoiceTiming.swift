import Foundation

/// The host callback time approximates the *end* of a 16 kHz input chunk, not a
/// calibrated microphone hardware timestamp. Keep the specific chunk so queues,
/// pre-roll and delayed delivery do not move earlier sample boundaries forward.
struct AudioCaptureTimeline {
    private struct Span {
        let end: Int
        let count: Int
        let capturedAt: ContinuousClock.Instant
    }
    // Only metadata. If a nonstandard chunk size/threshold exhausts history,
    // report the timing as estimated instead of inventing an anchor.
    private var spans = Array<Span?>(repeating: nil, count: 256)
    private var next = 0
    private var used = 0
    private var sampleEnd = 0

    mutating func reset() { next = 0; used = 0; sampleEnd = 0 }

    mutating func append(count: Int, capturedAt: ContinuousClock.Instant) {
        guard count > 0 else { return }
        sampleEnd += count
        spans[next] = Span(end: sampleEnd, count: count, capturedAt: capturedAt)
        next = (next + 1) % spans.count
        used = min(spans.count, used + 1)
    }

    func instant(endSample: Int) -> ContinuousClock.Instant? {
        guard endSample > 0 else { return nil }
        for d in 0..<used {
            let i = (next + spans.count - 1 - d) % spans.count
            guard let s = spans[i], endSample <= s.end, endSample > s.end - s.count else { continue }
            // Subtract samples *after* the boundary, not samples before it.
            return s.capturedAt.advanced(by: .nanoseconds(Int64(endSample - s.end) * 62_500))
        }
        return nil
    }
}

struct LiveVoiceMarks: Sendable {
    let speechEnd: ContinuousClock.Instant
    let vadDetected: ContinuousClock.Instant
    let asrStarted: ContinuousClock.Instant
    let textReady: ContinuousClock.Instant

    init?(speechEnd: ContinuousClock.Instant?, vadDetected: ContinuousClock.Instant,
          asrStarted: ContinuousClock.Instant, textReady: ContinuousClock.Instant) {
        guard let speechEnd, speechEnd <= vadDetected, vadDetected <= asrStarted, asrStarted <= textReady else { return nil }
        self.speechEnd = speechEnd
        self.vadDetected = vadDetected
        self.asrStarted = asrStarted
        self.textReady = textReady
    }

    static func ms(_ start: ContinuousClock.Instant, _ end: ContinuousClock.Instant) -> Double {
        let d = start.duration(to: end).components
        return Double(d.seconds) * 1000 + Double(d.attoseconds) / 1e15
    }
}

/// One entry per capture; no command or effect is ever replayed from this memo.
/// Caches nil (a preview miss) too. Final routing always evaluates the fresh text.
struct InterimPreviewMemo<Value> {
    private var entry: (text: String, value: Value)?
    mutating func reset() { entry = nil }

    /// The remembered value for exactly this text (a remembered miss comes back as the Value nil), else nothing.
    func cached(_ text: String) -> Value? {
        guard let entry, entry.text == text else { return nil }
        return .some(entry.value)
    }

    mutating func store(_ text: String, _ value: Value) { entry = (text, value) }

    mutating func preview(_ text: String, using resolve: (String) -> Value) -> Value {
        if let entry, entry.text == text { return entry.value }
        let value = resolve(text)
        entry = (text, value)
        return value
    }
}
