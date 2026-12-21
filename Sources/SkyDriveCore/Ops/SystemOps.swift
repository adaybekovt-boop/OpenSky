import AppKit
import CoreWLAN
import Foundation

private enum Private {
    nonisolated(unsafe) static let displayServices = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY)
    nonisolated(unsafe) static let skyLight = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
    nonisolated(unsafe) static let login = dlopen("/System/Library/PrivateFrameworks/login.framework/login", RTLD_LAZY)

    typealias GetBrightness = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias SetBrightness = @convention(c) (UInt32, Float) -> Int32
    typealias SetTheme = @convention(c) (Bool) -> Void
    typealias LockScreen = @convention(c) () -> Void

    static func fn<T>(_ lib: UnsafeMutableRawPointer?, _ name: String, as: T.Type) -> T? {
        guard let lib, let sym = dlsym(lib, name) else { return nil }
        return unsafeBitCast(sym, to: T.self)
    }
}

/// Holds the `caffeinate` child so «не давай компьютеру спать» can be undone.
public final class CaffeinateKeeper: Sendable {
    public static let shared = CaffeinateKeeper()
    private let process = Guarded<Process?>(nil)
    func start(seconds: Int?) throws {
        stop()
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = ["-di"] + (seconds.map { ["-t", String($0)] } ?? [])
        try p.run()
        process.withLock { $0 = p }
    }
    public func stop() {
        let p: Process? = process.withLock { held in
            let p = held
            held = nil
            return p
        }
        if let p, p.isRunning { p.terminate() }
    }
    public var isRunning: Bool { process.withLock { $0?.isRunning ?? false } }
}

struct SystemOps: OperationHandler {
    let ops = [
        "vol.set", "vol.change", "vol.mute", "vol.get",
        "bright.set", "bright.change", "bright.get",
        "appearance.set", "appearance.get",
        "dnd.set", "wifi.set", "wifi.status",
        "power.action", "screenshot.take", "caffeinate.set",
        "display.count", "display.sleep",
    ]

    func tier(of op: OpCall) -> HandTier {
        switch op.name {
        case "vol.set", "vol.change", "vol.mute", "vol.get": return .appScript
        default: return .urlAndWorkspace
        }
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        switch op.name {
        case "vol.get":
            let v = try await currentVolume(ctx)
            return HandActionResult(tier: .appScript, summary: "Громкость \(v)%", reply: "Громкость \(v)%")
        case "vol.set", "vol.change":
            let before = try await currentVolume(ctx)
            let requested: Int
            if op.name == "vol.set" {
                requested = try OpArgs.int(op, "value")
            } else {
                requested = before + min(100, max(-100, try OpArgs.int(op, "delta")))
            }
            let n = min(100, max(0, requested))
            if before != n {
                _ = try await ctx.hands.script.runSource("set volume output volume \(n)", onFirstAction: ctx.onFirstAction)
                guard try await currentVolume(ctx) == n else {
                    throw HandError.actionFailed("Не удалось подтвердить громкость \(n)%.")
                }
            }
            let summary = before == n ? "Громкость уже \(n)%" : "Громкость \(n)%"
            return HandActionResult(tier: .appScript, summary: summary, reply: summary)
                .withUndo(Self.volumeUndo(before: before, now: n))
        case "vol.mute":
            let wasMuted = try await currentMute(ctx)
            let mute: Bool
            switch op.args["state"] ?? "toggle" {
            case "on": mute = true
            case "off": mute = false
            case "toggle": mute = !wasMuted
            default: throw HandError.actionFailed("Уточни, включить звук или выключить.")
            }
            if mute != wasMuted {
                _ = try await ctx.hands.script.runSource("set volume output muted \(mute)", onFirstAction: ctx.onFirstAction)
                guard try await currentMute(ctx) == mute else {
                    throw HandError.actionFailed("Не удалось подтвердить состояние звука.")
                }
            }
            let summary = mute ? "Звук выключен" : "Звук включён"
            let back = mute == wasMuted ? nil : UndoRecord(title: summary, inverse: [OpCall("vol.mute", ["state": wasMuted ? "on" : "off"])])
            return HandActionResult(tier: .appScript, summary: summary, reply: summary).withUndo(back)

        case "bright.get", "bright.set", "bright.change":
            return try brightness(op, ctx)

        case "appearance.get":
            ctx.markFirst()
            let dark = Self.isDark()
            return HandActionResult(tier: .urlAndWorkspace, summary: dark ? "Тёмная тема" : "Светлая тема", reply: dark ? "Тёмная тема" : "Светлая тема")
        case "appearance.set":
            let mode = op.args["mode"] ?? "toggle"
            let wantDark: Bool
            switch mode {
            case "dark": wantDark = true
            case "light": wantDark = false
            default: wantDark = !Self.isDark()
            }
            guard let set = Private.fn(Private.skyLight, "SLSSetAppearanceThemeLegacy", as: Private.SetTheme.self) else {
                throw HandError.unsupported("Переключение темы недоступно в этой версии macOS")
            }
            let wasDark = Self.isDark()
            ctx.markFirst()
            set(wantDark)
            let back = wasDark == wantDark ? nil : UndoRecord(title: wantDark ? "Тёмная тема" : "Светлая тема",
                                                             inverse: [OpCall("appearance.set", ["mode": wasDark ? "dark" : "light"])])
            return HandActionResult(tier: .urlAndWorkspace, summary: wantDark ? "Тёмная тема" : "Светлая тема", reply: wantDark ? "Тёмная тема" : "Светлая тема")
                .withUndo(back)

        case "dnd.set":
            let on = (op.args["state"] ?? "on") != "off"
            let name = on ? "SkyDrive DND On" : "SkyDrive DND Off"
            ctx.markFirst()
            let out = try await Self.runProcess("/usr/bin/shortcuts", ["run", name])
            if out.status != 0 {
                throw HandError.unsupported("Нужен ярлык «\(name)» в приложении «Команды» (действие «Настроить фокусирование»)")
            }
            return HandActionResult(tier: .urlAndWorkspace, summary: on ? "Не беспокоить включено" : "Не беспокоить выключено")

        case "wifi.status":
            ctx.markFirst()
            let iface = CWWiFiClient.shared().interface()
            let on = iface?.powerOn() ?? false
            let text = on ? "Wi-Fi включён" : "Wi-Fi выключен"
            return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
        case "wifi.set":
            let on = (op.args["state"] ?? "on") != "off"
            guard let iface = CWWiFiClient.shared().interface() else { throw HandError.unsupported("Wi-Fi адаптер не найден") }
            let wasOn = iface.powerOn()
            ctx.markFirst()
            do { try iface.setPower(on) } catch { throw HandError.actionFailed("Wi-Fi: \(error.localizedDescription)") }
            let back = wasOn == on ? nil : UndoRecord(title: on ? "Wi-Fi включён" : "Wi-Fi выключен",
                                                     inverse: [OpCall("wifi.set", ["state": wasOn ? "on" : "off"])])
            return HandActionResult(tier: .urlAndWorkspace, summary: on ? "Wi-Fi включён" : "Wi-Fi выключен").withUndo(back)

        case "power.action":
            return try await power(op, ctx)

        case "screenshot.take":
            return try await screenshot(op, ctx)

        case "caffeinate.set":
            let on = (op.args["state"] ?? "on") != "off"
            ctx.markFirst()
            if on {
                let secs = op.args["seconds"].flatMap(Int.init)
                let wasRunning = CaffeinateKeeper.shared.isRunning
                try CaffeinateKeeper.shared.start(seconds: secs)
                return HandActionResult(tier: .urlAndWorkspace, summary: "Mac не уснёт", detail: secs.map { "на \($0) с" })
                    .withUndo(wasRunning ? nil : UndoRecord(title: "Mac не уснёт", inverse: [OpCall("caffeinate.set", ["state": "off"])]))
            }
            CaffeinateKeeper.shared.stop()
            return HandActionResult(tier: .urlAndWorkspace, summary: "Mac снова может засыпать")

        case "display.count":
            ctx.markFirst()
            let screens = NSScreen.screens
            let names = screens.map { "\($0.localizedName) \(Int($0.frame.width))×\(Int($0.frame.height))" }
            let text = "Мониторов: \(screens.count) — " + names.joined(separator: "; ")
            return HandActionResult(tier: .urlAndWorkspace, summary: "Мониторов: \(screens.count)", reply: text)
        case "display.sleep":
            ctx.markFirst()
            _ = try await Self.runProcess("/usr/bin/pmset", ["displaysleepnow"])
            return HandActionResult(tier: .urlAndWorkspace, summary: "Экран погашен")
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    // MARK: pieces

    /// The volume it was, put back; nothing when it did not change or was unknown.
    static func volumeUndo(before: Int?, now: Int) -> UndoRecord? {
        guard let before, before != now else { return nil }
        return UndoRecord(title: "Громкость \(now)%", inverse: [OpCall("vol.set", ["value": String(before)])])
    }

    private func currentVolume(_ ctx: ExecContext) async throws -> Int {
        let raw = try await ctx.hands.script.runSource("output volume of (get volume settings)")
        guard let v = Int(raw), (0...100).contains(v) else { throw HandError.unsupported("У этого устройства нет регулировки громкости") }
        return v
    }

    private func currentMute(_ ctx: ExecContext) async throws -> Bool {
        let raw = try await ctx.hands.script.readSource("output muted of (get volume settings)")
        switch raw.lowercased() {
        case "true", "1": return true
        case "false", "0": return false
        default: throw HandError.actionFailed("Не удалось проверить состояние звука.")
        }
    }

    static func isDark() -> Bool {
        let v = CFPreferencesCopyValue("AppleInterfaceStyle" as CFString, kCFPreferencesAnyApplication, kCFPreferencesCurrentUser, kCFPreferencesAnyHost) as? String
        return v == "Dark"
    }

    private func brightness(_ op: OpCall, _ ctx: ExecContext) throws -> HandActionResult {
        guard let get = Private.fn(Private.displayServices, "DisplayServicesGetBrightness", as: Private.GetBrightness.self),
              let set = Private.fn(Private.displayServices, "DisplayServicesSetBrightness", as: Private.SetBrightness.self) else {
            throw HandError.unsupported("Яркость недоступна в этой версии macOS")
        }
        let display = CGMainDisplayID()
        var cur: Float = 0
        guard get(display, &cur) == 0 else { throw HandError.unsupported("Яркость этого монитора не регулируется") }
        if op.name == "bright.get" {
            ctx.markFirst()
            let pct = Int((cur * 100).rounded())
            return HandActionResult(tier: .urlAndWorkspace, summary: "Яркость \(pct)%", reply: "Яркость \(pct)%")
        }
        let target: Float
        if op.name == "bright.set" { target = Float(min(100, max(0, try OpArgs.int(op, "value")))) / 100 }
        else { target = min(1, max(0, cur + Float(try OpArgs.int(op, "delta")) / 100)) }
        ctx.markFirst()
        guard set(display, target) == 0 else { throw HandError.actionFailed("Не удалось изменить яркость") }
        let pct = Int((target * 100).rounded())
        let was = Int((cur * 100).rounded())
        let back = was == pct ? nil : UndoRecord(title: "Яркость \(pct)%", inverse: [OpCall("bright.set", ["value": String(was)])])
        return HandActionResult(tier: .urlAndWorkspace, summary: "Яркость \(pct)%", reply: "Яркость \(pct)%").withUndo(back)
    }

    private func power(_ op: OpCall, _ ctx: ExecContext) async throws -> HandActionResult {
        let what = op.args["what"] ?? "lock"
        ctx.markFirst()
        switch what {
        case "lock":
            guard let lock = Private.fn(Private.login, "SACLockScreenImmediate", as: Private.LockScreen.self) else {
                throw HandError.unsupported("Блокировка экрана недоступна")
            }
            lock()
            return HandActionResult(tier: .urlAndWorkspace, summary: "Экран заблокирован")
        case "sleep":
            _ = try await Self.runProcess("/usr/bin/pmset", ["sleepnow"])
            return HandActionResult(tier: .urlAndWorkspace, summary: "Mac засыпает")
        case "restart", "shutdown", "logout":
            guard let verb = ["restart": "restart", "shutdown": "shut down", "logout": "log out"][what] else { throw HandError.unsupported(what) }
            _ = try await ctx.hands.script.runSource("tell application \"System Events\" to \(verb)")
            return HandActionResult(tier: .appScript, summary: "Команда отправлена: \(what)")
        default:
            throw HandError.unsupported("Неизвестное действие питания: \(what)")
        }
    }

    private func screenshot(_ op: OpCall, _ ctx: ExecContext) async throws -> HandActionResult {
        let mode = op.args["mode"] ?? "full"
        let dir = ctx.options.outputDirectory ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd 'в' HH.mm.ss"
        let path = dir.appendingPathComponent("Снимок экрана \(f.string(from: Date())).png").path
        var args: [String]
        switch mode {
        case "area": args = ["-i", "-x", path]
        case "window": args = ["-i", "-w", "-x", path]
        case "clipboard": args = ["-x", "-c"]
        case "area_clipboard": args = ["-i", "-x", "-c"]
        default: args = ["-x", path]
        }
        // The agent's own cursor and the «Стоп» capsule step aside, so they never end up in the picture.
        ctx.events?.emit(.overlaySuspended(true))
        defer { ctx.events?.emit(.overlaySuspended(false)) }
        try await Task.sleep(for: .milliseconds(90))
        ctx.markFirst()
        let out = try await Self.runProcess("/usr/sbin/screencapture", args)
        if out.status != 0 { throw HandError.actionFailed("screencapture завершился с кодом \(out.status)") }
        let toClipboard = mode.hasSuffix("clipboard")
        let saved = !toClipboard && FileManager.default.fileExists(atPath: path)
        let summary = toClipboard ? "Снимок в буфере обмена" : (saved ? "Снимок сохранён" : "Снимок отменён")
        return HandActionResult(tier: .urlAndWorkspace, summary: summary, visibleConfirmed: toClipboard || saved, detail: saved ? path : nil)
    }

    static func runProcess(_ path: String, _ args: [String], timeout: Double = 30, currentDirectory: String? = nil) async throws -> (status: Int32, stdout: String) {
        try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: path)
                p.arguments = args
                if let currentDirectory { p.currentDirectoryURL = URL(fileURLWithPath: currentDirectory, isDirectory: true) }
                let out = Pipe()
                p.standardOutput = out
                p.standardError = FileHandle.nullDevice      // never read: a pipe nobody empties would stop a chatty process
                do {
                    try p.run()
                    let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
                    DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timer)
                    let data = out.fileHandleForReading.readDataToEndOfFile()
                    p.waitUntilExit()
                    timer.cancel()
                    cont.resume(returning: (p.terminationStatus, String(decoding: data, as: UTF8.self)))
                } catch {
                    cont.resume(throwing: error)
                }
            }
        }
    }
}
