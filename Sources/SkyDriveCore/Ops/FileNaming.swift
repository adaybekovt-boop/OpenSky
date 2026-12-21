import Foundation

/// Names, dates and unique names for the file commands that work on a Finder selection
/// («переименуй по дате», «конвертируй в PNG», «объедини PDF», «сожми в архив»).
/// Pure functions: no AppKit and no disk; the caller says which names are taken.
public enum FileNaming {
    // MARK: lists of paths

    /// The `paths` argument of the file operations: one path per line. Blank lines and repeats are dropped, order is kept.
    public static func paths(from raw: String) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for line in raw.split(whereSeparator: \.isNewline) {
            let p = line.trimmingCharacters(in: .whitespaces)
            guard !p.isEmpty, seen.insert(p).inserted else { continue }
            out.append(p)
        }
        return out
    }

    /// Names the way a person counts: «файл 2» before «файл 10», case and accents ignored. Used for what Finder selected,
    /// whose order is not promised.
    public static func naturalOrder(_ paths: [String]) -> [String] {
        paths.enumerated().sorted { a, b in
            let x = lastComponent(a.element), y = lastComponent(b.element)
            let c = x.compare(y, options: [.numeric, .caseInsensitive, .diacriticInsensitive])
            if c == .orderedSame { return a.offset < b.offset }
            return c == .orderedAscending
        }.map(\.element)
    }

    public static func lastComponent(_ path: String) -> String {
        (path as NSString).lastPathComponent
    }

    public static func directory(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    public static func join(_ dir: String, _ name: String) -> String {
        (dir as NSString).appendingPathComponent(name)
    }

    // MARK: names and extensions

    /// «report.pdf» → («report», «pdf»); «archive.tar.gz» → («archive», «tar.gz»); «.bashrc» and «Docs» have no extension.
    public static func split(_ name: String) -> (stem: String, ext: String) {
        let ns = name as NSString
        let ext = ns.pathExtension
        guard !ext.isEmpty else { return (name, "") }
        let stem = ns.deletingPathExtension
        let compound = stem as NSString
        if compound.pathExtension.lowercased() == "tar", !compound.deletingPathExtension.isEmpty {
            return (compound.deletingPathExtension, "tar." + ext)
        }
        return (stem, ext)
    }

    /// The first name that is free: «report.pdf», then «report 2.pdf», «report 3.pdf» …
    /// `taken` is asked with the full candidate name (the caller adds the folder and compares as its file system does).
    public static func uniqueName(_ name: String, taken: (String) -> Bool) -> String {
        if !taken(name) { return name }
        let (stem, ext) = split(name)
        var n = 2
        while n < 10_000 {
            let candidate = ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"
            if !taken(candidate) { return candidate }
            n += 1
        }
        return "\(stem) \(UUID().uuidString.prefix(8))" + (ext.isEmpty ? "" : ".\(ext)")
    }

    // MARK: rename by date

    /// «2026-12-21»: the day in the given time zone.
    public static func isoDay(_ date: Date, timeZone: TimeZone = .current) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        let c = cal.dateComponents([.year, .month, .day], from: date)
        func pad(_ n: Int, _ width: Int) -> String {
            let digits = String(max(0, n))
            return String(repeating: "0", count: max(0, width - digits.count)) + digits
        }
        return "\(pad(c.year ?? 1970, 4))-\(pad(c.month ?? 1, 2))-\(pad(c.day ?? 1, 2))"
    }

    /// True when the name already begins with a date prefix («2026-12-21 отчёт», «2026-12-21_отчёт», «2026-12-21.pdf»).
    public static func hasDatePrefix(_ name: String) -> Bool {
        let chars = Array(name)
        guard chars.count >= 10 else { return false }
        for (i, c) in chars.prefix(10).enumerated() {
            if i == 4 || i == 7 {
                if c != "-" { return false }
            } else if !(c.isASCII && c.isNumber) { return false }
        }
        if chars.count == 10 { return true }
        return [" ", "_", "-", "."].contains(chars[10])
    }

    /// «фото.jpg» + 21 Dec 2026 → «2026-12-21 фото.jpg». nil when nothing should change: a hidden file, or a name that already begins with a date.
    public static func datePrefixedName(_ name: String, created: Date, timeZone: TimeZone = .current) -> String? {
        guard !name.isEmpty, !name.hasPrefix("."), !hasDatePrefix(name) else { return nil }
        return isoDay(created, timeZone: timeZone) + " " + name
    }

    public struct Rename: Sendable, Equatable {
        public let from: String
        public let to: String
        public init(from: String, to: String) { self.from = from; self.to = to }
    }

    /// What «переименуй по дате» does to a list of files, each by its own creation date. A new name that is already
    /// on the disk, or that another file of the list gets, becomes «… 2». `exists` answers for full paths.
    /// `skipped` holds the names that need nothing (already dated, hidden).
    public static func renamePlan(_ items: [(path: String, created: Date)], timeZone: TimeZone = .current,
                                  exists: (String) -> Bool) -> (renames: [Rename], skipped: [String]) {
        var claimed = Set<String>()                  // lowercased target paths already given out in this run
        var renames: [Rename] = []
        var skipped: [String] = []
        for item in items {
            let name = lastComponent(item.path)
            guard let dated = datePrefixedName(name, created: item.created, timeZone: timeZone) else { skipped.append(name); continue }
            let dir = directory(of: item.path)
            let unique = uniqueName(dated) { candidate in
                let full = join(dir, candidate)
                return exists(full) || claimed.contains(full.lowercased())
            }
            let target = join(dir, unique)
            claimed.insert(target.lowercased())
            renames.append(Rename(from: item.path, to: target))
        }
        return (renames, skipped)
    }

    // MARK: images

    public enum ImageFormat: String, Sendable, CaseIterable {
        case png, jpeg, webp

        /// File extension of the result.
        public var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
        /// Uniform type identifier for ImageIO.
        public var uti: String {
            switch self {
            case .png: return "public.png"
            case .jpeg: return "public.jpeg"
            case .webp: return "org.webmproject.webp"
            }
        }
        public var title: String {
            switch self {
            case .png: return "PNG"
            case .jpeg: return "JPEG"
            case .webp: return "WebP"
            }
        }

        /// «png», «jpg», «JPEG», «вебп»: what the op argument or the spoken value may be.
        public static func parse(_ raw: String) -> ImageFormat? {
            switch raw.trimmingCharacters(in: .whitespaces).lowercased() {
            case "png", "пнг", "пинг": return .png
            case "jpeg", "jpg", "джейпег", "джипег", "джпег", "джпг", "жпег", "жпг": return .jpeg
            case "webp", "вебп", "вэбп", "веб п": return .webp
            default: return nil
            }
        }
    }

    /// Extensions of pictures that ImageIO reads.
    public static let imageExtensions: Set<String> = ["png", "jpg", "jpeg", "jpe", "heic", "heif", "tif", "tiff", "gif", "bmp", "webp", "jp2"]

    public static func isImage(_ path: String) -> Bool {
        imageExtensions.contains(split(lastComponent(path)).ext.lowercased())
    }

    /// True when a picture is already in this format (nothing to convert).
    public static func isAlready(_ format: ImageFormat, _ path: String) -> Bool {
        let ext = split(lastComponent(path)).ext.lowercased()
        switch format {
        case .png: return ext == "png"
        case .jpeg: return ext == "jpg" || ext == "jpeg" || ext == "jpe"
        case .webp: return ext == "webp"
        }
    }

    /// «фото.heic» → «фото.png» (the folder is the caller's business).
    public static func convertedName(_ name: String, to format: ImageFormat) -> String {
        split(name).stem + "." + format.fileExtension
    }

    // MARK: PDF and archives

    public static let mergedPDFName = "Объединённый.pdf"
    public static let multiArchiveName = "Архив.zip"

    public static func isPDF(_ path: String) -> Bool {
        split(lastComponent(path)).ext.lowercased() == "pdf"
    }

    /// One item is packed under its own name («Docs» → «Docs.zip», «report.pdf» → «report.zip»), several under «Архив.zip».
    public static func archiveName(for names: [String]) -> String {
        guard names.count == 1, let only = names.first else { return multiArchiveName }
        let stem = split(only).stem
        return (stem.isEmpty ? "Архив" : stem) + ".zip"
    }

    // MARK: words for the answers

    /// «1 файл», «2 файла», «5 файлов».
    public static func count(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let m10 = n % 10, m100 = n % 100
        let word: String
        if m10 == 1, m100 != 11 { word = one }
        else if (2...4).contains(m10), !(12...14).contains(m100) { word = few }
        else { word = many }
        return "\(n) \(word)"
    }

    static func names(_ list: [String], limit: Int = 3) -> String {
        let shown = list.prefix(limit).joined(separator: ", ")
        return list.count > limit ? shown + " и ещё \(list.count - limit)" : shown
    }

    public static func renameSummary(done: Int, skipped: Int, failed: [String]) -> String {
        var s = done > 0 ? "Переименовано по дате: \(count(done, "файл", "файла", "файлов"))" : "Переименовывать нечего"
        if skipped > 0 { s += done > 0 ? "; уже с датой или скрытых: \(skipped)" : ": у всех выбранных имя уже с датой или файл скрытый" }
        if !failed.isEmpty { s += ". Не удалось: \(names(failed))" }
        return s
    }

    public static func convertSummary(done: Int, format: ImageFormat, notImages: Int, already: Int, failed: [String]) -> String {
        var s = "Конвертировано \(count(done, "картинка", "картинки", "картинок")) в \(format.title)"
        var notes: [String] = []
        if already > 0 { notes.append("уже \(format.title): \(already)") }
        if notImages > 0 { notes.append("не картинки: \(notImages)") }
        if !notes.isEmpty { s += " (" + notes.joined(separator: ", ") + ")" }
        if !failed.isEmpty { s += ". Не удалось: \(names(failed))" }
        return s
    }

    public static func mergeSummary(pdfs: Int, into name: String, unreadable: [String]) -> String {
        var s = "Объединено \(pdfs) PDF в «\(name)»"
        if !unreadable.isEmpty { s += ". Не открылись: \(names(unreadable))" }
        return s
    }

    public static func archiveSummary(items: Int, into name: String) -> String {
        items == 1 ? "Сжато в «\(name)»" : "Сжато \(count(items, "объект", "объекта", "объектов")) в «\(name)»"
    }
}
