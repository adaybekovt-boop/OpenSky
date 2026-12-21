import Foundation

/// «найди PDF про отпуск за неделю»: one Spotlight index query instead of walking folders.
public enum SpotlightQuery {
    /// Content types by the words a user or a model uses for them.
    static let kinds: [(words: [String], tree: String)] = [
        (["pdf", "пдф"], "com.adobe.pdf"),
        (["image", "images", "picture", "photo", "картинка", "картинки", "изображение", "фото", "фотография", "скриншот"], "public.image"),
        (["video", "movie", "видео", "фильм", "ролик"], "public.movie"),
        (["audio", "music", "song", "аудио", "музыка", "песня", "трек"], "public.audio"),
        (["presentation", "slides", "презентация", "слайды"], "public.presentation"),
        (["spreadsheet", "table", "таблица", "excel"], "public.spreadsheet"),
        (["text", "текст", "txt", "markdown"], "public.text"),
        (["document", "doc", "документ", "word"], "public.composite-content"),
        (["archive", "zip", "архив"], "public.archive"),
        (["folder", "directory", "папка"], "public.folder"),
        (["app", "application", "приложение", "программа"], "com.apple.application"),
    ]

    static func tree(for kind: String?) -> String? {
        guard let k = kind?.lowercased().trimmingCharacters(in: .whitespaces), !k.isEmpty else { return nil }
        if k.contains(".") { return k }                 // already a UTI
        return kinds.first { $0.words.contains(k) }?.tree
    }

    /// A value inside a Spotlight string literal: quotes, backslashes and wildcards are escaped.
    static func escape(_ s: String) -> String {
        var out = ""
        for ch in s {
            switch ch {
            case "\\": out += "\\\\"
            case "\"": out += "\\\""
            case "*": out += "\\*"
            case "\n", "\r", "\t": out += " "
            default: out.append(ch)
            }
        }
        return out
    }

    /// The query string for `mdfind`: every word in the name (case and diacritics ignored), the kind, the age.
    public static func build(query: String, kind: String? = nil, recentDays: Int? = nil) -> String? {
        var parts: [String] = []
        let words = query.split(whereSeparator: { $0.isWhitespace }).map(String.init).filter { !$0.isEmpty }.prefix(6)
        for w in words { parts.append("kMDItemDisplayName == \"*\(escape(w))*\"cd") }
        if let t = tree(for: kind) { parts.append("kMDItemContentTypeTree == \"\(escape(t))\"") }
        if let d = recentDays, d > 0 { parts.append("kMDItemFSContentChangeDate >= $time.today(-\(min(d, 3650)))") }
        return parts.isEmpty ? nil : parts.joined(separator: " && ")
    }

    /// `mdfind` arguments; `folder` narrows the search (`~` is the home folder).
    public static func arguments(query: String, kind: String? = nil, folder: String? = nil, recentDays: Int? = nil, home: String) -> [String]? {
        guard let q = build(query: query, kind: kind, recentDays: recentDays) else { return nil }
        var args: [String] = []
        if let f = folder?.trimmingCharacters(in: .whitespaces), !f.isEmpty {
            let path = f == "~" ? home : (f.hasPrefix("~/") ? home + String(f.dropFirst(1)) : f)
            args += ["-onlyin", path]
        }
        return args + [q]
    }

    /// The paths `mdfind` printed, without system and library noise, at most `limit`, home shown as «~».
    public static func results(_ output: String, home: String, limit: Int = 15) -> [String] {
        let noise = ["/Library/Caches/", "/.Trash/", "/Library/Containers/", "/Library/Application Support/", "/private/", "/System/"]
        var out: [String] = []
        for line in output.split(whereSeparator: \.isNewline) {
            let p = String(line)
            guard !p.isEmpty, !noise.contains(where: { p.contains($0) }) else { continue }
            out.append(p.hasPrefix(home + "/") ? "~" + p.dropFirst(home.count) : p)
            if out.count >= limit { break }
        }
        return out
    }
}
