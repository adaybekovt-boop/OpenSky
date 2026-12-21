import Foundation

/// The audio the barge-in listener reads: only speech, never the silence before it.
/// Before speech starts it keeps a short pre-roll (320 ms); a phrase longer than ~3.5 s is not «стоп» and is not read.
public struct BargeBuffer: Sendable {
    public static let preRollSamples = 5_120      // 320 ms at 16 kHz
    public static let maxSpeechSamples = 56_000   // 3.5 s

    private var samples: [Float] = []
    private var speaking = false
    private var tooLong = false

    public init() {}

    /// Adds one chunk with the VAD events it produced. Returns each finished short phrase to read.
    public mutating func feed(_ chunk: [Float], events: [VADEvent]) -> [[Float]] {
        if !tooLong, samples.count + chunk.count > Self.preRollSamples + Self.maxSpeechSamples {
            tooLong = speaking || !events.isEmpty
            samples = tooLong ? [] : Array(chunk.suffix(Self.preRollSamples))
        } else if !tooLong { samples.append(contentsOf: chunk) }
        var ready: [[Float]] = []
        for event in events {
            switch event {
            case .speechStarted:
                speaking = true
            case .speechEnded:
                if speaking, !tooLong, !samples.isEmpty { ready.append(samples) }
                samples.removeAll(keepingCapacity: true)
                speaking = false
                tooLong = false
            }
        }
        if !speaking, samples.count > Self.preRollSamples {
            samples.removeFirst(samples.count - Self.preRollSamples)
        }
        return ready
    }
}
