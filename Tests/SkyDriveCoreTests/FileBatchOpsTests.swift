import AppKit
import Foundation
import ImageIO
import PDFKit
import Testing
@testable import SkyDriveCore

/// The file commands on a Finder selection, run on a temporary folder through their `paths` argument: no Finder, no model.
@Suite("Files: rename by date, convert pictures, merge PDFs, archive")
struct FileBatchOpsTests {
    // MARK: fixtures

    private func makeFolder() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("skydrive-files-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func context() -> ExecContext {
        ExecContext(catalog: AppCatalog(entries: []),
                    hands: HandSet(url: URLWorkspaceHand(), script: ScriptHand(), ax: AccessibilityHand()))
    }

    private func touch(_ dir: URL, _ name: String, text: String = "x", created: Date? = nil) throws -> String {
        let url = dir.appendingPathComponent(name)
        try text.write(to: url, atomically: true, encoding: .utf8)
        if let created { try FileManager.default.setAttributes([.creationDate: created], ofItemAtPath: url.path) }
        return url.path
    }

    /// A small picture with an alpha channel, written as PNG.
    private func makePNG(_ dir: URL, _ name: String, width: Int = 8, height: Int = 4) throws -> String {
        let path = dir.appendingPathComponent(name).path
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let ctx = try #require(CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                         bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width / 2, height: height))
        let image = try #require(ctx.makeImage())
        let dest = try #require(CGImageDestinationCreateWithURL(URL(fileURLWithPath: path) as CFURL, "public.png" as CFString, 1, nil))
        CGImageDestinationAddImage(dest, image, nil)
        #expect(CGImageDestinationFinalize(dest))
        return path
    }

    private func makePDF(_ dir: URL, _ name: String, pages: Int) throws -> String {
        let path = dir.appendingPathComponent(name).path
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let ctx = try #require(CGContext(URL(fileURLWithPath: path) as CFURL, mediaBox: &box, nil))
        for _ in 0..<pages {
            ctx.beginPDFPage(nil)
            ctx.setFillColor(red: 0, green: 0, blue: 1, alpha: 1)
            ctx.fill(box.insetBy(dx: 20, dy: 20))
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return path
    }

    private func names(_ dir: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? []).sorted()
    }

    private func imageType(_ path: String) -> String? {
        guard let source = CGImageSourceCreateWithURL(URL(fileURLWithPath: path) as CFURL, nil),
              let type = CGImageSourceGetType(source) else { return nil }
        return type as String
    }

    /// The text of the failure a step ends with; nil when it succeeds.
    private func failure(_ op: OpCall) async -> String? {
        do {
            _ = try await FileOps().perform(op, context: context())
            return nil
        } catch HandError.actionFailed(let why) {
            return why
        } catch {
            return "\(error)"
        }
    }

    // MARK: rename by date

    @Test("each file gets the day it was created as a prefix; «отмени» gives the old names back; a second run changes nothing")
    func renameByDate() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let older = Date(timeIntervalSince1970: 1_741_089_600)      // 2025-03-04 12:00 UTC
        let newer = Date(timeIntervalSince1970: 1_766_318_400)      // 2025-12-21 12:00 UTC
        let a = try touch(dir, "фото.jpg", created: older)
        let b = try touch(dir, "scan.pdf", created: newer)
        let dayA = FileNaming.isoDay(older), dayB = FileNaming.isoDay(newer)
        let op = OpCall("fs.rename_by_date", ["paths": [a, b].joined(separator: "\n")])
        let r = try await FileOps().perform(op, context: context())
        #expect(names(dir) == ["\(dayA) фото.jpg", "\(dayB) scan.pdf"].sorted())
        #expect(r.reply == "Переименовано по дате: 2 файла")
        #expect(r.tier == .urlAndWorkspace)

        // taken back
        let undo = try #require(r.undo)
        #expect(undo.inverse.first?.name == "fs.restore")
        for call in undo.inverse { _ = try await FileOps().perform(call, context: context()) }
        #expect(names(dir) == ["scan.pdf", "фото.jpg"])

        // renamed again, then once more: nothing is dated twice
        _ = try await FileOps().perform(op, context: context())
        let datedA = dir.appendingPathComponent("\(dayA) фото.jpg").path, datedB = dir.appendingPathComponent("\(dayB) scan.pdf").path
        let again = try await FileOps().perform(OpCall("fs.rename_by_date", ["paths": [datedA, datedB].joined(separator: "\n")]), context: context())
        #expect(names(dir) == ["\(dayA) фото.jpg", "\(dayB) scan.pdf"].sorted())
        #expect(again.undo == nil)
        #expect(again.reply?.hasPrefix("Переименовывать нечего") == true)
    }

    @Test("a dated name that is already taken gets a number, and two files with one name never end up with the same one")
    func renameCollision() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let when = Date(timeIntervalSince1970: 1_741_089_600)
        let day = FileNaming.isoDay(when)
        _ = try touch(dir, "\(day) a.txt", text: "уже здесь")
        let a = try touch(dir, "a.txt", text: "новый", created: when)
        _ = try await FileOps().perform(OpCall("fs.rename_by_date", ["paths": a]), context: context())
        #expect(names(dir) == ["\(day) a 2.txt", "\(day) a.txt"])
        let kept = try String(contentsOf: dir.appendingPathComponent("\(day) a.txt"), encoding: .utf8)
        #expect(kept == "уже здесь")
    }

    // MARK: convert pictures

    @Test("a PNG becomes a JPEG next to it, the original stays, the result is a real JPEG; «отмени» puts it in the Trash")
    func convertToJPEG() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = try makePNG(dir, "снимок.png")
        let notes = try touch(dir, "заметки.txt")
        let r = try await FileOps().perform(OpCall("fs.convert_images", ["format": "jpeg", "paths": [png, notes].joined(separator: "\n")]), context: context())
        #expect(names(dir) == ["заметки.txt", "снимок.jpg", "снимок.png"])
        #expect(imageType(dir.appendingPathComponent("снимок.jpg").path) == "public.jpeg")
        #expect(r.reply == "Конвертировано 1 картинка в JPEG (не картинки: 1)")

        // the same again: the name is taken, so the second one is numbered
        _ = try await FileOps().perform(OpCall("fs.convert_images", ["format": "jpg", "paths": png]), context: context())
        #expect(names(dir).contains("снимок 2.jpg"))

        let undo = try #require(r.undo)
        #expect(undo.inverse.first?.name == "fs.trash_paths")
        for call in undo.inverse { _ = try await FileOps().perform(call, context: context()) }
        #expect(!names(dir).contains("снимок.jpg"))
        #expect(names(dir).contains("снимок.png"))
    }

    @Test("PNG from JPEG works, a picture already in the format is not touched, and no pictures is a clear answer")
    func convertToPNGAndRefusals() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = try makePNG(dir, "a.png")
        _ = try await FileOps().perform(OpCall("fs.convert_images", ["format": "jpeg", "paths": png]), context: context())
        let jpg = dir.appendingPathComponent("a.jpg").path
        _ = try await FileOps().perform(OpCall("fs.convert_images", ["format": "png", "paths": jpg]), context: context())
        #expect(imageType(dir.appendingPathComponent("a 2.png").path) == "public.png")

        let already = await failure(OpCall("fs.convert_images", ["format": "png", "paths": png]))
        #expect(already == "Выбранные картинки уже в PNG")
        let text = try touch(dir, "t.txt")
        let noPictures = await failure(OpCall("fs.convert_images", ["format": "png", "paths": text]))
        #expect(noPictures == "Среди выбранного нет картинок")
    }

    @Test("WebP is written when this macOS can write it, and otherwise the answer says so")
    func webP() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let png = try makePNG(dir, "w.png")
        let call = OpCall("fs.convert_images", ["format": "webp", "paths": png])
        if FileOps.canWrite(.webp) {
            _ = try await FileOps().perform(call, context: context())
            #expect(names(dir).contains("w.webp"))
        } else {
            do {
                _ = try await FileOps().perform(call, context: context())
                Issue.record("WebP cannot be written here, but nothing was said")
            } catch let error as HandError {
                guard case .actionFailed(let why) = error else { Issue.record("wrong error \(error)"); return }
                #expect(why.contains("WebP"))
            }
            #expect(names(dir) == ["w.png"])
        }
    }

    // MARK: merge PDFs

    @Test("PDFs are joined in the order given, the file is named «Объединённый.pdf», then «Объединённый 2.pdf»; «отмени» removes it")
    func mergePDFs() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makePDF(dir, "a.pdf", pages: 2)
        let b = try makePDF(dir, "b.pdf", pages: 3)
        let r = try await FileOps().perform(OpCall("fs.merge_pdfs", ["paths": [a, b].joined(separator: "\n")]), context: context())
        #expect(r.reply == "Объединено 2 PDF в «Объединённый.pdf»")
        let merged = try #require(PDFDocument(url: dir.appendingPathComponent("Объединённый.pdf")))
        #expect(merged.pageCount == 5)
        // the sources are untouched
        #expect(PDFDocument(url: URL(fileURLWithPath: a))?.pageCount == 2)

        let second = try await FileOps().perform(OpCall("fs.merge_pdfs", ["paths": [b, a].joined(separator: "\n")]), context: context())
        #expect(second.reply == "Объединено 2 PDF в «Объединённый 2.pdf»")
        #expect(names(dir).contains("Объединённый 2.pdf"))

        let undo = try #require(r.undo)
        for call in undo.inverse { _ = try await FileOps().perform(call, context: context()) }
        #expect(!names(dir).contains("Объединённый.pdf"))
        #expect(names(dir).contains("Объединённый 2.pdf"))
    }

    @Test("one PDF or none is a plain answer, not a file")
    func mergeRefusals() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try makePDF(dir, "a.pdf", pages: 1)
        let t = try touch(dir, "t.txt")
        let one = await failure(OpCall("fs.merge_pdfs", ["paths": [a, t].joined(separator: "\n")]))
        #expect(one == "Чтобы объединить, нужно хотя бы два PDF")
        let none = await failure(OpCall("fs.merge_pdfs", ["paths": t]))
        #expect(none == "Среди выбранного нет PDF")
        #expect(names(dir) == ["a.pdf", "t.txt"])
    }

    // MARK: archive

    @Test("every selected item goes into one archive, which is never written over an existing one")
    func archiveAll() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = try touch(dir, "one.txt")
        let b = try touch(dir, "two.txt")
        let c = try touch(dir, "three.txt")
        let r = try await FileOps().perform(OpCall("fs.compress_selected", ["paths": [a, b, c].joined(separator: "\n")]), context: context())
        #expect(r.reply == "Сжато 3 объекта в «Архив.zip»")
        let listing = try await SystemOps.runProcess("/usr/bin/unzip", ["-l", dir.appendingPathComponent("Архив.zip").path])
        #expect(listing.status == 0)
        for name in ["one.txt", "two.txt", "three.txt"] { #expect(listing.stdout.contains(name), "в архиве нет \(name)") }

        let again = try await FileOps().perform(OpCall("fs.compress_selected", ["paths": [a, b].joined(separator: "\n")]), context: context())
        #expect(again.reply == "Сжато 2 объекта в «Архив 2.zip»")
        #expect(names(dir).contains("Архив.zip") && names(dir).contains("Архив 2.zip"))

        // one item keeps its own name; a second archive of it is numbered
        _ = try await FileOps().perform(OpCall("fs.compress_selected", ["paths": a]), context: context())
        let single = try await FileOps().perform(OpCall("fs.compress_selected", ["paths": a]), context: context())
        #expect(single.reply == "Сжато в «one 2.zip»")
        #expect(names(dir).contains("one.zip"))

        let undo = try #require(r.undo)
        for call in undo.inverse { _ = try await FileOps().perform(call, context: context()) }
        #expect(!names(dir).contains("Архив.zip"))
    }

    @Test("taking back a file that is already gone is not an error, and a missing list is")
    func trashPaths() async throws {
        let dir = try makeFolder()
        defer { try? FileManager.default.removeItem(at: dir) }
        let gone = dir.appendingPathComponent("нет.txt").path
        let r = try await FileOps().perform(OpCall("fs.trash_paths", ["paths": gone]), context: context())
        #expect(r.summary == "Этих файлов уже нет")
        let empty = await failure(OpCall("fs.trash_paths", [:]))
        #expect(empty == "Нечего убирать")
    }

    @Test("the ops are registered, take the Finder selection with a script and an explicit list without one")
    func registration() {
        let ops = FileOps()
        for name in ["fs.rename_by_date", "fs.convert_images", "fs.merge_pdfs", "fs.trash_paths", "fs.compress_selected"] {
            #expect(ops.ops.contains(name))
            #expect(OpRegistry.allKnownOps.contains(name))
        }
        #expect(ops.tier(of: OpCall("fs.merge_pdfs")) == .appScript)
        #expect(ops.tier(of: OpCall("fs.merge_pdfs", ["paths": "/a.pdf"])) == .urlAndWorkspace)
    }

    // MARK: phrases

    @Test("phrases reach the new commands with the real router")
    func phrases() throws {
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        #expect(library.issues.isEmpty, "\(library.issues)")
        let router = CommandRouter(catalog: AppCatalog(entries: []), library: library)
        let cases: [(String, String, [String: String])] = [
            ("переименуй по дате", "fs.rename_by_date", [:]),
            ("переименуй выбранные файлы по дате создания", "fs.rename_by_date", [:]),
            ("добавь дату в начало имени файлов", "fs.rename_by_date", [:]),
            ("rename these files by date", "fs.rename_by_date", [:]),
            ("конвертируй картинки в PNG", "fs.convert_images", ["format": "png"]),
            ("конвертируй фото в джипег", "fs.convert_images", ["format": "jpeg"]),
            ("конвертируй выбранные картинки в WebP", "fs.convert_images", ["format": "webp"]),
            ("перегони heic в jpg", "fs.convert_images", ["format": "jpeg"]),
            ("convert these images to PNG", "fs.convert_images", ["format": "png"]),
            ("объедини эти PDF", "fs.merge_pdfs", [:]),
            ("склей эти пдф в один", "fs.merge_pdfs", [:]),
            ("merge these pdfs into one", "fs.merge_pdfs", [:]),
            ("сожми в архив", "fs.compress_selected", [:]),
            ("заархивируй всё выбранное", "fs.compress_selected", [:]),
        ]
        for (phrase, op, args) in cases {
            let plan = router.route(phrase)
            var found: OpCall?
            for step in plan?.steps ?? [] { if case .op(let c) = step.action, c.name == op { found = c } }
            #expect(found != nil, "«\(phrase)» → \(plan?.routeName ?? "nil"), ожидалась \(op)")
            for (k, v) in args { #expect(found?.args[k] == v, "«\(phrase)»: \(k) = \(found?.args[k] ?? "nil")") }
        }
        // a rename to a given name is still a rename to that name, and units are still units
        #expect(router.route("переименуй это в Договор")?.commandID == "fs.rename_selected")
        #expect(router.route("конвертируй 5 километров в мили")?.commandID == "convert.unit")
    }
}
