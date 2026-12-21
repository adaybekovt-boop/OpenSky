import Foundation
import SkyDriveCore

/// A portable end-to-end check for the personal assistant. It never takes over a real
/// application, microphone or account. All effects are recorded in a temporary sandbox.
enum AgentCheck {
    private final class Hands: OperationHandler, ConfirmationProvider {
        let ops = ["vol.set","vol.change","bright.set","timer.start","win.action","reminders.add","calendar.new_event","schedule.read","say","screen.ocr"]
        let log = Guarded<[String]>([])
        func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }
        func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
            let value = ["scene", "value", "seconds", "delta", "action", "hour"].lazy.compactMap { op[$0] }.first ?? ""
            log.withLock { $0.append(op.name + " " + value) }
            return HandActionResult(tier: .urlAndWorkspace, summary: op.name, reply: op["text"])
        }
        func confirm(_ request: ConfirmationRequest) async -> Bool {
            // Only this fixed training prompt can succeed. A system action is never approved.
            guard request.selectable, request.action.hasPrefix("Запомнить") || request.action.hasPrefix("Заменить"),
                  (2...3).contains(request.items.count) else { return false }
            log.withLock { $0.append("review") }
            return true
        }
    }

    private static let cases: [(String, [String])] = [
        ("Когда я говорю фокус, открой заметки, сделай звук потише и поставь таймер на двадцать пять минут", ["review"]),
        ("Фокус", ["Notes","vol.change -10","timer.start 1500"]),
        ("Фокус на сорок минут", ["Notes","vol.change -10","timer.start 2400"]),
        ("Давай фокус без таймера", ["Notes","vol.change -10"]),
        ("Покажи мои сценарии", ["say "]),
        ("Не включай фокус", ["say "]),
        ("Открой Сафари слева, а заметки справа", ["Safari","win.action left","Notes","win.action right"]),
        ("Сделай немного тише", ["vol.change -5"]),
        ("Ещё чуть-чуть", ["vol.change -5"]),
        ("Напомни мне завтра утром забрать посылку", ["say "]),
        ("В девять", ["reminders.add 9"]),
        ("Какие у меня встречи завтра", ["schedule.read "]),
        ("Назначь встречу с Анной завтра в три дня на полчаса", ["calendar.new_event 15"]),
        ("Открой заметки и поставь таймер на полчаса", ["Notes","timer.start 1800"]),
        ("Фокус", ["Notes","vol.change -10","timer.start 1500"]),
        ("Поменяй в сценарии фокус таймер на полчаса", ["review"]),
        ("Фокус", ["Notes","vol.change -10","timer.start 1800"]),
        ("Скай, научись новой команде", ["say "]),
        ("Пусть будет чтение", ["say "]),
        ("Открой заметки и сделай звук потише", ["review"]),
        ("Чтение", ["Notes","vol.change -10"]),
        ("Открой Сафари", ["Safari"]),
        ("Сделай немного тише", ["vol.change -5"]),
        ("Запомни последние две команды как учёба", ["review"]),
        ("Учёба", ["Safari","vol.change -5"])
    ]

    // In the vision suite the handler records the target only. No window, API
    // credential, microphone or macOS permission is touched.
    private static let visionCases: [(String, [String])] = [
        ("Что под курсором", ["screen.ocr pointer"]),
        ("Скай, прочитай что под мышкой", ["screen.ocr pointer"]),
        ("Скажи, что сейчас на экране", ["screen.ocr current"]),
        ("Что было на экране до этого", ["screen.ocr previous"]),
        ("Покажи что изменилось на экране", ["screen.ocr changes"]),
        ("А что поменялось в этом окне", ["screen.ocr changes"]),
        ("Объясни ошибку на экране", ["screen.ocr current"]),
        ("Переведи текст под курсором", ["screen.ocr pointer"]),
        ("Прочитай текст с экрана", ["screen.ocr current"]),
        ("Что тут написано", ["screen.ocr current"]),
        ("Какая кнопка под курсором", ["screen.ocr pointer"]),
        ("Что ты видишь на экране", ["screen.ocr current"])
    ]

    static func run(_ args: [String]) async throws -> Bool {
        let vision = args.contains("--vision")
        let cases = vision ? visionCases : Self.cases
        let audio = args.contains("--audio")
        let rates = args.contains("--rates") ? [145, 178, 222] : [178]
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-check-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let catalog = AppCatalog(entries: [("Notes","Заметки"),("Safari","Сафари")].map { name, ru in
            AppEntry(bundleID: "fixture." + name, englishName: name, localizedName: ru, aliases: [ru],
                     appURL: root.appendingPathComponent(name + ".app"), urlSchemes: [], hasScriptingDictionary: false)
        })
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        var matches = 0
        var latencies = [Double]()
        let pauses = args.contains("--pauses")
        let noisy = args.contains("--noise")
        for rate in rates {
            let hands = Hands()
            let store = RoutineStore(root: root.appendingPathComponent("routines-\(rate)"))
            let rt = SkyDriveRuntime(catalog: catalog, store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                                     library: library, registry: OpRegistry(handlers: [hands]), routineStore: store)
            rt.router.policy.simpleOnly = true
            // A launch changes the fixture's active application. The verifier
            // must see this state, including when the host screen is locked.
            let active = Guarded<FrontApp?>(nil)
            await rt.engine.setFrontAppResolver { active.withLock { $0 } }
            let hand = await rt.engine.urlHand
            hand.interceptor = { event in
                if case .openApp(let app) = event {
                    active.withLock { $0 = FrontApp(pid: .max, bundleID: app.bundleID, name: app.displayName) }
                    hands.log.withLock { $0.append(app.englishName) }
                } else { hands.log.withLock { $0.append("unexpected") } }
                return true
            }
            await rt.engine.configure(confirmation: .some(hands))
            var controller: VoiceSessionController?
            if audio {
                guard VoiceModels.isInstalled, GigaAMASR.isInstalled else { print("Нужны локальные голосовые модели"); return false }
                let voice = VoiceSessionController(runtime: rt, config: VoiceSessionConfig(allowEarlyStart: false))
                _ = try await voice.prepareAll(warmMic: false)
                controller = voice
            }
            for (i, item) in cases.enumerated() {
                let (example, expected) = item
                let text: String
                if let controller {
                    let parts = pauses ? example.components(separatedBy: ", ") : [example]
                    var samples = [Float]()
                    for (j, part) in parts.enumerated() {
                        if j > 0 { samples += Array(repeating: Float.zero, count: 16 * 620) }
                        samples += try SpeechFixtureSynthesizer.synthesize16k(part, cacheDir: root, rateWPM: rate)
                    }
                    // Repeatable 20 dB signal-to-noise test. Only generated audio is used.
                    if noisy {
                        let rms = sqrt(samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(max(1, samples.count)))
                        var seed: UInt64 = UInt64(1 + i)
                        for j in samples.indices {
                            seed = seed &* 6364136223846793005 &+ 1
                            let value = Float(seed >> 40) / 8388608 - 1
                            samples[j] += rms * sqrt(Float(3)) * value / 10
                        }
                    }
                    let heard = try await controller.replayAudioStream(samples16k: samples + Array(repeating: 0, count: 28_000),
                                                                     executeAction: false, adaptiveEndpoint: true)
                    guard heard.count == 1, let result = heard.first, !result.finalTranscript.isEmpty else {
                        print("MISS \(rate) #\(i + 1) fragments=\(heard.count)")
                        continue
                    }
                    latencies.append(result.vadPauseMs + result.asrDurationMs)
                    text = result.finalTranscript
                } else { text = example }
                // Each check starts outside the requested app, so even a
                // repeated command must exercise its launch, not a no-op.
                active.withLock { $0 = FrontApp(pid: .max, bundleID: "fixture.Desktop", name: "Desktop") }
                hands.log.withLock { $0.removeAll() }
                let result = await rt.run(command: text)
                let actual = hands.log.withLock { $0 }
                let ok = actual == expected && result.trace.modelCalls == 0 &&
                    result.trace.status == .succeeded &&
                    (vision || i != 0 || store.load().first?.phrase == "фокус")
                if ok { matches += 1 }
                else { print("MISS \(rate) #\(i + 1) \(text) → \(actual) \(result.trace.status)") }
            }
        }
        if !latencies.isEmpty {
            latencies.sort()
            print("Voice endpoint + recognition median=\(Int(latencies[latencies.count / 2]))ms p95=\(Int(latencies[(latencies.count - 1) * 95 / 100]))ms pauses=\(pauses) noise=\(noisy)")
        }
        let total = rates.count * cases.count
        print("AgentCheck \(matches)/\(total) input=\(audio ? "Milena" : "text") microphone=off model=off hands=intercepted")
        return matches == total
    }
}
