import Foundation

/// Corroborate a Silero onset locally. A high posterior on a single tap used to
/// arm interim ASR for the rest of an idle capture. Work only on candidate
/// blocks, before ASR, and retain no audio. All comparisons are scale invariant.
struct SpeechEvidence {
    private var previousPeriod: Int?
    private var voicedFrames = 0

    mutating func reset() { self = Self() }

    /// Two adjacent pitched frames within the existing 256 ms block. No extra
    /// endpoint wait. Carry the last frame across a block boundary for short words.
    mutating func accepts(_ samples: [Float], weak: Bool) -> Bool {
        let size = 512
        var best = 0
        for start in stride(from: 0, through: samples.count - size, by: size) {
            let period = Self.period(samples[start..<(start + size)])
            if let p = period, let q = previousPeriod, abs(p - q) * 4 <= max(p, q) {
                voicedFrames += 1
            } else {
                voicedFrames = period == nil ? 0 : 1
            }
            previousPeriod = period
            best = max(best, voicedFrames)
        }
        return best >= (weak ? 3 : 2)
    }

    /// 32 ms at 4 kHz is enough to check repetition and distinguish a voiced
    /// fundamental from a lone tone or a high note with a similar harmonic.
    private static func period(_ samples: ArraySlice<Float>) -> Int? {
        var x = [Float](repeating: 0, count: 128)
        for i in x.indices {
            let j = samples.startIndex + 4 * i
            x[i] = samples[j] + samples[j + 1] + samples[j + 2] + samples[j + 3]
        }
        let mean = x.reduce(0, +) / Float(x.count)
        var energy: Float = 0, peak: Float = 0
        for i in x.indices {
            x[i] -= mean
            let square = x[i] * x[i]
            energy += square
            peak = max(peak, square)
        }
        guard energy.isFinite, energy > 0, peak < energy * 0.13 else { return nil }
        var best = energy * 0.46
        var period = 0
        for lag in 11...56 {
            var correlation: Float = 0
            for i in lag..<x.count { correlation += x[i] * x[i - lag] }
            if correlation > best { best = correlation; period = lag }
        }
        guard period > 0 else { return nil }
        // Goertzel power at the candidate fundamental. Impacts and pure chimes
        // can be periodic too, but lack either this component or its overtones.
        let k = 2 * cos(2 * Float.pi / Float(period))
        var u: Float = 0, v: Float = 0
        for sample in x {
            let next = sample + k * u - v
            v = u
            u = next
        }
        let power = 2 * (u * u + v * v - k * u * v) / (Float(x.count) * energy)
        return (0.05...0.96).contains(power) ? period : nil
    }
}
