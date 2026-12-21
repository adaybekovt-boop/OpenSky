import Accelerate
import COnnxRuntime
import Foundation

/// GigaAM-v4 (Sber, MIT): Russian speech recognition, the CTC model with two heads. The e2e head writes punctuated text
/// with digits; the raw head plain lowercase words. It runs as an ONNX model (int8, ~240 MB) on the CPU through ONNX Runtime,
/// which is loaded at run time: without the library or the model, speech stays with Parakeet.
public actor GigaAMASR {
    public static let modelFile = "v4_ctc_int8.onnx"
    public static let modelSHA256 = "53dccb31991b678dccfc3268d59dbb8ffef6abe52692a897ccb92ae5acc5061f"

    /// ~/Library/Application Support/SkyDrive/GigaAM
    public static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SkyDrive/GigaAM", isDirectory: true)
    }
    public static var modelURL: URL { directory.appendingPathComponent(modelFile) }
    public static var isInstalled: Bool { FileManager.default.fileExists(atPath: modelURL.path) && runtimeURL != nil }

    /// libonnxruntime.dylib: inside the app (Contents/Frameworks), next to the model, or in the source tree (swift run).
    static var runtimeURL: URL? {
        var places: [URL] = []
        if let f = Bundle.main.privateFrameworksURL { places.append(f.appendingPathComponent("libonnxruntime.dylib")) }
        places.append(directory.appendingPathComponent("libonnxruntime.dylib"))
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        places.append(source.appendingPathComponent("Vendor/onnxruntime/libonnxruntime.dylib"))
        return places.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private var session: UnsafeMutableRawPointer?

    public init() {}

    public var isReady: Bool { session != nil }

    /// Loads the runtime and the model and runs one warm-up pass. Throws when either is missing.
    public func load() throws -> Double {
        if session != nil { return 0 }
        let t0 = ContinuousClock.now
        guard let lib = Self.runtimeURL else { throw Self.error("нет ONNX Runtime") }
        guard FileManager.default.fileExists(atPath: Self.modelURL.path) else { throw Self.error("нет модели GigaAM") }
        var err = [CChar](repeating: 0, count: 512)
        if sd_ort_load(lib.path, &err, Int32(err.count)) != 0 { throw Self.error(String(cString: err)) }
        let threads = Int32(max(2, min(6, ProcessInfo.processInfo.activeProcessorCount / 2)))
        guard let s = sd_ort_open(Self.modelURL.path, threads, &err, Int32(err.count)) else { throw Self.error(String(cString: err)) }
        session = s
        _ = try? run(Array(repeating: 0, count: 16_000), head: 0)
        let d = t0.duration(to: .now)
        return Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15
    }

    /// Text for 16 kHz mono samples (e2e head: punctuation and digits).
    public func transcribe(_ samples: [Float]) throws -> String {
        try run(samples, head: 0)
    }

    private func run(_ samples: [Float], head: Int) throws -> String {
        guard let session else { throw Self.error("GigaAM не загружен") }
        // The model wants at least ~0.5 s; short phrases are padded with silence.
        var x = samples
        if x.count < 8_000 { x += [Float](repeating: 0, count: 8_000 - x.count) }
        let (features, frames) = LogMel.shared.features(x)
        guard frames > 0 else { return "" }
        var ids = [Int64](repeating: 0, count: frames)
        var err = [CChar](repeating: 0, count: 512)
        let n = features.withUnsafeBufferPointer { f in
            sd_ort_run_ctc(session, f.baseAddress, Int64(LogMel.mels), Int64(frames), Int32(head), &ids, Int64(ids.count), &err, Int32(err.count))
        }
        guard n >= 0 else { throw Self.error(String(cString: err)) }
        let vocab = head == 0 ? Self.e2eVocabulary : Self.rawVocabulary
        return Self.collapse(ids.prefix(Int(n)), vocab).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// CTC: repeats merge, the blank (the id after the last letter) separates them.
    static func collapse<S: Sequence>(_ ids: S, _ vocab: [String]) -> String where S.Element == Int64 {
        let blank = Int64(vocab.count)
        var out = ""
        var prev: Int64 = -1
        for i in ids {
            if i != blank, i != prev, i >= 0, i < blank { out += vocab[Int(i)] }
            prev = i
        }
        return out
    }

    static func error(_ s: String) -> NSError {
        NSError(domain: "SkyDrive.GigaAM", code: 1, userInfo: [NSLocalizedDescriptionKey: s])
    }

    static let e2eVocabulary: [String] = [" ", "!", "\"", "%", "&", "'", "+", ",", "-", ".", "/", "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", ":", ";", "?", "A", "B", "C", "D", "E", "F", "G", "H", "I", "J", "K", "L", "M", "N", "O", "P", "Q", "R", "S", "T", "U", "V", "W", "X", "Y", "Z", "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z", "°", "Ё", "А", "Б", "В", "Г", "Д", "Е", "Ж", "З", "И", "Й", "К", "Л", "М", "Н", "О", "П", "Р", "С", "Т", "У", "Ф", "Х", "Ц", "Ч", "Ш", "Щ", "Ъ", "Ы", "Ь", "Э", "Ю", "Я", "а", "б", "в", "г", "д", "е", "ж", "з", "и", "й", "к", "л", "м", "н", "о", "п", "р", "с", "т", "у", "ф", "х", "ц", "ч", "ш", "щ", "ъ", "ы", "ь", "э", "ю", "я", "ё", "—", "№"]
    static let rawVocabulary: [String] = [" ", "'", "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x", "y", "z", "а", "б", "в", "г", "д", "е", "ж", "з", "и", "й", "к", "л", "м", "н", "о", "п", "р", "с", "т", "у", "ф", "х", "ц", "ч", "ш", "щ", "ъ", "ы", "ь", "э", "ю", "я"]
    static let headOrder = ["e2e", "raw"]
}

/// GigaAM's features: torchaudio MelSpectrogram (16 kHz, n_fft = win = 320, hop 160, no centering, periodic Hann,
/// power 2, 64 HTK mel bands 0–8000 Hz, no norm), then ln(clamp(x, 1e-9, 1e9)). Laid out [64, frames].
final class LogMel: @unchecked Sendable {
    static let shared = LogMel()
    static let mels = 64
    static let nfft = 320, hop = 160, bins = 161

    private let window: [Float]
    private let cosT: [Float]     // [320, 161]
    private let sinT: [Float]     // [320, 161]
    private let bank: [Float]     // [161, 64]

    private init() {
        let n = Self.nfft, b = Self.bins
        window = (0..<n).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(n)) }
        var c = [Float](repeating: 0, count: n * b), s = c
        for t in 0..<n { for k in 0..<b {
            let a = 2 * Double.pi * Double(t * k) / Double(n)
            c[t * b + k] = Float(cos(a)); s[t * b + k] = Float(sin(a))
        } }
        cosT = c; sinT = s
        func hz2mel(_ f: Double) -> Double { 2595 * log10(1 + f / 700) }
        func mel2hz(_ m: Double) -> Double { 700 * (pow(10, m / 2595) - 1) }
        let lo = hz2mel(0), hi = hz2mel(8000)
        let pts = (0..<(Self.mels + 2)).map { mel2hz(lo + (hi - lo) * Double($0) / Double(Self.mels + 1)) }
        var fb = [Float](repeating: 0, count: b * Self.mels)
        for k in 0..<b {
            let f = 8000 * Double(k) / Double(b - 1)
            for m in 0..<Self.mels {
                let down = (f - pts[m]) / (pts[m + 1] - pts[m])
                let up = (pts[m + 2] - f) / (pts[m + 2] - pts[m + 1])
                fb[k * Self.mels + m] = Float(max(0, min(down, up)))
            }
        }
        bank = fb
    }

    func features(_ x: [Float]) -> ([Float], Int) {
        let n = Self.nfft, b = Self.bins, m = Self.mels
        guard x.count >= n else { return ([], 0) }
        let frames = 1 + (x.count - n) / Self.hop
        var framed = [Float](repeating: 0, count: frames * n)
        for i in 0..<frames {
            x.withUnsafeBufferPointer { src in
                window.withUnsafeBufferPointer { w in
                    framed.withUnsafeMutableBufferPointer { dst in
                        vDSP_vmul(src.baseAddress! + i * Self.hop, 1, w.baseAddress!, 1, dst.baseAddress! + i * n, 1, vDSP_Length(n))
                    }
                }
            }
        }
        var re = [Float](repeating: 0, count: frames * b), im = re
        vDSP_mmul(framed, 1, cosT, 1, &re, 1, vDSP_Length(frames), vDSP_Length(b), vDSP_Length(n))
        vDSP_mmul(framed, 1, sinT, 1, &im, 1, vDSP_Length(frames), vDSP_Length(b), vDSP_Length(n))
        var power = [Float](repeating: 0, count: frames * b)
        vDSP_vmul(re, 1, re, 1, &power, 1, vDSP_Length(frames * b))
        vDSP_vma(im, 1, im, 1, power, 1, &power, 1, vDSP_Length(frames * b))
        var mel = [Float](repeating: 0, count: frames * m)
        vDSP_mmul(power, 1, bank, 1, &mel, 1, vDSP_Length(frames), vDSP_Length(m), vDSP_Length(b))
        var lo: Float = 1e-9, hi: Float = 1e9
        vDSP_vclip(mel, 1, &lo, &hi, &mel, 1, vDSP_Length(frames * m))
        var count = Int32(frames * m)
        vvlogf(&mel, mel, &count)
        // [frames, 64] → [64, frames]
        var out = [Float](repeating: 0, count: frames * m)
        vDSP_mtrans(mel, 1, &out, 1, vDSP_Length(m), vDSP_Length(frames))
        return (out, frames)
    }
}
