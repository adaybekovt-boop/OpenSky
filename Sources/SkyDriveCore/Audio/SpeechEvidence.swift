import Foundation

/// Corroborate a Silero onset locally. A high posterior on a single tap used to
/// arm interim ASR for the rest of an idle capture. Work only on candidate
/// blocks, before ASR, and retain no audio. All comparisons are scale invariant.
struct SpeechEvidence {
    private struct Pitch {
        let hz: Float
        let clarity: Float
        let energy: Float

        func continues(_ before: Pitch) -> Bool {
            let motion = abs(hz - before.hz)
            let ratio = min(energy, before.energy) / max(energy, before.energy)
            guard motion <= max(hz, before.hz) * 0.22, ratio > 0.05,
                  max(clarity, before.clarity) >= 0.60 else { return false }
            // A motor can have a fundamental and overtones as strong as a
            // vowel. Two near-perfect repetitions at fixed pitch, including
            // the cut edge of such a tone, are weak evidence of speech.
            if max(clarity, before.clarity) > 0.98 {
                return motion > 1.25 && min(clarity, before.clarity) > 0.92 && ratio > 0.67
            }
            return true
        }
    }

    /// Correlation profiles of the synthetic earcons shipped with the app.
    /// No path to a recording, sound output or playback observer is needed.
    struct Cues: Sendable {
        static let bundled = Cues((Bundle.main.urls(forResourcesWithExtension: "wav", subdirectory: "Sounds") ?? []).map { $0 as URL })
        private var signatures: [[Float]] = []
        var count: Int { signatures.count }

        init(_ files: [URL]) {
            for file in files.prefix(12) {
                guard let samples = Self.samples(file) else { continue }
                let padded = [Float](repeating: 0, count: 384) + samples + [Float](repeating: 0, count: 384)
                for i in stride(from: 0, through: padded.count - 512, by: 128) {
                    if let frame = SpeechEvidence.analyze(padded[i..<(i + 512)]) {
                        signatures.append(frame.score)
                    }
                }
            }
        }

        // The app ships 48 kHz stereo PCM16. A missing, changed or malformed
        // resource leaves the independent pitch/impulse checks in place.
        private static func samples(_ file: URL) -> [Float]? {
            guard file.isFileURL, let data = try? Data(contentsOf: file, options: .mappedIfSafe),
                  (44...200_000).contains(data.count), data.starts(with: "RIFF".utf8),
                  data[8..<16].elementsEqual("WAVEfmt ".utf8),
                  data[20..<28].elementsEqual([1, 0, 2, 0, 128, 187, 0, 0]), data[34] == 16, data[35] == 0,
                  let start = data.range(of: Data("data".utf8), in: 36..<data.count)?.upperBound,
                  start + 4 <= data.count else { return nil }
            return data.withUnsafeBytes { bytes -> [Float]? in
                let length = Int(UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: start, as: UInt32.self)))
                guard length >= 12, start + 4 + length <= data.count else { return nil }
                return stride(from: start + 4, through: start + 4 + length - 12, by: 12).map { i in
                    var sum = 0
                    for j in 0..<6 {
                        let sample = bytes.loadUnaligned(fromByteOffset: i + 2 * j, as: Int16.self)
                        sum += Int(Int16(littleEndian: sample))
                    }
                    return Float(sum) / (6 * 32_768)
                }
            }
        }

        func resemblesCue(_ score: [Float]) -> Bool {
            signatures.contains { reference in
                var distance: Float = 0
                for i in 1...48 {
                    let d = reference[i] - score[i]
                    distance += d * d
                    // RMS difference in normalized autocorrelation, over 12 ms
                    // of lags. Allow short room reflections and speaker coloration.
                    if distance > 48 * 0.18 * 0.18 { return false }
                }
                return true
            }
        }
    }

    private let cues: Cues
    init(cues: Cues = .bundled) { self.cues = cues }

    private var previousPitch: Pitch?
    private var voicedFrames = 0

    mutating func reset() {
        previousPitch = nil
        voicedFrames = 0
    }

    /// Two adjacent pitched frames within the existing 256 ms block. No extra
    /// endpoint wait. Carry only the last pitch across a boundary for short words.
    mutating func accepts(_ samples: [Float], weak: Bool) -> Bool {
        let size = 512
        var best = 0
        for start in stride(from: 0, through: samples.count - size, by: size) {
            let pitch = estimatePitch(samples[start..<(start + size)])
            if let p = pitch, let q = previousPitch, p.continues(q) {
                voicedFrames += 1
            } else {
                voicedFrames = pitch == nil ? 0 : 1
            }
            previousPitch = pitch
            best = max(best, voicedFrames)
        }
        return best >= (weak ? 3 : 2)
    }

    /// 32 ms at 4 kHz is enough to check repetition and distinguish a voiced
    /// fundamental from a lone tone or a high note with a similar harmonic.
    private static func analyze(_ samples: ArraySlice<Float>) -> (signal: [Float], score: [Float], energy: Float)? {
        var x = [Float](repeating: 0, count: 128)
        for i in x.indices {
            let j = samples.startIndex + 4 * i
            x[i] = samples[j] + samples[j + 1] + samples[j + 2] + samples[j + 3]
        }
        let mean = x.reduce(0, +) / Float(x.count)
        var energy: Float = 0, amplitudePeak: Float = 0
        for i in x.indices {
            x[i] -= mean
            let square = x[i] * x[i]
            energy += square
            amplitudePeak = max(amplitudePeak, square)
        }
        guard energy.isFinite, energy > 0, amplitudePeak < energy * 0.13 else { return nil }
        // Normalize over the overlap, not the entire frame. Otherwise a
        // low voice loses nearly half its possible correlation to padding.
        var score = [Float](repeating: 0, count: 58)
        var overlap = 2 * energy
        for lag in 1...57 {
            overlap -= x[lag - 1] * x[lag - 1] + x[x.count - lag] * x[x.count - lag]
            guard overlap > 0.45 * energy else { continue }
            var sum: Float = 0
            for i in lag..<x.count { sum += x[i] * x[i - lag] }
            score[lag] = 2 * sum / overlap
        }
        return (x, score, energy)
    }

    private func estimatePitch(_ samples: ArraySlice<Float>) -> Pitch? {
        guard let (x, score, energy) = Self.analyze(samples) else { return nil }
        var peak = 0
        for lag in 11...56 where score[lag] > 0.5 && score[lag] > score[peak] + 0.035 {
            if score[lag] > score[lag - 1], score[lag] >= score[lag + 1] { peak = lag }
        }
        guard peak > 0 else { return nil }
        // Interpolate the peak so sub-sample pitch motion is not rounded away.
        let left = score[peak - 1], right = score[peak + 1]
        let shift = 0.5 * (right - left) / (2 * score[peak] - left - right)
        let period = Float(peak) + shift
        let clarity = score[peak] + 0.25 * (right - left) * shift
        // Goertzel power at the candidate fundamental. Impacts and pure chimes
        // can be periodic too, but lack either this component or its overtones.
        let k = 2 * cos(2 * Float.pi / period)
        var u: Float = 0, v: Float = 0
        for sample in x {
            let next = sample + k * u - v
            v = u
            u = next
        }
        let power = 2 * (u * u + v * v - k * u * v) / (Float(x.count) * energy)
        let minimumPower: Float = cues.count == 0 ? 0.055 : 0.012
        guard (minimumPower...0.96).contains(power), !cues.resemblesCue(score) else { return nil }
        return Pitch(hz: 4_000 / period, clarity: clarity, energy: energy)
    }
}
