import AppKit
import Foundation

struct FileOps: OperationHandler {
    let ops = ["fs.open_result",
        "fs.open_folder", "fs.open_named", "fs.reveal_named", "fs.latest", "fs.new_folder", "fs.new_file",
        "fs.trash_selected", "fs.trash_named", "fs.rename_selected", "fs.selection_info", "fs.copy_selected_path",
        "fs.front_folder", "fs.finder_new_window", "fs.compress_selected", "fs.eject", "fs.toggle_hidden",
        "fs.startup_disk", "fs.restore",
        // On the whole selection, without a model; each takes an optional `paths` (one per line) instead of the Finder selection.
        "fs.rename_by_date", "fs.convert_images", "fs.merge_pdfs", "fs.trash_paths",
    ]

    func tier(of op: OpCall) -> HandTier {
        switch op.name {
        case "fs.trash_selected", "fs.rename_selected", "fs.selection_info", "fs.copy_selected_path",
             "fs.front_folder", "fs.finder_new_window":
            return .appScript
        case "fs.compress_selected", "fs.rename_by_date", "fs.convert_images", "fs.merge_pdfs":
            return Self.batchTier(op)
        default:
            return .urlAndWorkspace
        }
    }

    // MARK: preflight

    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        switch op.name {
        case "fs.trash_named":
            let name = try OpArgs.string(op, "name")
            let hits = try await Self.find(name: name, kind: .any, limit: 5, roots: ctx.options.searchRoots)
            guard let best = hits.first else { return .refuse("Не нашёл «\(name)»") }
            await TrashCandidates.shared.remember(name: name, url: best.url)      // the step after the answer trashes this very file
            let exact = hits.filter { $0.rank >= 3 }
            if exact.count == 1, best.rank >= 3 { return .proceed }
            return .confirm(ConfirmationRequest(
                action: "Переместить в Корзину «\(best.url.lastPathComponent)»",
                detail: "Найдено несколько похожих", items: hits.map(\.url.path)
            ))
        case "fs.toggle_hidden":
            return .confirm(ConfirmationRequest(action: "Показать/скрыть скрытые файлы", detail: "Finder будет перезапущен"))
        default:
            return .proceed
        }
    }

    // MARK: perform

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let ws = NSWorkspace.shared
        switch op.name {
        case "fs.open_result":
            let url = URL(fileURLWithPath: try OpArgs.string(op, "path")).standardizedFileURL
            let home = FileManager.default.homeDirectoryForCurrentUser.path + "/"
            let docs = ["pdf","doc","docx","xls","xlsx","ppt","pptx","pages","numbers","key","txt","md","rtf","odt"]
            guard url.path.hasPrefix(home), url.resolvingSymlinksInPath().path == url.path,
                  docs.contains(url.pathExtension.lowercased()),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else {
                throw HandError.actionFailed("Не удалось проверить этот документ. Найди его заново.")
            }
            ctx.markFirst()
            guard ws.open(url) else { throw HandError.actionFailed("Документ не открылся.") }
            return HandActionResult(tier: .urlAndWorkspace, summary: "Открыто: " + url.lastPathComponent)
        case "fs.open_folder":
            let path = OpArgs.expandHome(try OpArgs.string(op, "path"))
            guard FileManager.default.fileExists(atPath: path) else { throw HandError.actionFailed("Папки нет: \(path)") }
            ctx.markFirst()
            let ok = ws.open(URL(fileURLWithPath: path))
            return HandActionResult(tier: .urlAndWorkspace, summary: ok ? "Открыта папка: \(op.args["display"] ?? path)" : "Не удалось открыть \(path)", visibleConfirmed: ok)

        case "fs.open_named", "fs.reveal_named":
            let name = try OpArgs.string(op, "name")
            let kind = Kind(rawValue: op.args["kind"] ?? "any") ?? .any
            let hits = try await Self.find(name: name, kind: kind, limit: 5, roots: ctx.options.searchRoots)
            guard let best = hits.first else { throw HandError.actionFailed("Не нашёл «\(name)»") }
            ctx.markFirst()
            if op.name == "fs.open_named" {
                guard ws.open(best.url) else { throw HandError.actionFailed("Не удалось открыть «\(best.url.lastPathComponent)»: нечем открыть этот файл") }
            } else { ws.activateFileViewerSelecting([best.url]) }
            return HandActionResult(tier: .urlAndWorkspace, summary: (op.name == "fs.open_named" ? "Открыто: " : "Показано: ") + best.url.lastPathComponent, detail: best.url.path)

        case "fs.latest":
            let which = op.args["where"] ?? "downloads"
            let action = op.args["action"] ?? "open"
            guard let url = Self.latestFile(in: which) else { throw HandError.actionFailed("Там пока ничего нет") }
            ctx.markFirst()
            if action == "reveal" { ws.activateFileViewerSelecting([url]) }
            else if !ws.open(url) { throw HandError.actionFailed("Не удалось открыть «\(url.lastPathComponent)»: нечем открыть этот файл") }
            return HandActionResult(tier: .urlAndWorkspace, summary: (action == "reveal" ? "Показано: " : "Открыто: ") + url.lastPathComponent, detail: url.path)

        case "fs.new_folder", "fs.new_file":
            let name = try OpArgs.string(op, "name").trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
            guard !name.isEmpty, !name.contains("/") else { throw HandError.actionFailed("Недопустимое имя") }
            let base = Self.directory(op.args["in"], ctx: ctx)
            var target = base.appendingPathComponent(op.name == "fs.new_file" && !name.contains(".") ? name + ".txt" : name)
            var n = 2
            while FileManager.default.fileExists(atPath: target.path) {
                let stem = target.deletingPathExtension().lastPathComponent
                let ext = target.pathExtension
                let candidate = ext.isEmpty ? "\(name) \(n)" : "\(stem.replacingOccurrences(of: " \(n - 1)", with: "")) \(n).\(ext)"
                target = base.appendingPathComponent(candidate)
                n += 1
            }
            ctx.markFirst()
            if op.name == "fs.new_folder" { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
            else { guard FileManager.default.createFile(atPath: target.path, contents: Data()) else { throw HandError.actionFailed("Не удалось создать файл") } }
            ws.activateFileViewerSelecting([target])
            return HandActionResult(tier: .urlAndWorkspace, summary: "Создано: \(target.lastPathComponent)", detail: target.path)

        case "fs.trash_named":
            let name = try OpArgs.string(op, "name")
            // The file the question was about, when it is still the same file at the same place; otherwise a fresh search.
            let pinned = await TrashCandidates.shared.recall(name: name)
            let target: URL
            if let pinned { target = pinned } else {
                let hits = try await Self.find(name: name, kind: .any, limit: 3, roots: ctx.options.searchRoots)
                guard let best = hits.first else { throw HandError.actionFailed("Не нашёл «\(name)»") }
                target = best.url
            }
            ctx.markFirst()
            var result: NSURL?
            try FileManager.default.trashItem(at: target, resultingItemURL: &result)
            await TrashCandidates.shared.forget(name: name)
            let trashed = (result as URL?)?.path
            return HandActionResult(tier: .urlAndWorkspace, summary: "В Корзине: \(target.lastPathComponent)", detail: trashed)
                .withUndo(trashed.map { Self.restoreRecord(title: "В Корзине: \(target.lastPathComponent)", moves: [($0, target.path)]) })

        case "fs.restore":
            // Undo of a trash or a rename: each item goes back to where it was, never over something that is there now.
            let froms = (op.args["from"] ?? "").split(separator: "\n").map(String.init)
            let tos = (op.args["to"] ?? "").split(separator: "\n").map(String.init)
            guard !froms.isEmpty, froms.count == tos.count else { throw HandError.actionFailed("Нечего возвращать") }
            ctx.markFirst()
            var back: [String] = []
            var missing: [String] = []
            for (from, to) in zip(froms, tos) {
                let fm = FileManager.default
                guard fm.fileExists(atPath: from) else { missing.append(URL(fileURLWithPath: to).lastPathComponent); continue }
                guard !fm.fileExists(atPath: to) else { missing.append(URL(fileURLWithPath: to).lastPathComponent + " (на его месте уже другой файл)"); continue }
                do {
                    try fm.createDirectory(at: URL(fileURLWithPath: to).deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.moveItem(atPath: from, toPath: to)
                    back.append(URL(fileURLWithPath: to).lastPathComponent)
                } catch {
                    missing.append(URL(fileURLWithPath: to).lastPathComponent + " (не удалось переместить)")
                }
            }
            if back.isEmpty { throw HandError.actionFailed("Не удалось вернуть: \(missing.joined(separator: ", "))") }
            let note = missing.isEmpty ? "" : "; не вернул: \(missing.joined(separator: ", "))"
            return HandActionResult(tier: .urlAndWorkspace, summary: "Возвращено: \(back.joined(separator: ", "))\(note)")

        case "fs.eject":
            let want = op.args["name"].map { $0.lowercased() }
            let vols = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: [.volumeIsEjectableKey, .volumeIsInternalKey, .volumeLocalizedNameKey], options: [.skipHiddenVolumes]) ?? []
            var ejected: [String] = []
            ctx.markFirst()
            for v in vols {
                let rv = try? v.resourceValues(forKeys: [.volumeIsEjectableKey, .volumeIsInternalKey, .volumeLocalizedNameKey])
                guard rv?.volumeIsEjectable == true || rv?.volumeIsInternal == false, v.path != "/" else { continue }
                let vname = rv?.volumeLocalizedName ?? v.lastPathComponent
                if let want, !want.isEmpty, !vname.lowercased().contains(want) { continue }
                if (try? ws.unmountAndEjectDevice(at: v)) != nil { ejected.append(vname) }
            }
            if ejected.isEmpty { return HandActionResult(tier: .urlAndWorkspace, summary: "Нечего извлекать", reply: "Внешних дисков нет") }
            return HandActionResult(tier: .urlAndWorkspace, summary: "Извлечено: \(ejected.joined(separator: ", "))")

        case "fs.toggle_hidden":
            ctx.markFirst()
            let cur = try await SystemOps.runProcess("/usr/bin/defaults", ["read", "com.apple.finder", "AppleShowAllFiles"])
            let val = cur.stdout.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let show = !(val == "1" || val == "true" || val == "yes")
            _ = try await SystemOps.runProcess("/usr/bin/defaults", ["write", "com.apple.finder", "AppleShowAllFiles", "-bool", show ? "true" : "false"])
            _ = try await SystemOps.runProcess("/usr/bin/killall", ["Finder"])
            return HandActionResult(tier: .urlAndWorkspace, summary: show ? "Скрытые файлы показаны" : "Скрытые файлы спрятаны")

        case "fs.startup_disk":
            ctx.markFirst()
            let name = FileManager.default.displayName(atPath: "/")
            return HandActionResult(tier: .urlAndWorkspace, summary: "Системный диск: \(name)", reply: name)

        // Finder scripting (Apple Events → Finder)
        case "fs.finder_new_window":
            _ = try await ctx.hands.script.runSource("tell application \"Finder\"\nactivate\nmake new Finder window\nend tell", onFirstAction: ctx.onFirstAction)
            return HandActionResult(tier: .appScript, summary: "Новое окно Finder")
        case "fs.front_folder":
            let p = try await ctx.hands.script.runSource("""
            tell application "Finder"
              if (count of Finder windows) > 0 then
                return POSIX path of (target of front Finder window as alias)
              else
                return POSIX path of (desktop as alias)
              end if
            end tell
            """, onFirstAction: ctx.onFirstAction)
            return HandActionResult(tier: .appScript, summary: "Папка Finder: \(p)", reply: p)
        case "fs.selection_info":
            let list = try await selection(ctx)
            guard !list.isEmpty else { return HandActionResult(tier: .appScript, summary: "Ничего не выбрано", reply: "В Finder ничего не выбрано") }
            return HandActionResult(tier: .appScript, summary: "Выбрано: \(list.count)", reply: list.joined(separator: "\n"))
        case "fs.copy_selected_path":
            let list = try await selection(ctx)
            guard !list.isEmpty else { throw HandError.actionFailed("В Finder ничего не выбрано") }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(list.joined(separator: "\n"), forType: .string)
            return HandActionResult(tier: .appScript, summary: "Путь скопирован")
        case "fs.trash_selected":
            let before = try await selection(ctx)
            guard !before.isEmpty else { throw HandError.actionFailed("В Finder ничего не выбрано") }
            // Each item is moved by itself, so the place it went to in the Trash is known and «отмени» can bring it back.
            ctx.markFirst()
            var moves: [(from: String, to: String)] = []
            var failed: [String] = []
            var moved = 0
            for path in before {
                var result: NSURL?
                do {
                    try FileManager.default.trashItem(at: URL(fileURLWithPath: path), resultingItemURL: &result)
                    moved += 1
                    if let t = (result as URL?)?.path { moves.append((t, URL(fileURLWithPath: path).path)) }
                } catch {
                    failed.append(URL(fileURLWithPath: path).lastPathComponent)
                }
            }
            // Nothing moved: a plain failure. Some moved: the answer says which did not, and what did can still be taken back.
            if moved == 0 { throw HandError.actionFailed("Не удалось переместить в Корзину: \(failed.joined(separator: ", "))") }
            let summary = failed.isEmpty ? "В Корзине: \(moved)" : "В Корзине: \(moved) из \(before.count). Не удалось: \(failed.joined(separator: ", "))"
            return HandActionResult(tier: .appScript, summary: summary, reply: failed.isEmpty ? nil : summary)
                .withUndo(moves.isEmpty ? nil : Self.restoreRecord(title: "В Корзине: \(moved)", moves: moves))
        case "fs.rename_selected":
            let name = try OpArgs.string(op, "name")
            let old = try? await selection(ctx).first
            _ = try await ctx.hands.script.runSource("tell application \"Finder\" to set name of (item 1 of (get selection)) to \(quoteAS(name))", onFirstAction: ctx.onFirstAction)
            let back = old.map { path -> UndoRecord in
                let renamed = URL(fileURLWithPath: path).deletingLastPathComponent().appendingPathComponent(name).path
                return Self.restoreRecord(title: "Переименовано: \(name)", moves: [(renamed, URL(fileURLWithPath: path).path)])
            }
            return HandActionResult(tier: .appScript, summary: "Переименовано: \(name)").withUndo(back)
        case "fs.compress_selected", "fs.rename_by_date", "fs.convert_images", "fs.merge_pdfs", "fs.trash_paths":
            return try await performBatch(op, context: ctx)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    /// Moves that put files back where they were (`from` → `to`, one pair per line).
    static func restoreRecord(title: String, moves: [(from: String, to: String)]) -> UndoRecord {
        UndoRecord(title: title, inverse: [OpCall("fs.restore", ["from": moves.map(\.from).joined(separator: "\n"),
                                                                  "to": moves.map(\.to).joined(separator: "\n")])])
    }

    func selection(_ ctx: ExecContext) async throws -> [String] {
        let raw = try await ctx.hands.script.runSource("""
        tell application "Finder"
          set out to ""
          repeat with i in (get selection)
            set out to out & POSIX path of (i as alias) & linefeed
          end repeat
          return out
        end tell
        """, onFirstAction: ctx.onFirstAction)
        return raw.split(separator: "\n").map(String.init).filter { !$0.isEmpty }
    }

    // MARK: finding files

    enum Kind: String { case file, folder, any }

    struct Hit { let url: URL; let rank: Int; let modified: Date }

    static func directory(_ arg: String?, ctx: ExecContext) -> URL {
        if let out = ctx.options.outputDirectory { return out }
        let home = FileManager.default.homeDirectoryForCurrentUser
        switch arg {
        case "downloads": return home.appendingPathComponent("Downloads")
        case "documents": return home.appendingPathComponent("Documents")
        case "home": return home
        case .some(let p) where p.hasPrefix("/") || p.hasPrefix("~"): return URL(fileURLWithPath: OpArgs.expandHome(p))
        default: return home.appendingPathComponent("Desktop")
        }
    }

    static func find(name: String, kind: Kind, limit: Int, roots: [URL]? = nil) async throws -> [Hit] {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let custom = roots != nil
        var out = ""
        for root in roots ?? [URL(fileURLWithPath: home)] {
            out += try await SystemOps.runProcess("/usr/bin/mdfind", ["-onlyin", root.path, "-name", name], timeout: 8).stdout + "\n"
        }
        let r = (status: Int32(0), stdout: out)
        let needle = RuMorph.normalizeWord(name)
        var hits: [Hit] = []
        for line in r.stdout.split(separator: "\n") {
            let path = String(line)
            if !custom, path.contains("/Library/") || path.contains("/.") || path.contains(".app/") || path.contains("/node_modules/") { continue }
            let url = URL(fileURLWithPath: path)
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else { continue }
            if kind == .file, isDir.boolValue { continue }
            if kind == .folder, !isDir.boolValue { continue }
            let base = RuMorph.normalizeWord(url.deletingPathExtension().lastPathComponent)
            var rank = 0
            if base == needle || RuMorph.normalizeWord(url.lastPathComponent) == needle { rank = 3 }
            else if base.hasPrefix(needle) { rank = 2 }
            else if base.contains(needle) { rank = 1 }
            if rank == 0 { continue }
            if path.hasPrefix(home + "/Desktop") || path.hasPrefix(home + "/Documents") || path.hasPrefix(home + "/Downloads") { rank += 0 }
            let mod = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            hits.append(Hit(url: url, rank: rank, modified: mod))
        }
        hits.sort { ($0.rank, $0.modified) > ($1.rank, $1.modified) }
        return Array(hits.prefix(limit))
    }

    static func latestFile(in which: String) -> URL? {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let dir = which == "screenshots" ? home.appendingPathComponent("Desktop") : home.appendingPathComponent("Downloads")
        guard let items = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isDirectoryKey], options: [.skipsHiddenFiles]) else { return nil }
        let filtered = items.filter { u in
            let n = u.lastPathComponent
            if n.hasSuffix(".crdownload") || n.hasSuffix(".download") || n.hasSuffix(".part") { return false }
            if which == "screenshots" { return n.hasPrefix("Снимок экрана") || n.hasPrefix("Screenshot") }
            return true
        }
        return filtered.max { a, b in
            let da = (try? a.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let db = (try? b.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return da < db
        }
    }
}
