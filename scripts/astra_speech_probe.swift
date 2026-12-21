import Foundation

// Optional offline cross-check, independent of the waveform generator in Swift Testing.
// Compile alongside SpeechEvidence.swift and run from the repository root.
// Uses an existing ffmpeg with the Flite filter. No file output or microphone.
@main
enum AcousticProbe {
    private static let phases = [0, 243, 1_703, 3_952]

    private static func synthesize(_ word: String, voice: String) throws -> [Float] {
        let p = Process(), pipe = Pipe()
        p.executableURL = URL(fileURLWithPath: CommandLine.arguments[1])
        p.arguments = ["-hide_banner", "-nostdin", "-loglevel", "error", "-f", "lavfi",
                       "-i", "flite=text=\(word):voice=\(voice)", "-ar", "16000", "-ac", "1",
                       "-f", "f32le", "pipe:1"]
        p.standardOutput = pipe
        try p.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0, !data.isEmpty, data.count % 4 == 0 else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    private static func hits(_ wave: [Float], _ cues: SpeechEvidence.Cues, weak: Bool, noise: Double) -> Int {
        var seed: UInt32 = 862
        let rms = sqrt(wave.map { Double($0 * $0) }.reduce(0, +) / Double(wave.count))
        let pcm = wave.map { v in
            seed = seed &* 1_664_525 &+ 1_013_904_223
            let hiss = (Double(seed) / 2_147_483_648 - 1) * noise * sqrt(3)
            return Float(0.0005 * (Double(v) / rms + hiss))
        }
        return phases.filter { offset in
            let s = [Float](repeating: 0, count: offset) + pcm + [Float](repeating: 0, count: 4_096)
            var evidence = SpeechEvidence(cues: cues)
            return stride(from: 0, to: s.count - 4_095, by: 4_096).contains { pos in
                evidence.accepts(Array(s[pos..<(pos + 4_096)]), weak: weak)
            }
        }.count
    }

    static func main() throws {
        guard CommandLine.arguments.count == 2 else {
            print("Укажите путь к ffmpeg с поддержкой Flite.")
            exit(2)
        }
        let files = try FileManager.default.contentsOfDirectory(
            at: URL(fileURLWithPath: "Resources/Sounds"), includingPropertiesForKeys: nil
        ).filter { $0.pathExtension == "wav" }
        let start = ContinuousClock.now
        let cues = SpeechEvidence.Cues(files)
        print("Профили сигналов", cues.count, ContinuousClock.now - start)
        guard cues.count > 0 else { throw CocoaError(.fileReadCorruptFile) }

        func measure(_ name: String, _ waves: [[Float]]) {
            let n = waves.count * phases.count
            let totals = [(false, 0.0), (false, 0.1), (true, 0.1)].map { weak, noise in
                waves.reduce(0) { $0 + hits($1, cues, weak: weak, noise: noise) }
            }
            print(name, "n=\(n)", "без шума / 20 дБ / 20 дБ при слабом VAD", totals)
        }
        for second in [false, true] {
            let voices = second ? ["kal16", "awb", "rms", "slt"] : ["slt", "awb", "rms", "kal"]
            let words = second
                ? ["pause", "halt", "cancel", "wait", "open the notes", "please stop", "next tab", "help", "quiet", "go back"]
                : ["stop", "yes", "no", "da", "nyet", "next", "open", "play", "brave", "open the browser"]
            var speech = [[Float]](), stop = [[Float]]()
            for voice in voices {
                for word in words {
                    let wave = try synthesize(word, voice: voice)
                    speech.append(wave)
                    if word == "stop" { stop.append(wave) }
                }
            }
            measure("Принято речевых образцов", speech)
            if !stop.isEmpty { measure("Из них stop", stop) }
            let frequencies = second ? Array(stride(from: 65, through: 370, by: 17))
                : [60, 85, 100, 125, 148, 180, 240, 310, 400, 720]
            let hum = frequencies.map { hz in
                (0..<16_000).map { i -> Float in
                    let a = 2 * Double.pi * (Double(i) / 16_000) * Double(hz)
                    if second {
                        let first = sin(a) + 0.25 * sin(2 * a)
                        return Float(first + (0.33 * sin(3 * a) + 0.1 * sin(4 * a)))
                    }
                    return Float(sin(a) + 0.45 * sin(2 * a) + 0.21 * sin(3 * a))
                }
            }
            measure("Ложные срабатывания на гуле", hum)
        }

        // Intentionally force every block past Silero, even at 0 dB SNR.
        // These are stress limits for this gate alone, not false actions/hour.
        var motors = [[Float]]()
        for modulated in [false, true] {
            for hz in stride(from: 72, through: 376, by: 7) {
                motors.append((0..<8_192).map { i -> Float in
                    let t = Double(i) / 16_000
                    let a = 2 * Double.pi * t * Double(hz)
                    let envelope = modulated ? 1 + 0.21 * sin(2 * Double.pi * t * 8) : 1
                    let tone = sin(a) + 0.42 * sin(2 * a) + 0.24 * sin(3 * a) + 0.11 * sin(5 * a)
                    return Float(envelope * tone)
                })
            }
        }
        for db in [20, 16, 12, 8, 4, 0] {
            let noise = pow(10.0, -Double(db) / 20)
            let counts = [false, true].map { weak in
                motors.reduce(0) { $0 + hits($1, cues, weak: weak, noise: noise) }
            }
            print("Гул с шумом \(db) дБ, n=\(motors.count * phases.count), высокий / слабый VAD", counts)
        }
    }
}
