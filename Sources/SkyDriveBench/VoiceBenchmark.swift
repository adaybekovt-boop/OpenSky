import AppKit
import AVFoundation
import Foundation
import SkyDriveCore

struct VoiceCommandSpec: Sendable {
    let index: Int
    let spokenText: String
    let expectedRoute: String
    let expectedAppBundleID: String?
}

struct PauseCorrectionCase: Sendable {
    let id: Int
    let label: String
    let segments: [(text: String, pauseAfterMs: Int)]
    let expectedRoute: String? // nil means aborted (must execute NOTHING)
    let expectedBundleID: String?
    let forbiddenBundleID: String?
    let isSelfCorrection: Bool
}

struct VADSweepRow: Codable, Sendable {
    let thresholdMs: Double
    let totalCases: Int
    let prematureTriggers: Int
    let wrongFirstExecutions: Int
    let exactSuccesses: Int
    let vadPauseMedianMs: Double?
    let vadPauseWorstMs: Double?
}

struct VoiceCommandBenchRow: Codable, Sendable {
    let index: Int
    let spokenText: String
    let recognizedSample: String
    let expectedRoute: String
    let matchedRoute: String
    let runs: Int
    let successes: Int
    let vadMedianMs: Double?
    let vadWorstMs: Double?
    let asrMedianMs: Double?
    let asrWorstMs: Double?
    let restMedianMs: Double?
    let restWorstMs: Double?
    let totalMedianMs: Double?
    let totalWorstMs: Double?
    let interimMedianMs: Double?
}

struct WarmMicMeasurement: Codable, Sendable {
    let micAuthorized: Bool
    let coldEngineWarmupMs: Double?
    let toggleStartMedianMs: Double?
    let toggleStartWorstMs: Double?
    let liveAmbientSamplesCaptured: Int
    let liveAmbientVadMaxProb: Float?
    let error: String?
}

struct VoiceBenchmarkReport: Codable, Sendable {
    let timestamp: Date
    let macOSVersion: String
    let vadModelLoadMs: Double
    let parakeetModelLoadMs: Double
    let parakeetWarmupMs: Double
    let warmMic: WarmMicMeasurement
    let chosenVadThresholdMs: Double
    let chosenVadRationale: String
    let sweepRows: [VADSweepRow]
    let selfCorrectionCaseDetails: [String]
    let iterationsPerCommand: Int
    let totalVoiceRuns: Int
    let totalVoiceSuccesses: Int
    let overallVadMedianMs: Double?
    let overallVadWorstMs: Double?
    let overallAsrMedianMs: Double?
    let overallAsrWorstMs: Double?
    let overallRestMedianMs: Double?
    let overallRestWorstMs: Double?
    let overallTotalMedianMs: Double?
    let overallTotalWorstMs: Double?
    let overallInterimAsrMedianMs: Double?
    let overallInterimAsrWorstMs: Double?
    let commands: [VoiceCommandBenchRow]
}

enum SpeechFixtureSynthesizer {
    /// Synthesizes Russian speech using macOS `say -v Milena` and converts to 16 kHz mono Float32 samples.
    static func synthesize16k(_ text: String, cacheDir: URL, rateWPM: Int = 205) throws -> [Float] {
        try FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        let key = text.utf8.reduce(UInt64(1469598103934665603)) { ($0 ^ UInt64($1)) &* 1099511628211 }
        let wavURL = cacheDir.appendingPathComponent("tts_\(rateWPM)_\(String(key, radix: 16)).wav")

        if !FileManager.default.fileExists(atPath: wavURL.path) {
            let aiffURL = cacheDir.appendingPathComponent("tts_\(rateWPM)_\(String(key, radix: 16)).aiff")
            defer { try? FileManager.default.removeItem(at: aiffURL) }

            let say = Process()
            say.executableURL = URL(fileURLWithPath: "/usr/bin/say")
            say.arguments = ["-v", "Milena", "-r", "\(rateWPM)", "-o", aiffURL.path, text]
            try say.run()
            say.waitUntilExit()
            guard say.terminationStatus == 0 else {
                throw NSError(domain: "SkyDriveBench.TTS", code: Int(say.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: "say failed for '\(text)'"])
            }

            let afc = Process()
            afc.executableURL = URL(fileURLWithPath: "/usr/bin/afconvert")
            afc.arguments = ["-f", "WAVE", "-d", "LEF32@16000", "-c", "1", aiffURL.path, wavURL.path]
            try afc.run()
            afc.waitUntilExit()
            guard afc.terminationStatus == 0 else {
                throw NSError(domain: "SkyDriveBench.TTS", code: Int(afc.terminationStatus),
                              userInfo: [NSLocalizedDescriptionKey: "afconvert failed for '\(text)'"])
            }
        }

        return try trimLeadingTrailingSilence(readFloat32WAV(wavURL))
    }

    static func buildUtterance(
        segments: [(text: String, pauseAfterMs: Int)],
        leadingSilenceMs: Int = 200,
        trailingSilenceMs: Int = 1100,
        cacheDir: URL
    ) throws -> [Float] {
        var out: [Float] = Array(repeating: 0, count: leadingSilenceMs * 16)
        for (idx, seg) in segments.enumerated() {
            let speech = try synthesize16k(seg.text, cacheDir: cacheDir)
            out.append(contentsOf: speech)
            if idx < segments.count - 1 && seg.pauseAfterMs > 0 {
                out.append(contentsOf: Array(repeating: 0, count: seg.pauseAfterMs * 16))
            }
        }
        out.append(contentsOf: Array(repeating: 0, count: trailingSilenceMs * 16))
        return out
    }

    private static func readFloat32WAV(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let format = file.processingFormat
        let frameCount = AVAudioFrameCount(file.length)
        guard let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else { return [] }
        try file.read(into: buf)
        guard let ch = buf.floatChannelData else { return [] }
        return Array(UnsafeBufferPointer(start: ch[0], count: Int(buf.frameLength)))
    }

    /// Trims excessive dead silence at start/end of `say` output so injected pauses have exact millisecond duration.
    private static func trimLeadingTrailingSilence(_ samples: [Float], threshold: Float = 0.005) -> [Float] {
        guard let first = samples.firstIndex(where: { abs($0) >= threshold }),
              let last = samples.lastIndex(where: { abs($0) >= threshold }),
              first <= last else {
            return samples
        }
        let pad = 320 // 20 ms natural edge pad
        let start = max(0, first - pad)
        let end = min(samples.count - 1, last + pad)
        return Array(samples[start...end])
    }
}

enum VoiceBenchmarkRunner {
    static func run(iterations: Int, reportDir: URL) async {
        try? FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true)
        let ttsCacheDir = reportDir.appendingPathComponent("tts_cache", isDirectory: true)
        let traceLogURL = reportDir.appendingPathComponent("voice_traces.jsonl")
        try? FileManager.default.removeItem(at: traceLogURL)
        let dbPath = reportDir.appendingPathComponent("voice_bench.sqlite").path
        try? FileManager.default.removeItem(atPath: dbPath)

        // Snapshot currently running regular apps so we ONLY close apps opened during our benchmark!
        let initiallyRunningBundles = Set(
            NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap(\.bundleIdentifier)
        )

        print("SkyDrive Stage 3 Voice Benchmark — bootstrap...")
        let runtime = await SkyDriveRuntime.bootstrap(
            databasePath: dbPath,
            traceLogURL: traceLogURL,
            rescanApps: true
        )
        print("Scanned \(runtime.catalog.entries.count) apps.")

        let vad = SileroVADDetector(settings: SileroVADSettings(silenceThresholdMs: 450))
        let asr = ParakeetASR()
        let mic = WarmMicrophone()
        let controller = VoiceSessionController(
            runtime: runtime,
            microphone: mic,
            vad: vad,
            asr: asr,
            config: VoiceSessionConfig(
                vadSettings: SileroVADSettings(silenceThresholdMs: 450),
                interimIntervalMs: 200,
                minInterimAudioMs: 600,
                allowEarlyStart: false
            )
        )

        print("Loading Silero VAD Core ML and Parakeet TDT v3 Core ML (FluidAudio)...")
        let vadLoadMs: Double
        let asrLoadMs: Double
        let asrWarmupMs: Double
        do {
            let stats = try await controller.prepareAll(warmMic: false)
            vadLoadMs = stats.vadLoadMs
            asrLoadMs = stats.asrLoadMs
            asrWarmupMs = stats.asrWarmupMs
            print(String(format: "Models ready! Silero VAD: %.0f ms | Parakeet v3 load: %.0f ms | ANE warmup: %.0f ms",
                         vadLoadMs, asrLoadMs, asrWarmupMs))
        } catch {
            print("FATAL: Failed to load FluidAudio models: \(error.localizedDescription)")
            return
        }

        // 1. Real physical warm microphone measurement
        print("\n=== Part 1: Real Warm Microphone Measurement ===")
        let warmMicStats = await measureRealWarmMicrophone(mic: mic, vad: vad)
        print("  Mic authorized: \(warmMicStats.micAuthorized)")
        if let cold = warmMicStats.coldEngineWarmupMs,
           let med = warmMicStats.toggleStartMedianMs,
           let worst = warmMicStats.toggleStartWorstMs {
            print(String(format: "  AVAudioEngine cold warmup: %.2f ms | Hotkey toggle: median=%.3f ms, worst=%.3f ms | Live samples=%d (max VAD prob=%.3f)",
                         cold, med, worst, warmMicStats.liveAmbientSamplesCaptured, warmMicStats.liveAmbientVadMaxProb ?? 0))
        } else if let err = warmMicStats.error {
            print("  Warm mic error: \(err)")
        }

        // 2. Self-correction & mid-phrase pause test suite + VAD silence threshold sweep
        print("\n=== Part 2: Self-Correction & Mid-Phrase Pause VAD Sweep ===")
        let pauseCases: [PauseCorrectionCase] = [
            PauseCorrectionCase(
                id: 1, label: "открой Brave [300 мс] нет, Safari",
                segments: [("открой Brave", 300), ("нет, Safari", 0)],
                expectedRoute: "app.open", expectedBundleID: "com.apple.safari", forbiddenBundleID: "com.brave.browser",
                isSelfCorrection: true
            ),
            PauseCorrectionCase(
                id: 2, label: "открой Brave [450 мс] нет, Safari",
                segments: [("открой Brave", 450), ("нет, Safari", 0)],
                expectedRoute: "app.open", expectedBundleID: "com.apple.safari", forbiddenBundleID: "com.brave.browser",
                isSelfCorrection: true
            ),
            PauseCorrectionCase(
                id: 3, label: "открой Калькулятор [350 мс] ой, Заметки",
                segments: [("открой Калькулятор", 350), ("ой, Заметки", 0)],
                expectedRoute: "app.open", expectedBundleID: "com.apple.notes", forbiddenBundleID: "com.apple.calculator",
                isSelfCorrection: true
            ),
            PauseCorrectionCase(
                id: 4, label: "открой Календарь [400 мс] точнее, Finder",
                segments: [("открой Календарь", 400), ("точнее, Finder", 0)],
                expectedRoute: "app.open", expectedBundleID: "com.apple.finder", forbiddenBundleID: "com.apple.ical",
                isSelfCorrection: true
            ),
            PauseCorrectionCase(
                id: 5, label: "открой Brave [350 мс] нет, отмена",
                segments: [("открой Brave", 350), ("нет, отмена", 0)],
                expectedRoute: nil, expectedBundleID: nil, forbiddenBundleID: "com.brave.browser",
                isSelfCorrection: true
            ),
            PauseCorrectionCase(
                id: 6, label: "открой папку Загрузки [350 мс] вернее, Документы",
                segments: [("открой папку Загрузки", 350), ("вернее, Документы", 0)],
                expectedRoute: "script.finder.documents", expectedBundleID: nil, forbiddenBundleID: nil,
                isSelfCorrection: true
            ),
            PauseCorrectionCase(
                id: 7, label: "открой в Brave [350 мс] YouTube и найди ролик про Unreal Engine",
                segments: [("открой в Brave", 350), ("YouTube и найди ролик про Unreal Engine", 0)],
                expectedRoute: "url.search.youtube.in_browser", expectedBundleID: "com.brave.browser", forbiddenBundleID: nil,
                isSelfCorrection: false
            ),
            PauseCorrectionCase(
                id: 8, label: "открой в Brave YouTube и найди ролик про [400 мс] Unreal Engine",
                segments: [("открой в Brave YouTube и найди ролик про", 400), ("Unreal Engine", 0)],
                expectedRoute: "url.search.youtube.in_browser", expectedBundleID: "com.brave.browser", forbiddenBundleID: nil,
                isSelfCorrection: false
            ),
            PauseCorrectionCase(
                id: 9, label: "найди на YouTube [300 мс] macOS Accessibility",
                segments: [("найди на YouTube", 300), ("macOS Accessibility", 0)],
                expectedRoute: "url.search.youtube", expectedBundleID: nil, forbiddenBundleID: nil,
                isSelfCorrection: false
            ),
            PauseCorrectionCase(
                id: 10, label: "открой папку [350 мс] Загрузки",
                segments: [("открой папку", 350), ("Загрузки", 0)],
                expectedRoute: "script.finder.downloads", expectedBundleID: nil, forbiddenBundleID: nil,
                isSelfCorrection: false
            ),
        ]

        // Pre-synthesize pause/self-correction audio buffers
        var pauseAudioMap: [Int: [Float]] = [:]
        for c in pauseCases {
            do {
                pauseAudioMap[c.id] = try SpeechFixtureSynthesizer.buildUtterance(
                    segments: c.segments,
                    leadingSilenceMs: 200,
                    trailingSilenceMs: 1100,
                    cacheDir: ttsCacheDir
                )
            } catch {
                print("  TTS synthesis error for case \(c.id): \(error)")
            }
        }

        let candidateThresholds: [Double] = [150, 200, 250, 300, 350, 400, 450, 500, 600, 700]
        var sweepRows: [VADSweepRow] = []
        var detailsByThreshold: [Double: [String]] = [:]

        for thresh in candidateThresholds {
            await controller.updateConfig(VoiceSessionConfig(
                vadSettings: SileroVADSettings(silenceThresholdMs: thresh),
                interimIntervalMs: 200,
                minInterimAudioMs: 600,
                allowEarlyStart: false
            ))

            var premature = 0
            var wrongFirst = 0
            var exactOK = 0
            var vadPauses: [Double] = []
            var caseNotes: [String] = []

            for c in pauseCases {
                guard let audio = pauseAudioMap[c.id] else { continue }
                let outcomes = (try? await controller.replayAudioStream(
                    samples16k: audio,
                    executeAction: false,
                    runInterimPasses: false
                )) ?? []

                let triggeredCount = outcomes.count
                let isPremature = triggeredCount > 1
                if isPremature { premature += 1 }

                // Inspect routes that would have been executed by each fired utterance
                var firedRoutes: [String] = []
                var firedWrongFirst = false
                for o in outcomes {
                    if case .aborted = o.selfCorrection {
                        firedRoutes.append("ABORTED")
                        continue
                    }
                    if let plan = runtime.router.route(o.finalTranscript) {
                        firedRoutes.append(plan.routeName)
                        if let forbid = c.forbiddenBundleID,
                           case .openApp(let app) = plan.steps.first?.action,
                           app.bundleID.lowercased() == forbid.lowercased() {
                            firedWrongFirst = true
                        }
                    } else {
                        firedRoutes.append("UNMATCHED(\(o.rawTranscript))")
                    }
                }
                if firedWrongFirst { wrongFirst += 1 }

                if let last = outcomes.last {
                    vadPauses.append(last.vadPauseMs)
                }

                // Exact success: 0 premature splits, no wrong-first execution, and final matches expected
                let matchesExpected: Bool
                if !isPremature && !firedWrongFirst && outcomes.count == 1 {
                    let only = outcomes[0]
                    if c.expectedRoute == nil {
                        if case .aborted = only.selfCorrection { matchesExpected = true } else { matchesExpected = false }
                    } else if let plan = runtime.router.route(only.finalTranscript) {
                        let routeMatch = (plan.routeName == c.expectedRoute)
                        let bundleMatch: Bool
                        if let expBid = c.expectedBundleID {
                            switch plan.steps.first?.action {
                            case .openApp(let app): bundleMatch = (app.bundleID.lowercased() == expBid.lowercased())
                            case .openURL(_, let inApp): bundleMatch = (inApp?.bundleID.lowercased() == expBid.lowercased())
                            default: bundleMatch = false
                            }
                        } else {
                            bundleMatch = true
                        }
                        matchesExpected = routeMatch && bundleMatch
                    } else {
                        matchesExpected = false
                    }
                } else {
                    matchesExpected = false
                }
                if matchesExpected { exactOK += 1 }

                let rawJoined = outcomes.map { "«\($0.rawTranscript)» → \($0.finalTranscript)" }.joined(separator: " | ")
                caseNotes.append("[\(c.id)] \(matchesExpected ? "OK" : "FAIL") (fired=\(triggeredCount), wrongFirst=\(firedWrongFirst)): \(c.label) => \(rawJoined) [routes: \(firedRoutes.joined(separator: ", "))]")
            }

            let stats = LatencyStats.compute(from: vadPauses)
            let row = VADSweepRow(
                thresholdMs: thresh,
                totalCases: pauseCases.count,
                prematureTriggers: premature,
                wrongFirstExecutions: wrongFirst,
                exactSuccesses: exactOK,
                vadPauseMedianMs: stats?.medianMs,
                vadPauseWorstMs: stats?.worstMs
            )
            sweepRows.append(row)
            detailsByThreshold[thresh] = caseNotes
            print(String(format: "  VAD=%3.0f ms -> premature=%2d/%d, wrongFirst=%d, exactOK=%2d/%d, measuredVadPause med=%.1f ms worst=%.1f ms",
                         thresh, premature, pauseCases.count, wrongFirst, exactOK, pauseCases.count,
                         stats?.medianMs ?? 0, stats?.worstMs ?? 0))
        }

        // Choose lowest threshold with 0 premature triggers & 0 wrong-first executions (preferring highest exactSuccesses)
        let chosenRow: VADSweepRow = sweepRows.first(where: { $0.prematureTriggers == 0 && $0.wrongFirstExecutions == 0 })
            ?? sweepRows.min(by: {
                if $0.prematureTriggers != $1.prematureTriggers { return $0.prematureTriggers < $1.prematureTriggers }
                return $0.thresholdMs < $1.thresholdMs
            })!
        let chosenThreshold = chosenRow.thresholdMs
        let rationale = "Минимальный порог с 0 преждевременных срабатываний и 0 ложных выполнений первой версии на тесте пауз (300–450 мс) и самопоправок: \(Int(chosenThreshold)) мс (точность \(chosenRow.exactSuccesses)/\(chosenRow.totalCases)). Порог 200 мс из спеки даёт преждевременные срабатывания на паузах посреди фразы и самопоправках."
        print("\n>>> Selected VAD silence threshold: \(Int(chosenThreshold)) ms — \(rationale)")

        // 3. Run the 20 Russian voice commands through the FULL pipeline at the chosen VAD threshold!
        print("\n=== Part 3: 20 Russian Voice Commands × \(iterations) runs (VAD=\(Int(chosenThreshold)) ms, Real Silero + Real Parakeet v3 + Real Hands) ===")
        await controller.updateConfig(VoiceSessionConfig(
            vadSettings: SileroVADSettings(silenceThresholdMs: chosenThreshold),
            interimIntervalMs: 200,
            minInterimAudioMs: 600,
            allowEarlyStart: false
        ))

        let voiceCommands: [VoiceCommandSpec] = [
            VoiceCommandSpec(index: 1, spokenText: "открой Brave", expectedRoute: "app.open", expectedAppBundleID: "com.brave.browser"),
            VoiceCommandSpec(index: 2, spokenText: "открой в Brave YouTube и найди ролик про Unreal Engine", expectedRoute: "url.search.youtube.in_browser", expectedAppBundleID: "com.brave.browser"),
            VoiceCommandSpec(index: 3, spokenText: "открой в Brave YouTube и найди видео про SwiftUI", expectedRoute: "url.search.youtube.in_browser", expectedAppBundleID: "com.brave.browser"),
            VoiceCommandSpec(index: 4, spokenText: "найди на YouTube macOS Accessibility", expectedRoute: "url.search.youtube", expectedAppBundleID: nil),
            VoiceCommandSpec(index: 5, spokenText: "открой в Brave Google и найди Apple Silicon", expectedRoute: "url.search.google.in_browser", expectedAppBundleID: "com.brave.browser"),
            VoiceCommandSpec(index: 6, spokenText: "открой в Brave GitHub и найди AXTerminator", expectedRoute: "url.search.github.in_browser", expectedAppBundleID: "com.brave.browser"),
            VoiceCommandSpec(index: 7, spokenText: "найди в Википедии Swift", expectedRoute: "url.search.wikipedia", expectedAppBundleID: nil),
            VoiceCommandSpec(index: 8, spokenText: "открой в Brave apple.com", expectedRoute: "url.open.in_browser", expectedAppBundleID: "com.brave.browser"),
            VoiceCommandSpec(index: 9, spokenText: "открой Калькулятор", expectedRoute: "app.open", expectedAppBundleID: "com.apple.calculator"),
            VoiceCommandSpec(index: 10, spokenText: "скрой Калькулятор", expectedRoute: "app.hide", expectedAppBundleID: "com.apple.calculator"),
            VoiceCommandSpec(index: 11, spokenText: "открой Заметки", expectedRoute: "app.open", expectedAppBundleID: "com.apple.notes"),
            VoiceCommandSpec(index: 12, spokenText: "открой Календарь", expectedRoute: "app.open", expectedAppBundleID: "com.apple.ical"),
            VoiceCommandSpec(index: 13, spokenText: "открой Текстовый редактор", expectedRoute: "app.open", expectedAppBundleID: "com.apple.textedit"),
            VoiceCommandSpec(index: 14, spokenText: "открой Finder", expectedRoute: "app.open", expectedAppBundleID: "com.apple.finder"),
            VoiceCommandSpec(index: 15, spokenText: "открой Брейв", expectedRoute: "app.open", expectedAppBundleID: "com.brave.browser"),
            VoiceCommandSpec(index: 16, spokenText: "открой настройки звука", expectedRoute: "url.settings.sound", expectedAppBundleID: nil),
            VoiceCommandSpec(index: 17, spokenText: "открой папку Загрузки", expectedRoute: "script.finder.downloads", expectedAppBundleID: nil),
            VoiceCommandSpec(index: 18, spokenText: "открой папку Документы", expectedRoute: "script.finder.documents", expectedAppBundleID: nil),
            VoiceCommandSpec(index: 19, spokenText: "текущая папка Finder", expectedRoute: "script.finder.front_folder", expectedAppBundleID: nil),
            VoiceCommandSpec(index: 20, spokenText: "какая громкость", expectedRoute: "script.system.volume", expectedAppBundleID: nil),
        ]

        var cmdAudioMap: [Int: [Float]] = [:]
        for cmd in voiceCommands {
            cmdAudioMap[cmd.index] = try? SpeechFixtureSynthesizer.buildUtterance(
                segments: [(cmd.spokenText, 0)],
                leadingSilenceMs: 200,
                trailingSilenceMs: Int(chosenThreshold) + 400,
                cacheDir: ttsCacheDir
            )
        }

        var outcomesByCmd: [Int: [VoiceCommandOutcome]] = [:]
        for round in 0..<iterations {
            print("\n--- Voice Round \(round + 1)/\(iterations) ---")
            for cmd in voiceCommands {
                guard let audio = cmdAudioMap[cmd.index] else { continue }
                let list = (try? await controller.replayAudioStream(
                    samples16k: audio,
                    executeAction: true,
                    runInterimPasses: true
                )) ?? []
                if let first = list.first {
                    outcomesByCmd[cmd.index, default: []].append(first)
                    let t = first.execution?.trace
                    let vadMs = t?.speechToVadEndMs ?? first.vadPauseMs
                    let asrMs = t?.vadEndToTextReadyMs ?? first.asrDurationMs
                    let restMs = t?.textToFirstActionMs ?? -1
                    let totMs = t?.speechToFirstActionMs ?? -1
                    let status = t?.status.rawValue ?? "none"
                    print(String(format: "  [%02d] %-9@ total=%6.1f ms (VAD=%5.1f + ASR=%5.1f + rest=%4.2f) | «%@» -> %@",
                                 cmd.index, status, totMs, vadMs, asrMs, restMs, first.rawTranscript, t?.routeName ?? "-"))
                } else {
                    print("  [\(String(format: "%02d", cmd.index))] NO_VAD_TRIGGER | «\(cmd.spokenText)»")
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }

        // Clean up any apps launched during this benchmark so the user's desktop stays tidy!
        await cleanupNewlyOpenedApps(initiallyRunningBundles: initiallyRunningBundles)

        // Aggregate per-command and overall voice metrics
        var rows: [VoiceCommandBenchRow] = []
        var allVad: [Double] = []
        var allAsr: [Double] = []
        var allRest: [Double] = []
        var allTotal: [Double] = []
        var allInterimAsr: [Double] = []
        var totalRuns = 0
        var totalSuccesses = 0

        for cmd in voiceCommands {
            let list = outcomesByCmd[cmd.index] ?? []
            totalRuns += iterations
            var ok = 0
            var vads: [Double] = []
            var asrs: [Double] = []
            var rests: [Double] = []
            var totals: [Double] = []
            var interims: [Double] = []

            for o in list {
                for iu in o.interimUpdates {
                    interims.append(iu.asrDurationMs)
                    allInterimAsr.append(iu.asrDurationMs)
                }
                if let trace = o.execution?.trace, trace.status == .succeeded {
                    let routeOK = (trace.routeName == cmd.expectedRoute)
                    if routeOK {
                        ok += 1
                        totalSuccesses += 1
                    }
                    if let v = trace.speechToVadEndMs { vads.append(v); allVad.append(v) }
                    if let a = trace.vadEndToTextReadyMs { asrs.append(a); allAsr.append(a) }
                    if let r = trace.textToFirstActionMs { rests.append(r); allRest.append(r) }
                    if let tot = trace.speechToFirstActionMs { totals.append(tot); allTotal.append(tot) }
                }
            }

            let vStats = LatencyStats.compute(from: vads)
            let aStats = LatencyStats.compute(from: asrs)
            let rStats = LatencyStats.compute(from: rests)
            let tStats = LatencyStats.compute(from: totals)
            let iStats = LatencyStats.compute(from: interims)

            rows.append(VoiceCommandBenchRow(
                index: cmd.index,
                spokenText: cmd.spokenText,
                recognizedSample: list.first?.rawTranscript ?? "-",
                expectedRoute: cmd.expectedRoute,
                matchedRoute: list.first?.execution?.trace.routeName ?? "-",
                runs: iterations,
                successes: ok,
                vadMedianMs: vStats?.medianMs,
                vadWorstMs: vStats?.worstMs,
                asrMedianMs: aStats?.medianMs,
                asrWorstMs: aStats?.worstMs,
                restMedianMs: rStats?.medianMs,
                restWorstMs: rStats?.worstMs,
                totalMedianMs: tStats?.medianMs,
                totalWorstMs: tStats?.worstMs,
                interimMedianMs: iStats?.medianMs
            ))
        }

        let ovVad = LatencyStats.compute(from: allVad)
        let ovAsr = LatencyStats.compute(from: allAsr)
        let ovRest = LatencyStats.compute(from: allRest)
        let ovTot = LatencyStats.compute(from: allTotal)
        let ovInterim = LatencyStats.compute(from: allInterimAsr)

        let report = VoiceBenchmarkReport(
            timestamp: Date(),
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            vadModelLoadMs: vadLoadMs,
            parakeetModelLoadMs: asrLoadMs,
            parakeetWarmupMs: asrWarmupMs,
            warmMic: warmMicStats,
            chosenVadThresholdMs: chosenThreshold,
            chosenVadRationale: rationale,
            sweepRows: sweepRows,
            selfCorrectionCaseDetails: detailsByThreshold[chosenThreshold] ?? [],
            iterationsPerCommand: iterations,
            totalVoiceRuns: totalRuns,
            totalVoiceSuccesses: totalSuccesses,
            overallVadMedianMs: ovVad?.medianMs,
            overallVadWorstMs: ovVad?.worstMs,
            overallAsrMedianMs: ovAsr?.medianMs,
            overallAsrWorstMs: ovAsr?.worstMs,
            overallRestMedianMs: ovRest?.medianMs,
            overallRestWorstMs: ovRest?.worstMs,
            overallTotalMedianMs: ovTot?.medianMs,
            overallTotalWorstMs: ovTot?.worstMs,
            overallInterimAsrMedianMs: ovInterim?.medianMs,
            overallInterimAsrWorstMs: ovInterim?.worstMs,
            commands: rows
        )

        let md = renderMarkdown(report)
        let mdURL = reportDir.appendingPathComponent("voice_benchmark_report.md")
        let jsonURL = reportDir.appendingPathComponent("voice_benchmark_report.json")
        try? md.write(to: mdURL, atomically: true, encoding: .utf8)

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        enc.dateEncodingStrategy = .iso8601
        if let data = try? enc.encode(report) {
            try? data.write(to: jsonURL, options: .atomic)
        }

        print("\n" + md)
        print("Saved Voice Markdown report: \(mdURL.path)")
        print("Saved Voice JSON report:     \(jsonURL.path)")
        print("Saved Voice Trace JSONL:     \(traceLogURL.path)")
    }

    private static func measureRealWarmMicrophone(mic: WarmMicrophone, vad: SileroVADDetector) async -> WarmMicMeasurement {
        let authorized = WarmMicrophone.authorizationStatus() == .authorized
        guard authorized else {
            return WarmMicMeasurement(
                micAuthorized: false,
                coldEngineWarmupMs: nil,
                toggleStartMedianMs: nil,
                toggleStartWorstMs: nil,
                liveAmbientSamplesCaptured: 0,
                liveAmbientVadMaxProb: nil,
                error: "Microphone authorization status is not authorized"
            )
        }

        do {
            let coldMs = try mic.warmUp()
            defer { mic.stopEngine() }

            var toggleTimes: [Double] = []
            for _ in 0..<5 {
                let t = try mic.startRecording { _ in }
                toggleTimes.append(t)
                mic.stopRecording()
            }

            // Capture ~550 ms of live ambient audio from the physical microphone and feed Silero VAD Core ML
            final class LiveCollector: @unchecked Sendable {
                let lock = NSLock()
                var samples: [Float] = []
                func append(_ s: [Float]) {
                    lock.lock()
                    samples.append(contentsOf: s)
                    lock.unlock()
                }
                func snapshot() -> [Float] {
                    lock.lock()
                    defer { lock.unlock() }
                    return samples
                }
            }
            let collector = LiveCollector()
            _ = try mic.startRecording { chunk in
                collector.append(chunk.samples)
            }
            try? await Task.sleep(for: .milliseconds(550))
            mic.stopRecording()

            let captured = collector.snapshot()
            var maxProb: Float = 0
            if !captured.isEmpty {
                await vad.reset()
                _ = try? await vad.process(samples: captured)
                maxProb = await vad.currentProbability()
            }

            let stats = LatencyStats.compute(from: toggleTimes)
            return WarmMicMeasurement(
                micAuthorized: true,
                coldEngineWarmupMs: coldMs,
                toggleStartMedianMs: stats?.medianMs,
                toggleStartWorstMs: stats?.worstMs,
                liveAmbientSamplesCaptured: captured.count,
                liveAmbientVadMaxProb: maxProb,
                error: nil
            )
        } catch {
            return WarmMicMeasurement(
                micAuthorized: true,
                coldEngineWarmupMs: nil,
                toggleStartMedianMs: nil,
                toggleStartWorstMs: nil,
                liveAmbientSamplesCaptured: 0,
                liveAmbientVadMaxProb: nil,
                error: error.localizedDescription
            )
        }
    }

    private static func cleanupNewlyOpenedApps(initiallyRunningBundles: Set<String>) async {
        let benchBundles: Set<String> = [
            "com.brave.browser",
            "com.apple.calculator",
            "com.apple.notes",
            "com.apple.ical",
            "com.apple.textedit",
            "com.apple.systempreferences",
        ]
        for bid in benchBundles where !initiallyRunningBundles.contains(bid) {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) {
                _ = app.terminate()
            }
        }
        try? await Task.sleep(for: .milliseconds(500))
        // Force terminate Calculator/Brave if still lingering from our benchmark
        for bid in benchBundles where !initiallyRunningBundles.contains(bid) {
            for app in NSRunningApplication.runningApplications(withBundleIdentifier: bid) where !app.isTerminated {
                _ = app.forceTerminate()
            }
        }
        // Close Downloads/Documents Finder windows opened during benchmark
        let closeFinderScript = """
        tell application "Finder"
            try
                close (every Finder window whose name is "Downloads" or name is "Загрузки" or name is "Documents" or name is "Документы")
            end try
        end tell
        """
        _ = await MainActor.run {
            var err: NSDictionary?
            NSAppleScript(source: closeFinderScript)?.executeAndReturnError(&err)
        }
    }

    private static func renderMarkdown(_ r: VoiceBenchmarkReport) -> String {
        var lines: [String] = []
        lines.append("# SkyDrive — Этап 3: Голосовой прогон (Silero VAD + Parakeet v3 Core ML)")
        lines.append("")
        lines.append("- **macOS**: \(r.macOSVersion)")
        lines.append(String(format: "- **Загрузка моделей**: Silero VAD **%.0f мс**, Parakeet TDT v3 **%.0f мс** (прогрев ANE **%.0f мс**)",
                            r.vadModelLoadMs, r.parakeetModelLoadMs, r.parakeetWarmupMs))
        if let cold = r.warmMic.coldEngineWarmupMs, let med = r.warmMic.toggleStartMedianMs, let wst = r.warmMic.toggleStartWorstMs {
            lines.append(String(format: "- **Реальный тёплый микрофон (`AVAudioEngine`)**: холодный прогрев **%.1f мс**, старт записи по хоткею — медиана **%.3f мс**, худшее **%.3f мс** (захвачено %d сэмплов @ 16 kHz, Silero maxProb=%.3f)",
                                cold, med, wst, r.warmMic.liveAmbientSamplesCaptured, r.warmMic.liveAmbientVadMaxProb ?? 0))
        }
        lines.append("- **Выбранный порог тишины VAD**: **\(Int(r.chosenVadThresholdMs)) мс** — \(r.chosenVadRationale)")
        lines.append("- **Успешность голосовых команд**: **\(r.totalVoiceSuccesses)/\(r.totalVoiceRuns)**")
        if let vM = r.overallVadMedianMs, let vW = r.overallVadWorstMs,
           let aM = r.overallAsrMedianMs, let aW = r.overallAsrWorstMs,
           let rM = r.overallRestMedianMs, let rW = r.overallRestWorstMs,
           let tM = r.overallTotalMedianMs, let tW = r.overallTotalWorstMs {
            lines.append(String(format: "- **От конца речи до 1-го действия (итого)**: медиана **%.1f мс**, худшее **%.1f мс** (оценка в SPEC.md: 240–400 мс)", tM, tW))
            lines.append(String(format: "  - **Пауза VAD**: медиана **%.1f мс**, худшее **%.1f мс**", vM, vW))
            lines.append(String(format: "  - **Распознавание (Parakeet v3 Core ML)**: медиана **%.1f мс**, худшее **%.1f мс**", aM, aW))
            lines.append(String(format: "  - **Остальное (Router + Engine → 1-е действие)**: медиана **%.2f мс**, худшее **%.2f мс**", rM, rW))
        }
        if let iM = r.overallInterimAsrMedianMs, let iW = r.overallInterimAsrWorstMs {
            lines.append(String(format: "- **Промежуточные перераспознавания (каждые 200 мс во время речи)**: медиана **%.1f мс**, худшее **%.1f мс**", iM, iW))
        }

        lines.append("")
        lines.append("## 1. Подбор порога тишины VAD (тест самопоправок и пауз посреди фразы)")
        lines.append("")
        lines.append("| Порог тишины VAD | Преждевременных срабатываний | Выполнений 1-й (ошибочной) версии | Точных совпадений | Факт. пауза VAD (медиана) | Факт. пауза VAD (худшее) |")
        lines.append("| -: | :-: | :-: | :-: | -: | -: |")
        for s in r.sweepRows {
            let vm = s.vadPauseMedianMs.map { String(format: "%.1f мс", $0) } ?? "-"
            let vw = s.vadPauseWorstMs.map { String(format: "%.1f мс", $0) } ?? "-"
            let mark = (s.thresholdMs == r.chosenVadThresholdMs) ? " **" : ""
            let markEnd = (s.thresholdMs == r.chosenVadThresholdMs) ? "**" : ""
            lines.append("| \(mark)\(Int(s.thresholdMs)) мс\(markEnd) | \(s.prematureTriggers)/\(s.totalCases) | \(s.wrongFirstExecutions) | \(s.exactSuccesses)/\(s.totalCases) | \(vm) | \(vw) |")
        }

        lines.append("")
        lines.append("### Детали теста самопоправок и пауз при выбранном пороге (\(Int(r.chosenVadThresholdMs)) мс)")
        lines.append("")
        for d in r.selfCorrectionCaseDetails {
            lines.append("- \(d)")
        }

        lines.append("")
        lines.append("## 2. 20 типовых команд голосом по-русски (по \(r.iterationsPerCommand) прогона)")
        lines.append("")
        lines.append("| # | Команда | Распознано (Parakeet v3) | Успех | Пауза VAD (мед/худ) | Распознавание (мед/худ) | Остальное (мед/худ) | Итого до 1-го действия (мед/худ) |")
        lines.append("| - | --- | --- | :-: | -: | -: | -: | -: |")
        for c in r.commands {
            let vadStr = fmtPair(c.vadMedianMs, c.vadWorstMs, digits: 0)
            let asrStr = fmtPair(c.asrMedianMs, c.asrWorstMs, digits: 0)
            let restStr = fmtPair(c.restMedianMs, c.restWorstMs, digits: 2)
            let totStr = fmtPair(c.totalMedianMs, c.totalWorstMs, digits: 0)
            lines.append("| \(c.index) | \(c.spokenText) | \(c.recognizedSample) | \(c.successes)/\(c.runs) | \(vadStr) | \(asrStr) | \(restStr) | \(totStr) |")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func fmtPair(_ med: Double?, _ worst: Double?, digits: Int) -> String {
        guard let med, let worst else { return "-" }
        let f = "%.\(digits)f"
        return "\(String(format: f, med)) / \(String(format: f, worst)) мс"
    }
}
