import Foundation
import Testing
@testable import SkyDriveCore

/// A moment in a fixed zone, so the tests do not depend on where they run.
private let utc = TimeZone(identifier: "UTC") ?? .gmt
private func day(_ y: Int, _ m: Int, _ d: Int, hour: Int = 12) -> Date {
    var cal = Calendar(identifier: .gregorian)
    cal.timeZone = utc
    return cal.date(from: DateComponents(year: y, month: m, day: d, hour: hour)) ?? Date(timeIntervalSince1970: 0)
}

@Suite("File names: dates, unique names, answers")
struct FileNamingTests {
    @Test("the date prefix is the creation day in the given zone")
    func datePrefix() {
        #expect(FileNaming.isoDay(day(2026, 12, 21), timeZone: utc) == "2026-12-21")
        #expect(FileNaming.isoDay(day(2026, 1, 5), timeZone: utc) == "2026-01-05")
        // the same moment is another day in Tokyo: 23:30 UTC on the 21st is the 22nd there
        let tokyo = TimeZone(identifier: "Asia/Tokyo") ?? utc
        #expect(FileNaming.isoDay(day(2026, 12, 21, hour: 23), timeZone: utc) == "2026-12-21")
        #expect(FileNaming.isoDay(day(2026, 12, 21, hour: 23), timeZone: tokyo) == "2026-12-22")
        #expect(FileNaming.datePrefixedName("фото.jpg", created: day(2026, 12, 21), timeZone: utc) == "2026-12-21 фото.jpg")
        #expect(FileNaming.datePrefixedName("Docs", created: day(2026, 12, 21), timeZone: utc) == "2026-12-21 Docs")
    }

    @Test("a name that already has a date, and a hidden file, are left alone")
    func alreadyDated() {
        let d = day(2026, 12, 21)
        for name in ["2025-03-04 отчёт.pdf", "2025-03-04_отчёт.pdf", "2025-03-04-отчёт", "2025-03-04.pdf", "2025-03-04", ".bashrc", ""] {
            #expect(FileNaming.datePrefixedName(name, created: d, timeZone: utc) == nil, "«\(name)»")
        }
        // not a date: too short, wrong separators, a longer number
        for name in ["2025-3-4 a.txt", "2025/03/04 a.txt", "20250304 a.txt", "2025-03-041.txt", "IMG_2025-03-04.jpg"] {
            #expect(FileNaming.datePrefixedName(name, created: d, timeZone: utc) != nil, "«\(name)»")
        }
    }

    @Test("unique names count up before the extension; a double extension stays whole")
    func unique() {
        #expect(FileNaming.uniqueName("a.pdf") { _ in false } == "a.pdf")
        #expect(FileNaming.uniqueName("a.pdf") { $0 == "a.pdf" } == "a 2.pdf")
        #expect(FileNaming.uniqueName("a.pdf") { ["a.pdf", "a 2.pdf", "a 3.pdf"].contains($0) } == "a 4.pdf")
        #expect(FileNaming.uniqueName("Docs") { $0 == "Docs" } == "Docs 2")
        #expect(FileNaming.uniqueName("archive.tar.gz") { $0 == "archive.tar.gz" } == "archive 2.tar.gz")
        #expect(FileNaming.uniqueName(".env") { $0 == ".env" } == ".env 2")
        #expect(FileNaming.split("archive.tar.gz") == ("archive", "tar.gz"))
        #expect(FileNaming.split("отчёт.final.pdf") == ("отчёт.final", "pdf"))
        #expect(FileNaming.split("Docs") == ("Docs", ""))
    }

    @Test("the rename plan gives every file its own date and never the same name twice")
    func renamePlan() {
        let items: [(path: String, created: Date)] = [
            (path: "/t/a.jpg", created: day(2026, 12, 21)),
            (path: "/t/b.jpg", created: day(2025, 1, 2)),
            (path: "/u/a.jpg", created: day(2026, 12, 21)),           // another folder: its own name
            (path: "/t/2024-05-05 c.jpg", created: day(2026, 12, 21)),  // already dated
            (path: "/t/.hidden", created: day(2026, 12, 21)),
        ]
        let plan = FileNaming.renamePlan(items, timeZone: utc) { _ in false }
        #expect(plan.renames == [
            .init(from: "/t/a.jpg", to: "/t/2026-12-21 a.jpg"),
            .init(from: "/t/b.jpg", to: "/t/2025-01-02 b.jpg"),
            .init(from: "/u/a.jpg", to: "/u/2026-12-21 a.jpg"),
        ])
        #expect(plan.skipped == ["2024-05-05 c.jpg", ".hidden"])
    }

    @Test("a new name that is taken on the disk or by another file of the list gets a number")
    func renameCollisions() {
        let items: [(path: String, created: Date)] = [
            (path: "/t/a.jpg", created: day(2026, 12, 21)),
            (path: "/t/A.jpg", created: day(2026, 12, 21)),     // the same name in another case: one file on a case-insensitive disk
        ]
        let onDisk: Set<String> = ["/t/2026-12-21 a.jpg"]       // lowercase: the disk does not tell «a» from «A»
        let plan = FileNaming.renamePlan(items, timeZone: utc) { onDisk.contains($0.lowercased()) }
        #expect(plan.renames.map(\.to) == ["/t/2026-12-21 a 2.jpg", "/t/2026-12-21 A 3.jpg"])
        #expect(Set(plan.renames.map { $0.to.lowercased() }).count == 2)
    }

    @Test("the list of paths drops blanks and repeats and keeps the order")
    func pathList() {
        #expect(FileNaming.paths(from: "/a/b.pdf\n\n /a/c.pdf \n/a/b.pdf\n") == ["/a/b.pdf", "/a/c.pdf"])
        #expect(FileNaming.paths(from: "").isEmpty)
        #expect(FileNaming.naturalOrder(["/x/файл 10.pdf", "/x/Файл 2.pdf", "/x/файл 1.pdf"]) == ["/x/файл 1.pdf", "/x/Файл 2.pdf", "/x/файл 10.pdf"])
    }

    @Test("image formats are parsed from words people say; only pictures are converted")
    func images() {
        #expect(FileNaming.ImageFormat.parse("PNG") == .png)
        #expect(FileNaming.ImageFormat.parse("jpg") == .jpeg)
        #expect(FileNaming.ImageFormat.parse("джипег") == .jpeg)
        #expect(FileNaming.ImageFormat.parse("вебп") == .webp)
        #expect(FileNaming.ImageFormat.parse("tiff") == nil)
        #expect(FileNaming.ImageFormat.jpeg.fileExtension == "jpg")
        #expect(FileNaming.isImage("/x/фото.HEIC"))
        #expect(FileNaming.isImage("/x/a.png"))
        #expect(!FileNaming.isImage("/x/a.pdf"))
        #expect(!FileNaming.isImage("/x/Docs"))
        #expect(FileNaming.isAlready(.jpeg, "/x/a.JPEG"))
        #expect(!FileNaming.isAlready(.png, "/x/a.jpg"))
        #expect(FileNaming.convertedName("фото.heic", to: .png) == "фото.png")
        #expect(FileNaming.convertedName("a.b.png", to: .jpeg) == "a.b.jpg")
        #expect(FileNaming.convertedName("без расширения", to: .webp) == "без расширения.webp")
    }

    @Test("archive and merged names")
    func archives() {
        #expect(FileNaming.archiveName(for: ["Docs"]) == "Docs.zip")
        #expect(FileNaming.archiveName(for: ["report.pdf"]) == "report.zip")
        #expect(FileNaming.archiveName(for: ["a.txt", "b.txt"]) == "Архив.zip")
        #expect(FileNaming.archiveName(for: []) == "Архив.zip")
        #expect(FileNaming.mergedPDFName == "Объединённый.pdf")
        #expect(FileNaming.uniqueName(FileNaming.mergedPDFName) { $0 == "Объединённый.pdf" } == "Объединённый 2.pdf")
        #expect(FileNaming.isPDF("/x/A.PDF"))
        #expect(!FileNaming.isPDF("/x/a.pdf.txt"))
    }

    @Test("the answers count in Russian")
    func answers() {
        #expect(FileNaming.count(1, "файл", "файла", "файлов") == "1 файл")
        #expect(FileNaming.count(3, "файл", "файла", "файлов") == "3 файла")
        #expect(FileNaming.count(11, "файл", "файла", "файлов") == "11 файлов")
        #expect(FileNaming.count(22, "файл", "файла", "файлов") == "22 файла")
        #expect(FileNaming.mergeSummary(pdfs: 3, into: "Объединённый.pdf", unreadable: []) == "Объединено 3 PDF в «Объединённый.pdf»")
        #expect(FileNaming.mergeSummary(pdfs: 2, into: "Объединённый 2.pdf", unreadable: ["x.pdf"]).hasSuffix("Не открылись: x.pdf"))
        #expect(FileNaming.renameSummary(done: 3, skipped: 0, failed: []) == "Переименовано по дате: 3 файла")
        #expect(FileNaming.renameSummary(done: 0, skipped: 2, failed: []).hasPrefix("Переименовывать нечего"))
        #expect(FileNaming.convertSummary(done: 2, format: .png, notImages: 1, already: 0, failed: []) == "Конвертировано 2 картинки в PNG (не картинки: 1)")
        #expect(FileNaming.archiveSummary(items: 1, into: "a.zip") == "Сжато в «a.zip»")
        #expect(FileNaming.archiveSummary(items: 5, into: "Архив.zip") == "Сжато 5 объектов в «Архив.zip»")
    }
}
