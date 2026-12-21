import Foundation

/// What the person is told before the app restarts into a new version: the first few changes, in plain words.
public enum ReleaseNotes {
    /// Lines of the release notes («- Поправил громкость», «* Fixed…», «## Что нового») without list marks and headings.
    public static func changes(_ notes: String, limit: Int = 3) -> [String] {
        var out: [String] = []
        for raw in notes.split(whereSeparator: \.isNewline) {
            var line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("#") || line.hasPrefix("```") || line.isEmpty { continue }
            while let first = line.first, "-*•+ ".contains(first) { line.removeFirst() }
            line = line.trimmingCharacters(in: .whitespaces)
            // A checksum line or a bare link says nothing to a person.
            if line.isEmpty || line.lowercased().hasPrefix("sha") || line.hasPrefix("http") { continue }
            out.append(line.count > 90 ? String(line.prefix(90)) + "…" : line)
            if out.count >= limit { break }
        }
        return out
    }

    /// «Обновление 0.2.0: Поправил громкость; Добавил сценарии». Without notes, only the version.
    public static func announcement(version: String, notes: String) -> String {
        let list = changes(notes)
        return list.isEmpty ? "Обновление \(version) готово" : "Обновление \(version): " + list.joined(separator: "; ")
    }
}
