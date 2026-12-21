import AVFoundation
import Foundation

public enum MicrophoneError: Error, LocalizedError, Sendable {
    case permissionDenied
    case permissionNotDetermined
    case engineStartFailed(String)
    case converterInitFailed

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "Нет доступа к микрофону. Выдайте право в Системные настройки → Конфиденциальность и безопасность → Микрофон."
        case .permissionNotDetermined:
            return "Право на микрофон ещё не запрошено."
        case .engineStartFailed(let msg):
            return "Не удалось запустить AVAudioEngine: \(msg)"
        case .converterInitFailed:
            return "Не удалось создать AVAudioConverter для 16 kHz mono."
        }
    }
}

public struct AudioChunk: Sendable {
    public let samples: [Float]
    public let capturedAt: ContinuousClock.Instant

    public init(samples: [Float], capturedAt: ContinuousClock.Instant = ContinuousClock().now) {
        self.samples = samples
        self.capturedAt = capturedAt
    }
}

/// Always-warm AVAudioEngine microphone capture resampled to 16 kHz mono Float32.
/// Audio hardware stays warm in standby; pressing the hotkey flips a lock-free flag (sub-millisecond start)
/// and prepends a short pre-roll ring buffer so the first syllable is never clipped.
// Not Sendable on its own: it owns an `AVAudioEngine` and its converter, and guards all of its state with one lock.
public final class WarmMicrophone: @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000

    private let lock = NSLock()
    private let audioEngine = AVAudioEngine()
    private var converter: AVAudioConverter?
    /// 16 kHz mono Float32; nil only if the system cannot describe it (then the microphone reports a converter error instead of stopping the app).
    private let targetFormat: AVAudioFormat?

    private var isWarmed = false
    private var isCapturing = false
    private var onChunk: (@Sendable (AudioChunk) -> Void)?

    // Keep 256 ms pre-roll ring buffer (4096 samples at 16 kHz) while warm in standby
    private let preRollCapacity = 4096
    private var preRollBuffer: [Float] = []

    /// How long the engine keeps running after the last use; nil ⇒ forever. Resting saves power and turns the microphone indicator off.
    public var holdProvider: @Sendable () -> TimeInterval? = {
        MicWarmPolicy.stored == .always ? nil : LoadGovernor.now().micHoldSeconds
    }
    private var coolDownWork: DispatchWorkItem?
    private var configObserver: NSObjectProtocol?

    public init() {
        self.targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        )
        self.preRollBuffer.reserveCapacity(preRollCapacity * 2)
        // Headphones connected or taken off, another input chosen: the engine stops by itself and must be brought back on the new device.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: audioEngine, queue: nil) { [weak self] _ in
            self?.audioDeviceChanged()
        }
    }

    /// The hardware changed under a running engine. What was being heard goes on with the new device: the engine is built again
    /// for its format (a Bluetooth device needs a moment, so a few tries), and a phrase in progress keeps its callback.
    private func audioDeviceChanged() {
        lock.lock()
        let wasWarmed = isWarmed
        isWarmed = false
        lock.unlock()
        guard wasWarmed else { return }
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        rewarm(triesLeft: 6)
    }

    private func rewarm(triesLeft: Int) {
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            do {
                _ = try self.warmUp()
            } catch {
                if triesLeft > 1 { self.rewarm(triesLeft: triesLeft - 1) }
                else {
                    // No input device came back: whatever was listening stops, and the next press starts afresh.
                    self.lock.lock(); self.isCapturing = false; self.onChunk = nil; self.lock.unlock()
                }
            }
        }
    }

    deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        stopEngine()
    }

    public static func authorizationStatus() -> AVAuthorizationStatus {
        AVCaptureDevice.authorizationStatus(for: .audio)
    }

    public static func requestPermission() async -> Bool {
        let status = authorizationStatus()
        switch status {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    public var isWarm: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isWarmed
    }

    public var isRecording: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isCapturing
    }

    /// Starts AVAudioEngine once ahead of time and keeps an active tap in standby.
    /// Returns the warm-up startup duration in milliseconds.
    @discardableResult
    public func warmUp() throws -> Double {
        let status = Self.authorizationStatus()
        if status == .denied || status == .restricted {
            throw MicrophoneError.permissionDenied
        }
        if status == .notDetermined {
            throw MicrophoneError.permissionNotDetermined
        }

        lock.lock()
        if isWarmed {
            lock.unlock()
            return 0
        }
        lock.unlock()

        let clock = ContinuousClock()
        let t0 = clock.now

        let inputNode = audioEngine.inputNode
        let hwFormat = inputNode.outputFormat(forBus: 0)
        guard hwFormat.sampleRate > 0, hwFormat.channelCount > 0, let target = targetFormat,
              let conv = AVAudioConverter(from: hwFormat, to: target) else {
            throw MicrophoneError.converterInitFailed
        }

        self.converter = conv
        inputNode.removeTap(onBus: 0)

        // ~32 ms tap buffers at hardware sample rate (e.g. 1536 frames at 48 kHz -> ~512 frames at 16 kHz)
        let tapFrameCount = AVAudioFrameCount(max(512, Int(hwFormat.sampleRate * 0.032)))
        inputNode.installTap(onBus: 0, bufferSize: tapFrameCount, format: hwFormat) { [weak self] buffer, _ in
            self?.handleInputBuffer(buffer)
        }

        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            inputNode.removeTap(onBus: 0)
            throw MicrophoneError.engineStartFailed(error.localizedDescription)
        }

        lock.lock()
        isWarmed = true
        lock.unlock()
        scheduleCooldown()

        let dt = t0.duration(to: clock.now)
        return Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
    }

    /// Toggles recording ON without restarting AVAudioEngine (target: < 0.1 ms).
    /// Returns toggle latency in milliseconds and emits any pre-roll samples first.
    @discardableResult
    public func startRecording(onChunk: @escaping @Sendable (AudioChunk) -> Void) throws -> Double {
        try startRecording(includePreRoll: true, onChunk: onChunk)
    }

    /// Audio captured before an approval card appeared must never answer it.
    @discardableResult
    func startRecording(includePreRoll: Bool, onChunk: @escaping @Sendable (AudioChunk) -> Void) throws -> Double {
        if !isWarm {
            _ = try warmUp()
        }
        let clock = ContinuousClock()
        let t0 = clock.now

        lock.lock()
        let preRoll = includePreRoll ? preRollBuffer : []
        preRollBuffer.removeAll(keepingCapacity: true)
        self.onChunk = onChunk
        self.isCapturing = true
        coolDownWork?.cancel()
        coolDownWork = nil
        lock.unlock()

        let dt = t0.duration(to: clock.now)
        let toggleMs = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15

        if !preRoll.isEmpty {
            onChunk(AudioChunk(samples: preRoll, capturedAt: clock.now))
        }
        return toggleMs
    }

    /// Stops capturing while leaving AVAudioEngine warm for the next hotkey press.
    public func stopRecording() {
        lock.lock()
        isCapturing = false
        onChunk = nil
        preRollBuffer.removeAll(keepingCapacity: true)
        lock.unlock()
        scheduleCooldown()
    }

    /// After the hold time without use the engine stops by itself.
    private func scheduleCooldown() {
        lock.lock()
        coolDownWork?.cancel()
        coolDownWork = nil
        lock.unlock()
        guard let hold = holdProvider() else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.lock.lock(); let busy = self.isCapturing; self.lock.unlock()
            if !busy { self.stopEngine() }
        }
        lock.lock(); coolDownWork = work; lock.unlock()
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + hold, execute: work)
    }

    /// Fully shuts down the audio engine (called on app exit).
    public func stopEngine() {
        lock.lock()
        let wasWarmed = isWarmed
        isCapturing = false
        isWarmed = false
        onChunk = nil
        preRollBuffer.removeAll()
        lock.unlock()

        if wasWarmed {
            audioEngine.inputNode.removeTap(onBus: 0)
            audioEngine.stop()
        }
    }

    private func handleInputBuffer(_ buffer: AVAudioPCMBuffer) {
        guard let samples16k = resampleTo16kMono(buffer), !samples16k.isEmpty else { return }
        let now = ContinuousClock().now

        lock.lock()
        if isCapturing, let callback = onChunk {
            lock.unlock()
            callback(AudioChunk(samples: samples16k, capturedAt: now))
        } else {
            // Standby pre-roll ring buffer
            preRollBuffer.append(contentsOf: samples16k)
            if preRollBuffer.count > preRollCapacity {
                preRollBuffer.removeFirst(preRollBuffer.count - preRollCapacity)
            }
            lock.unlock()
        }
    }

    private func resampleTo16kMono(_ buffer: AVAudioPCMBuffer) -> [Float]? {
        guard let converter else { return nil }
        let ratio = Self.targetSampleRate / buffer.format.sampleRate
        let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 16
        guard let target = targetFormat, let outBuffer = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: outCapacity) else {
            return nil
        }

        final class InputBox: @unchecked Sendable {
            var consumed = false
            let buffer: AVAudioPCMBuffer
            init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
        }
        let box = InputBox(buffer)

        var error: NSError?
        let status = converter.convert(to: outBuffer, error: &error) { _, outStatus in
            if box.consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            box.consumed = true
            outStatus.pointee = .haveData
            return box.buffer
        }
        guard status != .error, error == nil,
              let channelData = outBuffer.floatChannelData,
              outBuffer.frameLength > 0 else {
            return nil
        }
        let count = Int(outBuffer.frameLength)
        return Array(UnsafeBufferPointer(start: channelData[0], count: count))
    }
}
