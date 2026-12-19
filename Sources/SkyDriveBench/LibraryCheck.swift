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
                let r = router.route(line)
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
                let b = m.bindings.keys.sorted().map { "\($0)=\(m.bindings[$0]!.display)" }.joined(separator: ", ")
                print("\(good ? mark : "✗") «\(line)» → \(m.command.id) [\(String(format: "%.2f", m.score))] {\(b)} \(String(format: "%.2f", ms)) мс"
                      + (good ? "" : "  ожидалось \(expected ?? "")")
                      + (verbose ? "  по шаблону «\(m.pattern)» ещё: \(m.runnerUps.joined(separator: ","))" : ""))
            } else {
                let legacy = router.route(line)
                print("✗ «\(line)» → нет совпадения" + (legacy != nil ? " (legacy: \(legacy!.routeName))" : "") + (expected != nil ? "  ожидалось \(expected!)" : ""))
            }
        }
        print("Совпало с ожиданием: \(ok)/\(total)")
    }
}
