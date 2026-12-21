import AppKit
import Foundation
import SkyDriveCore

struct BenchCommand: Sendable {
    let index: Int
    let label: String
    let commandForRound: @Sendable (Int) -> String
}

struct CommandBenchSummary: Codable, Sendable {
    let index: Int
    let label: String
    let routeName: String
    let tier: Int?
    let runs: Int
    let successes: Int
    let firstActionMedianMs: Double?
    let firstActionWorstMs: Double?
    let visibleMedianMs: Double?
    let visibleWorstMs: Double?
    let errors: [String]
}

struct ScriptComparison: Codable, Sendable {
    let inProcessMedianMs: Double
    let inProcessWorstMs: Double
    let subprocessMedianMs: Double
    let subprocessWorstMs: Double
}

struct AXSelfWindowCheck: Codable, Sendable {
    let externalAXTrusted: Bool
    let externalSnapshotResult: String
    let selfWindowElementCount: Int?
    let selfWindowDurationMs: Double?
    let selfWindowTruncated350Count: Int?
    let selfWindowTruncated350DurationMs: Double?
    let selfWindowClickVerified: Bool
    let selfWindowClickDurationMs: Double?
    let selfWindowSampleLines: [String]
    let selfWindowError: String?
}

struct FullBenchmarkReport: Codable, Sendable {
    let timestamp: Date
    let macOSVersion: String
    let scannedAppCount: Int
    let iterationsPerCommand: Int
    let overallFirstActionMedianMs: Double?
    let overallFirstActionWorstMs: Double?
    let overallVisibleMedianMs: Double?
    let overallVisibleWorstMs: Double?
    let commands: [CommandBenchSummary]
    let scriptComparison: ScriptComparison?
    let axCheck: AXSelfWindowCheck
}

@MainActor
final class SelfWindowAXVerifier: NSObject {
    private var clickCount = 0

    @objc func buttonClicked(_ sender: NSButton) {
        clickCount += 1
    }

    func run(engine: SwiftAXSnapshotEngine) -> AXSelfWindowCheck {
        let externalTrusted = engine.isAccessibilityTrusted()
        let externalResult: String
        do {
            let snap = try engine.captureActiveWindow(maxElements: 300)
            externalResult = "OK: \(snap.appName) — \(snap.elements.count) элем. за \(String(format: "%.2f", snap.durationMs)) мс"
        } catch {
            externalResult = "BLOCKED: \(error.localizedDescription)"
        }

        // Ensure NSApplication is initialized and AX Mach port registered
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()

        let window = NSWindow(
            contentRect: NSRect(x: 100, y: 100, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "SkyDrive AX Test Window"

        let content = NSView(frame: NSRect(x: 0, y: 0, width: 640, height: 480))
        window.contentView = content

        let searchField = NSSearchField(frame: NSRect(x: 20, y: 430, width: 260, height: 24))
        searchField.placeholderString = "Поиск"
        searchField.setAccessibilityTitle("Поиск")
        content.addSubview(searchField)

        let targetButton = NSButton(title: "Запустить тест", target: self, action: #selector(buttonClicked(_:)))
        targetButton.frame = NSRect(x: 300, y: 430, width: 140, height: 28)
        content.addSubview(targetButton)

        let checkbox = NSButton(checkboxWithTitle: "Автосохранение", target: nil, action: nil)
        checkbox.frame = NSRect(x: 460, y: 430, width: 150, height: 24)
        checkbox.state = .on
        content.addSubview(checkbox)

        // Add 340 additional buttons to test the 300-element cap and real AXIPC timing
        for i in 1...340 {
            let col = (i - 1) % 10
            let row = (i - 1) / 10
            let btn = NSButton(title: "Элемент \(i)", target: self, action: #selector(buttonClicked(_:)))
            btn.frame = NSRect(x: 10 + col * 62, y: 10 + row * 12, width: 58, height: 11)
            content.addSubview(btn)
        }

        window.makeKeyAndOrderFront(nil)
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))
        defer {
            window.orderOut(nil)
            window.close()
        }

        // Query own process via AXUIElement from a background thread while RunLoop.main pumps replies
        // Not Sendable on its own: plain fields written by a background thread and polled by this one (a one-off benchmark probe).
        final class Box: @unchecked Sendable {
            var snap: WindowSnapshot?
            var clickInfo: ClickedElementInfo?
            var clickElapsedMs: Double?
            var error: Error?
            var done = false
        }
        let box = Box()
        let myPid = getpid()

        DispatchQueue.global(qos: .userInteractive).async {
            do {
                let snap = try engine.captureApplication(
                    pid: myPid,
                    appName: "SkyDriveBench",
                    bundleID: "com.skydrive.bench",
                    maxElements: 300
                )
                box.snap = snap
                if let targetElem = snap.elements.first(where: { $0.title == "Запустить тест" }) {
                    let clk = ContinuousClock()
                    let t0 = clk.now
                    do {
                        box.clickInfo = try engine.click(ref: targetElem.ref)
                    } catch {
                        box.error = error
                    }
                    let dt = t0.duration(to: clk.now)
                    box.clickElapsedMs = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
                }
            } catch {
                box.error = error
            }
            box.done = true
        }

        let deadline = Date().addingTimeInterval(5.0)
        while !box.done && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        // Pump once more so NSButton action delivered via AXPress executes
        RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05))

        if let snap = box.snap {
            let sampleLines = snap.formattedText.split(separator: "\n").prefix(12).map(String.init)
            return AXSelfWindowCheck(
                externalAXTrusted: externalTrusted,
                externalSnapshotResult: externalResult,
                selfWindowElementCount: snap.elements.count,
                selfWindowDurationMs: snap.durationMs,
                selfWindowTruncated350Count: snap.truncated ? snap.elements.count : nil,
                selfWindowTruncated350DurationMs: snap.durationMs,
                selfWindowClickVerified: (clickCount == 1),
                selfWindowClickDurationMs: box.clickInfo?.durationMs ?? box.clickElapsedMs,
                selfWindowSampleLines: sampleLines,
                selfWindowError: box.error?.localizedDescription
            )
        } else {
            return AXSelfWindowCheck(
                externalAXTrusted: externalTrusted,
                externalSnapshotResult: externalResult,
                selfWindowElementCount: nil,
                selfWindowDurationMs: nil,
                selfWindowTruncated350Count: nil,
                selfWindowTruncated350DurationMs: nil,
                selfWindowClickVerified: false,
                selfWindowClickDurationMs: nil,
                selfWindowSampleLines: [],
                selfWindowError: box.error?.localizedDescription ?? "Timeout querying own AX window"
            )
        }
    }
}

@main
struct SkyDriveBenchMain {
    static func main() async {
        let args = CommandLine.arguments
        if args.count > 1, args[1] == "agent-check" {
            do {
                let passed = try await AgentCheck.run(Array(args.dropFirst(2)))
                exit(passed ? 0 : 1)
            } catch {
                print("AgentCheck failed \(error.localizedDescription)")
                exit(1)
            }
        }
        if args.count > 1, args[1] == "dialogue-probe" { DialogueProbe.run(); return }
        if args.count > 1, args[1] == "setup-scan" {
            await SetupScan.run(args: Array(args.dropFirst(2)))
            return
        }
        if args.count > 1, args[1] == "phase4" {
            await Phase4Bench.run(args: Array(args.dropFirst(2)))
            return
        }
        if args.count > 1, args[1] == "cursor-frames" {
            await MainActor.run { CursorBench.frames(args: Array(args.dropFirst(2))) }
            return
        }
        if args.count > 1, args[1] == "gigaam" {
            // `SkyDriveBench gigaam a.wav b.wav`: GigaAM-v4 text and time for 16 kHz mono WAV files.
            let asr = GigaAMASR()
            do { print("load \(Int(try await asr.load())) ms") } catch { print("ошибка: \(error.localizedDescription)"); return }
            for path in args.dropFirst(2) {
                guard let d = try? Data(contentsOf: URL(fileURLWithPath: path)), let r = d.range(of: Data("data".utf8)) else { print("\(path): не читается"); continue }
                let body = d.subdata(in: (r.upperBound + 4)..<d.count)
                let pcm = body.withUnsafeBytes { Array($0.bindMemory(to: Int16.self)) }.map { Float($0) / 32768 }
                let t0 = ContinuousClock.now
                let text = (try? await asr.transcribe(pcm)) ?? "ошибка"
                print("\(path) \(t0.duration(to: .now)) | \(text)")
            }
            return
        }
        if args.count > 1, args[1] == "ui-frames" {
            let dir = URL(fileURLWithPath: args.count > 2 ? args[2] : "docs/ui")
            await MainActor.run { UIBench.frames(to: dir) }
            return
        }
        if args.count > 1, args[1] == "cursor-idle" {
            await MainActor.run { CursorBench.idle(args: Array(args.dropFirst(2))) }
            return
        }
        if args.count > 1, args[1] == "phase5" {
            await Phase5Bench.run(args: Array(args.dropFirst(2)))
            return
        }
        if args.count > 1, args[1] == "library-check" {
            await LibraryCheck.run(Array(args.dropFirst(2)))
            return
        }
        let reportDirPath = parseStringArg(flag: "--out-dir", from: args)
            ?? URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
                .appendingPathComponent("bench_results").path
        let reportDir = URL(fileURLWithPath: reportDirPath, isDirectory: true)

        if args.contains("--voice") {
            let voiceRuns = parseIntArg(flag: "--runs", from: args) ?? 3
            await VoiceBenchmarkRunner.run(iterations: voiceRuns, reportDir: reportDir)
            return
        }

        let iterations = parseIntArg(flag: "--runs", from: args) ?? 5
        try? FileManager.default.createDirectory(at: reportDir, withIntermediateDirectories: true)

        let traceLogURL = reportDir.appendingPathComponent("bench_traces.jsonl")
        try? FileManager.default.removeItem(at: traceLogURL)
        let dbPath = reportDir.appendingPathComponent("bench.sqlite").path
        try? FileManager.default.removeItem(atPath: dbPath)

        print("SkyDrive Benchmark — bootstrap (scanning apps & warming scripts)...")
        let runtime = await SkyDriveRuntime.bootstrap(
            databasePath: dbPath,
            traceLogURL: traceLogURL,
            rescanApps: true
        )
        print("Scanned \(runtime.catalog.entries.count) applications.")

        let youtubeQueries = [
            "Unreal Engine",
            "Unreal Engine 5 Lumen",
            "Unreal Engine Nanite",
            "Unreal Engine C++",
            "Unreal Engine Blueprints",
        ]
        let swiftQueries = [
            "SwiftUI macOS",
            "Swift Concurrency",
            "AppKit NSPanel",
            "Core Animation Swift",
            "Metal Shaders Swift",
        ]

        let benchCommands: [BenchCommand] = [
            BenchCommand(index: 1, label: "открой Brave") { _ in "открой Brave" },
            BenchCommand(index: 2, label: "открой в Brave YouTube и найди ролик про <Unreal Engine…>") { r in
                "открой в Brave YouTube и найди ролик про \(youtubeQueries[r % youtubeQueries.count])"
            },
            BenchCommand(index: 3, label: "открой в Brave YouTube и найди видео про <SwiftUI…>") { r in
                "открой в Brave YouTube и найди видео про \(swiftQueries[r % swiftQueries.count])"
            },
            BenchCommand(index: 4, label: "найди на YouTube macOS Accessibility") { _ in "найди на YouTube macOS Accessibility" },
            BenchCommand(index: 5, label: "открой в Brave Google и найди Apple Silicon") { _ in "открой в Brave Google и найди Apple Silicon" },
            BenchCommand(index: 6, label: "открой в Brave GitHub и найди AXTerminator") { _ in "открой в Brave GitHub и найди AXTerminator" },
            BenchCommand(index: 7, label: "найди в Википедии Swift") { _ in "найди в Википедии Swift" },
            BenchCommand(index: 8, label: "открой в Brave apple.com") { _ in "открой в Brave apple.com" },
            BenchCommand(index: 9, label: "открой Калькулятор") { _ in "открой Калькулятор" },
            BenchCommand(index: 10, label: "скрой Калькулятор") { _ in "скрой Калькулятор" },
            BenchCommand(index: 11, label: "открой Заметки") { _ in "открой Заметки" },
            BenchCommand(index: 12, label: "открой Календарь") { _ in "открой Календарь" },
            BenchCommand(index: 13, label: "открой Текстовый редактор") { _ in "открой Текстовый редактор" },
            BenchCommand(index: 14, label: "открой Finder") { _ in "открой Finder" },
            BenchCommand(index: 15, label: "открой Брейв (алиас)") { _ in "открой Брейв" },
            BenchCommand(index: 16, label: "открой настройки звука") { _ in "открой настройки звука" },
            BenchCommand(index: 17, label: "открой папку Загрузки") { _ in "открой папку Загрузки" },
            BenchCommand(index: 18, label: "открой папку Документы") { _ in "открой папку Документы" },
            BenchCommand(index: 19, label: "текущая папка Finder") { _ in "текущая папка Finder" },
            BenchCommand(index: 20, label: "какая громкость") { _ in "какая громкость" },
        ]

        // Collect per-command traces using round-robin rounds so app switching is genuine on every run.
        var tracesByCommand: [Int: [CommandTrace]] = [:]
        for cmd in benchCommands { tracesByCommand[cmd.index] = [] }

        for round in 0..<iterations {
            print("\n=== Round \(round + 1)/\(iterations) ===")
            for cmd in benchCommands {
                let text = cmd.commandForRound(round)
                let outcome = await runtime.run(command: text)
                tracesByCommand[cmd.index, default: []].append(outcome.trace)
                let t1 = outcome.trace.textToFirstActionMs.map { String(format: "%.2f", $0) } ?? "-"
                let t2 = outcome.trace.textToVisibleResultMs.map { String(format: "%.2f", $0) } ?? "-"
                let statusCol = outcome.trace.status.rawValue.padding(toLength: 10, withPad: " ", startingAt: 0)
                let idxStr = String(format: "%02d", cmd.index)
                print("  [\(idxStr)] \(statusCol) act=\(t1) ms  vis=\(t2) ms  \(text)")
                // Short breather so macOS window server settles between commands
                try? await Task.sleep(for: .milliseconds(120))
            }
        }

        // ScriptHand in-process NSAppleScript vs osascript subprocess comparison (5 runs each)
        print("\n=== Tier 2 Benchmark: in-process NSAppleScript vs osascript subprocess ===")
        var inProcTimes: [Double] = []
        var subProcTimes: [Double] = []
        let clock = ContinuousClock()
        for _ in 0..<5 {
            let t0 = clock.now
            _ = try? await runtime.scriptHand.execute(.finderStartupDiskName)
            let dt = t0.duration(to: clock.now)
            inProcTimes.append(Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15)

            if let (_, subMs) = try? await runtime.scriptHand.executeViaOsascriptSubprocess(.finderStartupDiskName) {
                subProcTimes.append(subMs)
            }
        }
        let scriptComp: ScriptComparison? = {
            guard let inStats = LatencyStats.compute(from: inProcTimes),
                  let subStats = LatencyStats.compute(from: subProcTimes) else { return nil }
            print(String(format: "  in-process NSAppleScript: median=%.2f ms, worst=%.2f ms", inStats.medianMs, inStats.worstMs))
            print(String(format: "  osascript subprocess:     median=%.2f ms, worst=%.2f ms", subStats.medianMs, subStats.worstMs))
            return ScriptComparison(
                inProcessMedianMs: inStats.medianMs,
                inProcessWorstMs: inStats.worstMs,
                subprocessMedianMs: subStats.medianMs,
                subprocessWorstMs: subStats.worstMs
            )
        }()

        // Tier 3 AX Snapshot & Click verification
        print("\n=== Tier 3 Benchmark: AX Snapshot & Click-by-Ref ===")
        let axEngine = SwiftAXSnapshotEngine()
        let axCheck = await MainActor.run {
            let verifier = SelfWindowAXVerifier()
            return verifier.run(engine: axEngine)
        }
        print("  External AX trusted: \(axCheck.externalAXTrusted)")
        print("  External snapshot:   \(axCheck.externalSnapshotResult)")
        if let cnt = axCheck.selfWindowElementCount, let dur = axCheck.selfWindowDurationMs {
            print(String(format: "  Own NSWindow AX:     %d elements in %.2f ms, clickVerified=%@ (%.2f ms)",
                         cnt, dur, axCheck.selfWindowClickVerified ? "true" : "false", axCheck.selfWindowClickDurationMs ?? -1))
        } else if let err = axCheck.selfWindowError {
            print("  Own NSWindow AX err: \(err)")
        }

        // Aggregate table
        var summaries: [CommandBenchSummary] = []
        var allFirstAction: [Double] = []
        var allVisible: [Double] = []

        for cmd in benchCommands {
            let list = tracesByCommand[cmd.index] ?? []
            let successes = list.filter { $0.status == .succeeded }
            let actVals = successes.compactMap(\.textToFirstActionMs)
            let visVals = successes.compactMap(\.textToVisibleResultMs)
            allFirstAction.append(contentsOf: actVals)
            allVisible.append(contentsOf: visVals)

            let actStats = LatencyStats.compute(from: actVals)
            let visStats = LatencyStats.compute(from: visVals)
            let errs = list.compactMap(\.errorMessage)

            summaries.append(CommandBenchSummary(
                index: cmd.index,
                label: cmd.label,
                routeName: list.first?.routeName ?? "-",
                tier: list.first?.handTier,
                runs: list.count,
                successes: successes.count,
                firstActionMedianMs: actStats?.medianMs,
                firstActionWorstMs: actStats?.worstMs,
                visibleMedianMs: visStats?.medianMs,
                visibleWorstMs: visStats?.worstMs,
                errors: errs
            ))
        }

        let overallAct = LatencyStats.compute(from: allFirstAction)
        let overallVis = LatencyStats.compute(from: allVisible)

        let report = FullBenchmarkReport(
            timestamp: Date(),
            macOSVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            scannedAppCount: runtime.catalog.entries.count,
            iterationsPerCommand: iterations,
            overallFirstActionMedianMs: overallAct?.medianMs,
            overallFirstActionWorstMs: overallAct?.worstMs,
            overallVisibleMedianMs: overallVis?.medianMs,
            overallVisibleWorstMs: overallVis?.worstMs,
            commands: summaries,
            scriptComparison: scriptComp,
            axCheck: axCheck
        )

        let markdown = renderMarkdownReport(report)
        let mdURL = reportDir.appendingPathComponent("benchmark_report.md")
        let jsonURL = reportDir.appendingPathComponent("benchmark_report.json")
        try? markdown.write(to: mdURL, atomically: true, encoding: .utf8)

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let jsonData = try? encoder.encode(report) {
            try? jsonData.write(to: jsonURL, options: .atomic)
        }

        print("\n" + markdown)
        print("Saved Markdown report: \(mdURL.path)")
        print("Saved JSON report:     \(jsonURL.path)")
        print("Saved Trace JSONL:     \(traceLogURL.path)")
    }

    static func renderMarkdownReport(_ report: FullBenchmarkReport) -> String {
        var lines: [String] = []
        lines.append("# SkyDrive — Прогон 20 команд × \(report.iterationsPerCommand) раз")
        lines.append("")
        lines.append("- **macOS**: \(report.macOSVersion)")
        lines.append("- **Приложений в словаре**: \(report.scannedAppCount)")
        if let m1 = report.overallFirstActionMedianMs, let w1 = report.overallFirstActionWorstMs,
           let m2 = report.overallVisibleMedianMs, let w2 = report.overallVisibleWorstMs {
            lines.append(String(format: "- **Итого по 100 запускам (text → first_action)**: медиана **%.2f мс**, худшее **%.2f мс**", m1, w1))
            lines.append(String(format: "- **Итого по 100 запускам (text → visible_result)**: медиана **%.2f мс**, худшее **%.2f мс**", m2, w2))
        }
        lines.append("")
        lines.append("| # | Команда | Ступень | Успех | До 1-го действия (медиана) | До 1-го действия (худшее) | До видимого результата (медиана) | До видимого результата (худшее) |")
        lines.append("| - | --- | :-: | :-: | -: | -: | -: | -: |")
        for c in report.commands {
            let tierStr = c.tier.map { "Tier \($0)" } ?? "-"
            let fMed = c.firstActionMedianMs.map { String(format: "%.2f мс", $0) } ?? "-"
            let fWst = c.firstActionWorstMs.map { String(format: "%.2f мс", $0) } ?? "-"
            let vMed = c.visibleMedianMs.map { String(format: "%.2f мс", $0) } ?? "-"
            let vWst = c.visibleWorstMs.map { String(format: "%.2f мс", $0) } ?? "-"
            lines.append("| \(c.index) | \(c.label) | \(tierStr) | \(c.successes)/\(c.runs) | \(fMed) | \(fWst) | \(vMed) | \(vWst) |")
        }
        if let sc = report.scriptComparison {
            lines.append("")
            lines.append("## Сравнение Tier 2: предкомпилированный NSAppleScript vs osascript")
            lines.append(String(format: "- In-process `NSAppleScript`: медиана **%.2f мс**, худшее **%.2f мс**", sc.inProcessMedianMs, sc.inProcessWorstMs))
            lines.append(String(format: "- Subprocess `/usr/bin/osascript`: медиана **%.2f мс**, худшее **%.2f мс**", sc.subprocessMedianMs, sc.subprocessWorstMs))
        }
        lines.append("")
        lines.append("## Проверка Tier 3: Accessibility (снимок окна и клик по @N)")
        lines.append("- `AXIsProcessTrusted()`: `\(report.axCheck.externalAXTrusted)`")
        lines.append("- Внешнее активное окно: \(report.axCheck.externalSnapshotResult)")
        if let cnt = report.axCheck.selfWindowElementCount, let dur = report.axCheck.selfWindowDurationMs {
            lines.append(String(format: "- Собственное NSWindow (343 элемента → лимит 300): **%d строк** за **%.2f мс**, клик по `@N` через `AXUIElementPerformAction(AXPress)`: **%@** (%.2f мс)",
                                cnt, dur, report.axCheck.selfWindowClickVerified ? "ПОДТВЕРЖДЁН" : "НЕ СРАБОТАЛ", report.axCheck.selfWindowClickDurationMs ?? 0))
            if !report.axCheck.selfWindowSampleLines.isEmpty {
                lines.append("")
                lines.append("```text")
                lines.append(contentsOf: report.axCheck.selfWindowSampleLines)
                lines.append("```")
            }
        } else if let err = report.axCheck.selfWindowError {
            lines.append("- Собственное NSWindow: ошибка — \(err)")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }

    private static func parseIntArg(flag: String, from args: [String]) -> Int? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return Int(args[idx + 1])
    }

    private static func parseStringArg(flag: String, from args: [String]) -> String? {
        guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
        return args[idx + 1]
    }
}
