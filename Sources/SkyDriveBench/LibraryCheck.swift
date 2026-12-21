import Foundation
import SkyDriveCore

/// `SkyDriveBench library-check [--phrases FILE] [--verbose]`
/// Validates Commands/*.json (ids, slots, ops, pattern syntax), prints coverage numbers and optionally matches phrases.
enum LibraryCheck {
    static func run(_ args: [String]) async {
        let verbose = args.contains("--verbose")
        var phrasesFile: String?
        if let i = args.firstIndex(of: "--phrases"), i + 1 < args.count { phrasesFile = args[i + 1] }

        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        print("Библиотека: \(lib.sourceDescription)")
        print("Команд: \(lib.commands.count) · фраз-шаблонов: \(lib.phraseCount)")
        var byCat: [String: Int] = [:]
        for c in lib.commands { byCat[c.category, default: 0] += 1 }
        print("По категориям: " + byCat.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
        if lib.issues.isEmpty { print("Ошибок схемы: 0") } else {
            print("Ошибок схемы: \(lib.issues.count)")
            for i in lib.issues { print("  ✗ \(i)") }
        }

        let catalog = AppScanner().scan()
        let rep = lib.combinationReport(catalog: catalog)
        print("Поверхностных форм фраз: \(rep.surfaceForms) · конечных комбинаций (с приложениями/сайтами/числами): \(rep.finiteCombinations) · осторожная оценка: \(rep.conservativeCombinations) · открытых команд: \(rep.openEndedCommands)")

        guard let phrasesFile else { return }
        guard let text = try? String(contentsOfFile: phrasesFile, encoding: .utf8) else {
            print("Не удалось прочитать \(phrasesFile)")
            return
        }
        let router = CommandRouter(catalog: catalog, library: lib)
        var ok = 0, total = 0
        var routeTimes: [(ms: Double, phrase: String)] = []
        _ = router.route("открой заметки")      // warm-up: first call builds lazy tables
        for raw in text.split(separator: "\n") {
            var line = String(raw).trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("#") { continue }
            var expected: String?
            if let r = line.range(of: " => ") {
                expected = String(line[r.upperBound...]).trimmingCharacters(in: .whitespaces)
                line = String(line[..<r.lowerBound])
            }
            total += 1
            if CommandLine.arguments.contains("--route") {
                let t0 = ContinuousClock.now
                let r = router.route(line)
                let d = t0.duration(to: .now)
                routeTimes.append((Double(d.components.seconds) * 1000 + Double(d.components.attoseconds) / 1e15, line))
                let id = r?.commandID ?? r?.routeName ?? "—"
                let good = expected == nil || id == expected
                if good { ok += 1 }
                print("\(good ? "✓" : "✗") «\(line)» → \(id)" + (good ? "" : "  ожидалось \(expected ?? "")"))
                continue
            }
            let started = ContinuousClock.now
            let match = lib.match(line, catalog: catalog)
            let dur = started.duration(to: .now)
            let ms = Double(dur.components.attoseconds) / 1e15
            if let m = match {
                let good = expected == nil || m.command.id == expected
                if good { ok += 1 }
                let mark = m.score >= CommandLibrary.confidentScore ? "✓" : "?"
                let b = m.bindings.keys.sorted().map { "\($0)=\(m.bindings[$0]?.display ?? "")" }.joined(separator: ", ")
                print("\(good ? mark : "✗") «\(line)» → \(m.command.id) [\(String(format: "%.2f", m.score))] {\(b)} \(String(format: "%.2f", ms)) мс"
                      + (good ? "" : "  ожидалось \(expected ?? "")")
                      + (verbose ? "  по шаблону «\(m.pattern)» ещё: \(m.runnerUps.joined(separator: ","))" : ""))
            } else {
                let legacy = router.route(line)
                print("✗ «\(line)» → нет совпадения" + (legacy.map { " (legacy: \($0.routeName))" } ?? "") + (expected.map { "  ожидалось \($0)" } ?? ""))
            }
        }
        print("Совпало с ожиданием: \(ok)/\(total)")
        if CommandLine.arguments.contains("--time"), !routeTimes.isEmpty {
            let sorted = routeTimes.sorted { $0.ms < $1.ms }
            func q(_ p: Double) -> Double { sorted[min(sorted.count - 1, Int(Double(sorted.count) * p))].ms }
            print(String(format: "Время router.route, мс: медиана %.2f · p75 %.2f · p90 %.2f · p95 %.2f · p99 %.2f · макс %.1f · сумма %.0f · n=%d",
                         q(0.5), q(0.75), q(0.9), q(0.95), q(0.99), (sorted.last?.ms ?? 0), sorted.reduce(0) { $0 + $1.ms }, sorted.count))
            for t in sorted.suffix(25).reversed() { print(String(format: "  %7.1f мс  «%@»", t.ms, t.phrase)) }
        }
    }
}
