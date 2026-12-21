import Foundation
import Testing
@testable import SkyDriveCore

// Synthetic PCM only. These fixtures exercise framing and dispatch, not the accuracy of a neural model.
enum AstraPCM {
    static let sounds = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("Resources/Sounds")
    static let names = ["heard", "done", "call_start", "call_end", "error", "question", "sticker"]
    static let profiles = SpeechEvidence.Cues(names.map { sounds.appendingPathComponent($0 + ".wav") })

    static func silence(_ n: Int) -> [Float] { [Float](repeating: 0, count: n) }

    static func noise(_ n: Int, gain: Float) -> [Float] {
        var seed: UInt32 = 718
        return (0..<n).map { _ in
            seed = 1_664_525 &* seed &+ 1_013_904_223
            return gain * (Float(seed >> 8) / 8_388_608 - 1)
        }
    }

    static func voice(_ n: Int = 3_584, gain: Float = 0.002, hz: Double = 145) -> [Float] {
        var samples = noise(n, gain: gain * 0.15)
        for i in samples.indices {
            let t = Double(i) / 16_000
            let a = 2 * Double.pi * (hz * t + 32 * t * t)
            let envelope = min(1, Double(min(i, n - i)) / 280)
            samples[i] += gain * Float(envelope * (sin(a) + 0.65 * sin(3 * a) + 0.32 * sin(8 * a)))
        }
        return samples
    }

    // Independently mix and decimate both generations of bundled 48 kHz PCM16
    // resources. No output device or microphone is involved.
    static func cue(_ name: String) throws -> [Float] {
        let url = sounds.appendingPathComponent("\(name).wav")
        let data = try Data(contentsOf: url)
        try #require(data.count >= 44 && data[20] == 1 && data[34] == 16)
        let channels = Int(data[22])
        try #require((1...2).contains(channels) && data[23] == 0)
        try #require(data[24..<28].elementsEqual([128, 187, 0, 0]))
        let sampleCount = 3 * channels
        let step = 2 * sampleCount
        let start = try #require(data.range(of: Data("data".utf8), in: 36..<data.count)?.upperBound)
        try #require(start + 4 <= data.count)
        let count = data[start...].withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
        try #require(count >= step && count <= 4 * 48_000 && start + 4 + count <= data.count)
        return data[(start + 4)..<(start + 4 + count)].withUnsafeBytes { bytes in
            stride(from: 0, through: count - step, by: step).map { i in
                var sum = 0
                for j in 0..<sampleCount { sum += Int(Int16(littleEndian: bytes.loadUnaligned(fromByteOffset: i + j * 2, as: Int16.self))) }
                return Float(sum) / Float(sampleCount * 32_768)
            }
        }
    }

    static func rejected() throws -> [(String, [Float])] {
        let tap = silence(2_900) + noise(98, gain: 0.65) + silence(1_098)
        let bump = (0..<4096).map { i in Float(exp(-Double(i) / 900) * sin(2 * .pi * 43 * Double(i) / 16_000)) }
        // Constant, harmonically rich motor noise can have both a strong pitch
        // and several overtones. Test different phases and a noisy air vent.
        func motor(_ hz: Double, _ hiss: Float) -> [Float] {
            var s = noise(12_800, gain: hiss)
            for i in s.indices {
                let a = 2 * Double.pi * hz * Double(i) / 16_000
                s[i] += 0.04 * Float(sin(a) + 0.45 * sin(2 * a) + 0.21 * sin(3 * a))
            }
            return s
        }
        let cues = names
        return [("silence", silence(8192)), ("tap", tap), ("bump", bump), ("rustle", noise(8192, gain: 0.07))]
            + [("motor", motor(117, 0)), ("vent", motor(218, 0.004)),
               ("motor with hiss", motor(117, 0.015)), ("vent with hiss", motor(218, 0.015))]
            + (try cues.map { ($0, try cue($0)) })
    }

    static func hearing(_ text: String, count: Int) -> ASRTranscription {
        ASRTranscription(rawText: text, normalizedText: text, durationMs: 1, confidence: 1, audioDurationSeconds: Double(count) / 16_000)
    }
}

final class AstraMic: Sendable {
    private let sink = Guarded<(@Sendable (AudioChunk) -> Void)?>(nil)
    var emit: (@Sendable (AudioChunk) -> Void)? { sink.withLock { $0 } }
    var start: VoiceSessionController.CaptureStart {
        { [self] receive in sink.withLock { $0 = receive }; return 0 }
    }
    func feed(_ samples: [Float]) { emit?(AudioChunk(samples: samples)) }
}

func astraEventually(_ predicate: () async -> Bool) async -> Bool {
    let limit = ContinuousClock.now.advanced(by: .seconds(3))
    while ContinuousClock.now < limit {
        if await predicate() { return true }
        try? await Task.sleep(for: .milliseconds(2))
    }
    return false
}

private final class SpeechRig: Sendable {
    let rt: SkyDriveRuntime
    let vc: VoiceSessionController
    let primary = StubProvider(turns: [.init(events: [], failure: .transport("offline"))])
    let backup = StubProvider(turns: [])
    let mic = AstraMic()
    let interruption = AstraMic()
    let text = Guarded("Открой Brave")
    let decodes = Guarded<[Int]>([])
    let outcomes = Guarded<[VoiceCommandOutcome]>([])
    let actions = Guarded(0)
    let active = Guarded<FrontApp?>(nil)
    let questions = Guarded(0)
    let ops = CountingHandler(ops: ["keys.press", "keys.type", "vol.change", "text.paste", "msg.send"])
    var requests: Int { primary.requests.count + backup.requests.count + primary.warmUps + backup.warmUps }
    var effects: Int { actions.withLock { $0 } + ops.count }

    init(score: @escaping @Sendable ([Float]) async throws -> Float = { $0.contains(where: { $0 != 0 }) ? 0.97 : 0 }) async {
        let app = AppEntry(bundleID: "com.brave.Browser", englishName: "Brave", localizedName: "Brave", aliases: ["Брейв", "Brave"],
                           appURL: URL(fileURLWithPath: "/fixture/Brave.app"), urlSchemes: [], hasScriptingDictionary: false)
        rt = SkyDriveRuntime(catalog: AppCatalog(entries: [app]), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                             snapshotEngine: MockSnapshotEngine(), library: CommandLibrary(commands: [], tables: .empty),
                             registry: OpRegistry(handlers: [ops]))
        rt.useModel(provider: FallbackProvider(primary: primary, secondary: backup), speed: .fast, observesAfterActions: true)
        rt.broker.onWaiting = { [questions] _ in questions.withLock { $0 += 1 } }
        let hand = await rt.engine.urlHand
        hand.interceptor = { [actions, active] call in
            actions.withLock { $0 += 1 }
            if case .openApp(let app) = call { active.withLock { $0 = FrontApp(pid: 12, bundleID: app.bundleID, name: app.displayName) } }
            return true
        }
        await rt.engine.setFrontAppResolver { [active] in active.withLock { $0 } }
        vc = VoiceSessionController(runtime: rt, vad: SileroVADDetector(cues: AstraPCM.profiles, score: score), bargeInput: interruption.start) { [decodes, text] pcm in
            decodes.withLock { $0.append(pcm.count) }
            return AstraPCM.hearing(text.withLock { $0 }, count: pcm.count)
        }
        await vc.setCallbacks(onFinal: { [outcomes] result in outcomes.withLock { $0.append(result) } })
    }
}

@Suite("Локальный голос, захват и шум", .serialized)
struct AstraAudioTests {
    /// Called by the serialized URLProtocol suite. A false acoustic start would
    /// reach a real provider implementation with a retry and fallback armed.
    static func rejectedInput(using provider: any ModelProvider) async throws {
        let rig = await SpeechRig()
        rig.rt.useModel(provider: provider, speed: .fast, observesAfterActions: true)
        await rig.rt.modelAgent?.warmUp()
        rig.text.withLock { $0 = "Расскажи про звёзды" }
        let epoch = await rig.rt.engine.stopEpoch
        let negatives = try AstraPCM.rejected()
        for (_, samples) in negatives {
            try await rig.vc.startListening(pushToTalk: true, using: rig.mic.start)
            rig.mic.feed(samples)
            await rig.vc.finishNow()
        }
        #expect(rig.decodes.withLock { $0.isEmpty })
        let stray = [".", "Д.", "О.", "O.", "Да.", "Эм.", "Ну, так."]
        for fragment in stray {
            rig.text.withLock { $0 = fragment }
            try await rig.vc.startListening(pushToTalk: true, using: rig.mic.start)
            rig.mic.feed(AstraPCM.voice(4_096))
            await rig.vc.finishNow()
        }
        #expect(rig.decodes.withLock { $0.count } == stray.count)
        let outcomes = rig.outcomes.withLock { $0 }
        #expect(outcomes.count == negatives.count + stray.count)
        #expect(outcomes.allSatisfy { $0.execution == nil && !$0.triggeredEarly && !$0.answeredConfirmation })
        #expect(await rig.rt.engine.stopEpoch == epoch)
        #expect(rig.effects == 0 && rig.questions.withLock { $0 } == 0)
        await rig.vc.stopListening()
    }

    @Test func acousticRejections() async throws {
        let rig = await SpeechRig()
        // Intentional startup gets its own count. No negative input may touch either transport afterwards.
        await rig.rt.modelAgent?.warmUp()
        #expect(rig.primary.warmUps == 1 && rig.requests == 1)
        let startup = rig.requests
        for (name, samples) in try AstraPCM.rejected() {
            for offset in [0, 243, 1703] {
                let pcm = AstraPCM.silence(offset) + samples + AstraPCM.silence(16_384)
                let outcomes = try await rig.vc.replayAudioStream(samples16k: pcm)
                let count = outcomes.count
                #expect(count == 0, "\(name) offset=\(offset)")
            }
        }
        #expect(rig.decodes.withLock { $0.isEmpty })
        #expect(rig.requests == startup && rig.effects == 0 && rig.questions.withLock { $0 } == 0)
    }

    @Test func bundledCuesAtFrameBoundariesAndWithReflections() async throws {
        let rig = await SpeechRig()
        #expect((1...1_600).contains(AstraPCM.profiles.count))
        // A reflection at 14 ms and a quieter one at 36 ms. No output device,
        // microphone or actual conversation is involved in the replay.
        for name in AstraPCM.names {
            let cue = try AstraPCM.cue(name)
            var reflected = cue + AstraPCM.silence(650)
            for i in cue.indices {
                reflected[i + 220] += 0.36 * cue[i]
                reflected[i + 574] += 0.18 * cue[i]
            }
            for sound in [cue, reflected] {
                for phase in stride(from: 0, to: 512, by: 16) {
                    let pcm = AstraPCM.silence(phase) + sound + AstraPCM.silence(15_360)
                    let outcomes = try await rig.vc.replayAudioStream(samples16k: pcm)
                    let n = outcomes.count
                    #expect(n == 0, "\(name) phase=\(phase)")
                }
            }
        }
        #expect(rig.decodes.withLock { $0.isEmpty })
        #expect(rig.effects == 0 && rig.requests == 0 && rig.questions.withLock { $0 } == 0)
    }

    @Test func missingOrInvalidCueFilesCannotDisableSpeech() throws {
        let noCues = SpeechEvidence.Cues([AstraPCM.sounds.appendingPathComponent("absent.wav"),
                                          AstraPCM.sounds.appendingPathComponent("earshot-spec.json")])
        #expect(noCues.count == 0)
        var evidence = SpeechEvidence(cues: noCues)
        let noise = evidence.accepts(AstraPCM.noise(4096, gain: 0.05), weak: false)
        let voice = evidence.accepts(AstraPCM.voice(4096), weak: false)
        #expect(!noise && voice)
    }

    @Test func quietShortAndPaused() async throws {
        let rig = await SpeechRig()
        for hz in [96.0, 145, 235, 310] {
            for gain: Float in [0.00042, 0.002, 0.06] {
                rig.active.withLock { $0 = nil }
                let short = AstraPCM.voice(2_560, gain: gain, hz: hz)
                let pcm = AstraPCM.noise(830, gain: gain / 10) + short + AstraPCM.silence(2_560) + short + AstraPCM.silence(14_336)
                let result = try await rig.vc.replayAudioStream(samples16k: pcm)
                #expect(result.count == 1 && result.first?.execution?.trace.status == .succeeded, "\(hz) / \(gain)")
            }
        }
        #expect(rig.effects == 12 && rig.requests == 0 && rig.questions.withLock { $0 } == 0)
    }

    @Test func acousticIdleThenQuietCommand() async throws {
        let rig = await SpeechRig()
        let idle = AstraPCM.silence(16_000 * 120)
        let final = try await rig.vc.replayAudioStream(samples16k: idle + AstraPCM.voice(gain: 0.04) + AstraPCM.silence(14_336))
        #expect(final.count == 1 && rig.effects == 1)
        #expect(rig.decodes.withLock { ($0.max() ?? 0) < 40_000 })
        #expect(rig.requests == 0)
    }

    @Test func rejectStraysOnEveryFinalPath() async throws {
        let rig = await SpeechRig()
        let pcm = AstraPCM.voice(gain: 0.05) + AstraPCM.silence(15_360)
        for text in [".", "Д.", "О.", "O.", "Д. Эм.", "Ну, так.", "Угу", "Да.", "Да. Да. Да. Да. Да.", "Yeah, yeah.", "No key.", "Э-э-э"] {
            rig.text.withLock { $0 = text }
            let out = try await rig.vc.replayAudioStream(samples16k: pcm)
            #expect(out.count == 1 && out.first?.execution == nil, "\(text)")
        }
        let timing = SkyDriveRuntime.VoiceTiming(vadPauseMs: 300, asrMs: 1)
        for phrase in ["Д.", "O.", "Да.", "эм"] {
            let run = await rig.rt.run(command: phrase, voice: timing)
            #expect(run.trace.status == .cancelled && run.trace.modelCalls == 0, "\(phrase)")
        }
        #expect(rig.requests == 0 && rig.effects == 0 && rig.questions.withLock { $0 } == 0)
    }

    @Test func consentBelongsToCapture() async throws {
        let rig = await SpeechRig()
        rig.text.withLock { $0 = "Да." }
        let first = Task { await rig.rt.broker.confirm(ConfirmationRequest(action: "A")) }
        try #require(await astraEventually { rig.rt.broker.pending != nil })
        try await rig.vc.startListening(using: rig.mic.start)
        rig.rt.broker.cancel()
        #expect(await first.value == false)
        let second = Task { await rig.rt.broker.confirm(ConfirmationRequest(action: "B")) }
        try #require(await astraEventually { rig.rt.broker.pending != nil })
        rig.mic.feed(AstraPCM.voice(gain: 0.04) + AstraPCM.silence(16_000))
        try #require(await astraEventually { !rig.outcomes.withLock { $0.isEmpty } })
        #expect(rig.rt.broker.pending?.action == "B")
        rig.rt.broker.cancel()
        #expect(await second.value == false)
        #expect(rig.requests == 0 && rig.effects == 0)
        await rig.vc.stopListening()
    }
}

extension AstraAudioTests {
    @Test func heldReleaseDrainsAndRestarts() async throws {
        let rig = await SpeechRig()
        for _ in 0..<32 {
            try await rig.vc.startListening(pushToTalk: true, using: rig.mic.start)
            let old = try #require(rig.mic.emit)
            old(AudioChunk(samples: AstraPCM.silence(4_096)))
            await rig.vc.stopListening()
            #expect(await rig.vc.bufferedSamples == 0)
            old(AudioChunk(samples: AstraPCM.voice(gain: 0.03)))
        }
        try await rig.vc.startListening(pushToTalk: true, using: rig.mic.start)
        rig.mic.feed(AstraPCM.voice(2_560)) // release inside the first 256 ms block
        await rig.vc.finishNow()
        #expect(rig.effects == 1 && rig.requests == 0)
        #expect(rig.decodes.withLock { $0 } == [2_560])
        #expect(await rig.vc.bufferedSamples == 0)
        #expect(rig.outcomes.withLock { $0.first?.vadPauseMs } == 0)
        for (name, samples) in try AstraPCM.rejected() {
            try await rig.vc.startListening(pushToTalk: true, using: rig.mic.start)
            rig.mic.feed(samples)
            await rig.vc.finishNow()
            #expect(rig.effects == 1 && rig.requests == 0, "\(name)")
        }
        await rig.vc.stopListening()
    }

    @Test func onlyClearMatchingAnswers() async throws {
        let rig = await SpeechRig()
        let pcm = AstraPCM.voice() + AstraPCM.silence(16_384)
        for answer in ["да", "нет"] {
            let task = Task { await rig.rt.broker.confirm(ConfirmationRequest(action: "проверка")) }
            try #require(await astraEventually { rig.rt.broker.pending != nil })
            for phrase in ["Д.", "О.", "эм", "Yeah.", answer] {
                let count = rig.outcomes.withLock { $0.count }
                rig.text.withLock { $0 = phrase }
                try await rig.vc.startListening(using: rig.mic.start)
                rig.mic.feed(pcm)
                try #require(await astraEventually { rig.outcomes.withLock { $0.count } > count })
                if phrase != answer { #expect(rig.rt.broker.pending != nil) }
            }
            #expect(await task.value == (answer == "да"))
        }
        #expect(rig.requests == 0 && rig.effects == 0 && rig.questions.withLock { $0 } == 2)
        await rig.vc.stopListening()
    }

    @Test func weakQuietEvidenceAndShortImpulse() async throws {
        let rig = await SpeechRig(score: { _ in 0.51 })
        let short = AstraPCM.voice(1_024) + AstraPCM.silence(15_360)
        let positive = AstraPCM.voice(3_072, gain: 0.0003) + AstraPCM.silence(14_336)
        let result = try await rig.vc.replayAudioStream(samples16k: short + positive)
        #expect(result.count == 1 && result.first?.execution?.trace.status == .succeeded)
        #expect(rig.effects == 1 && rig.requests == 0)
    }

    @Test func weakShortWordWithOneUnvoicedFrame() async throws {
        let rig = await SpeechRig(score: { _ in 0.51 })
        // Two short vowels separated by a consonant. Only three pitched
        // frames are available, including when they straddle a Silero block.
        let voiced = AstraPCM.voice(1_536, gain: 0.00042)
        let consonant = AstraPCM.noise(512, gain: 0.00014)
        let word = Array(voiced.prefix(512)) + consonant + Array(voiced.suffix(1_024))
        for offset in [0, 2_560, 3_072, 3_584] {
            rig.active.withLock { $0 = nil }
            let phrase = AstraPCM.silence(offset) + word + AstraPCM.silence(16_384)
            let result = try await rig.vc.replayAudioStream(samples16k: phrase)
            #expect(result.count == 1 && result.first?.execution?.trace.status == .succeeded, "offset=\(offset)")
        }
        #expect(rig.effects == 4 && rig.requests == 0 && rig.questions.withLock { $0 } == 0)
        // A displaced impact or an unrelated pitch does not complete a pair.
        for (lead, gap) in [(AstraPCM.silence(512), 512), (AstraPCM.voice(512, hz: 218), 512), (Array(voiced.prefix(512)), 1_024)] {
            var evidence = SpeechEvidence(cues: AstraPCM.profiles)
            let candidate = lead + AstraPCM.silence(gap) + Array(voiced.suffix(1_024))
            let accepted = evidence.accepts(candidate, weak: true)
            #expect(!accepted)
        }
    }

    @Test func steadyBackgroundDoesNotHoldTheEndpointOpen() async throws {
        let rig = await SpeechRig { pcm in
            let power = pcm.reduce(Float.zero) { $0 + $1 * $1 } / Float(pcm.count)
            return power > 0.000_000_16 ? 0.75 : 0.08
        }
        let floor = AstraPCM.noise(4_096, gain: 0.00054)
        let samples = Array(repeating: floor, count: 16).flatMap { $0 }
            + AstraPCM.voice(4_096, gain: 0.00072) + Array(repeating: floor, count: 5).flatMap { $0 }
        let result = try await rig.vc.replayAudioStream(samples16k: samples)
        #expect(result.count == 1 && rig.effects == 1 && rig.requests == 0)
        let first = try #require(result.first)
        #expect((450...482).contains(first.vadPauseMs))
    }

    @Test func staleInferenceCannotRearm() async throws {
        let pending = Guarded<CheckedContinuation<Float, Never>?>(nil)
        let rig = await SpeechRig { _ in await withCheckedContinuation { c in pending.withLock { $0 = c } } }
        try await rig.vc.startListening(using: rig.mic.start)
        rig.mic.feed(AstraPCM.voice(4_096))
        try #require(await astraEventually { pending.withLock { $0 != nil } })
        await rig.vc.stopListening()
        try await rig.vc.startListening(pushToTalk: true, using: rig.mic.start)
        let continuation = pending.withLock { value in defer { value = nil }; return value }
        continuation?.resume(returning: 1)
        rig.mic.feed(AstraPCM.silence(512))
        await rig.vc.finishNow()
        #expect(rig.decodes.withLock { $0.isEmpty } && rig.requests == 0 && rig.effects == 0)
        #expect(await rig.vc.bufferedSamples == 0)
        await rig.vc.stopListening()
    }

    @Test func bargeNoiseAndStop() async throws {
        let rig = await SpeechRig()
        let delayed = StubProvider(turns: [.init(events: [.replyDelta("Готово"), .finished(.endTurn, ModelUsage())],
                                                 delaysMs: [2_000, 0])])
        rig.rt.useModel(provider: delayed, speed: .fast, observesAfterActions: true)
        rig.text.withLock { $0 = "Объясни устройство турбины" }
        let epoch = await rig.rt.engine.stopEpoch
        let spoken = AstraPCM.voice() + AstraPCM.silence(16_384)
        try await rig.vc.startListening(using: rig.mic.start)
        rig.mic.feed(spoken)
        try #require(await astraEventually { delayed.requests.count == 1 && rig.interruption.emit != nil })
        rig.text.withLock { $0 = "Нет лучше открой Brave" }
        for (_, samples) in try AstraPCM.rejected() { rig.interruption.feed(samples + AstraPCM.silence(12_288)) }
        rig.text.withLock { $0 = "стоп" }
        rig.interruption.feed(spoken)
        try #require(await astraEventually { !rig.outcomes.withLock { $0.isEmpty } })
        #expect(await rig.rt.engine.stopEpoch == epoch + 1)
        #expect(rig.outcomes.withLock { $0.last?.execution?.trace.status } == .cancelled)
        #expect(delayed.requests.count == 1 && rig.decodes.withLock { $0.count } == 2)
        #expect(rig.effects == 0 && rig.questions.withLock { $0 } == 0)
        await rig.vc.stopListening()
    }
}
