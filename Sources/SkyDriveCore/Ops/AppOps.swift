import AppKit
import Foundation

/// Tracks the last few frontmost apps so «вернись в предыдущее приложение» works without any permission.
public final class AppActivationTracker: Sendable {
    public static let shared = AppActivationTracker()
    private struct State {
        var history: [String] = []
        var observer: NSObjectProtocol?
    }
    private let state = Guarded(State())

    public func start() {
        state.withLock { s in
            guard s.observer == nil else { return }
            if let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier { s.history = [front] }
            s.observer = NSWorkspace.shared.notificationCenter.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
            ) { [weak self] note in
                guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                      let id = app.bundleIdentifier, id != Bundle.main.bundleIdentifier else { return }
                self?.state.withLock { s in
                    s.history.removeAll { $0 == id }
                    s.history.insert(id, at: 0)
                    if s.history.count > 8 { s.history.removeLast() }
                }
            }
        }
    }

    /// Most recent frontmost app that is not SkyDrive itself.
    public func last() -> String? { state.withLock { $0.history.first } }

    public func previous() -> String? { state.withLock { $0.history.count >= 2 ? $0.history[1] : nil } }
}

struct AppOps: OperationHandler {
    let ops = ["app.quit", "app.force_quit", "app.activate", "app.hide_others", "app.reveal", "app.list_running", "app.frontmost", "app.previous", "app.hide_all_windows"]

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    private func resolveApp(_ op: OpCall, _ ctx: ExecContext) throws -> AppEntry {
        let raw = try OpArgs.string(op, "app")
        if let a = ctx.catalog.app(bundleID: raw) { return a }
        if let m = ctx.catalog.bestMatch(for: raw, threshold: 0.8) { return m.app }
        throw HandError.appNotFound(raw)
    }

    /// Quitting an app that edits documents can lose unsaved work: ask first.
    func preflight(_ op: OpCall, context ctx: ExecContext) async throws -> OpPreflight {
        guard op.name == "app.quit" || op.name == "app.force_quit" else { return .proceed }
        let app = try resolveApp(op, ctx)
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).filter { !$0.isTerminated }
        guard !running.isEmpty else { return .proceed }
        if op.name == "app.force_quit" {
            return .confirm(ConfirmationRequest(action: "Принудительно закрыть \(app.displayName)", detail: "Несохранённое будет потеряно"))
        }
        if Self.editsDocuments(app.appURL) {
            return .confirm(ConfirmationRequest(action: "Закрыть \(app.displayName)", detail: "Могут быть несохранённые изменения"))
        }
        return .proceed
    }

    /// True when Info.plist declares at least one document type the app edits.
    static func editsDocuments(_ appURL: URL) -> Bool {
        guard let bundle = Bundle(url: appURL),
              let types = bundle.object(forInfoDictionaryKey: "CFBundleDocumentTypes") as? [[String: Any]] else { return false }
        return types.contains { ($0["CFBundleTypeRole"] as? String) == "Editor" }
    }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        switch op.name {
        case "app.quit", "app.force_quit":
            let app = try resolveApp(op, ctx)
            let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID).filter { !$0.isTerminated }
            ctx.markFirst()
            guard !running.isEmpty else {
                return HandActionResult(tier: .urlAndWorkspace, summary: "\(app.displayName) не запущено", detail: "not_running")
            }
            let force = op.name == "app.force_quit"
            for r in running { _ = force ? r.forceTerminate() : r.terminate() }
            let done = await Self.awaitTermination(running, timeout: force ? 1.0 : 2.5)
            return HandActionResult(
                tier: .urlAndWorkspace,
                summary: done ? "Закрыто: \(app.displayName)" : "\(app.displayName): ждёт ответа (например, сохранить?)",
                visibleConfirmed: done, detail: force ? "force" : "terminate"
            )
        case "app.activate":
            let app = try resolveApp(op, ctx)
            return try await ctx.hands.url.openApp(app, activates: true, onFirstAction: ctx.onFirstAction)
        case "app.hide_others":
            ctx.markFirst()
            let keep = NSWorkspace.shared.frontmostApplication?.processIdentifier ?? 0
            var n = 0
            for r in NSWorkspace.shared.runningApplications where r.activationPolicy == .regular && r.processIdentifier != keep && !r.isHidden && r.processIdentifier != getpid() {
                if r.hide() { n += 1 }
            }
            return HandActionResult(tier: .urlAndWorkspace, summary: "Скрыто приложений: \(n)")
        case "app.hide_all_windows":
            ctx.markFirst()
            var n = 0
            for r in NSWorkspace.shared.runningApplications where r.activationPolicy == .regular && !r.isHidden && r.processIdentifier != getpid() {
                if r.hide() { n += 1 }
            }
            return HandActionResult(tier: .urlAndWorkspace, summary: n == 0 ? "Нет приложений, которые удалось скрыть. Значки не изменены." : "Скрыто приложений: \(n). Значки не изменены.")
        case "app.reveal":
            let app = try resolveApp(op, ctx)
            ctx.markFirst()
            NSWorkspace.shared.activateFileViewerSelecting([app.appURL])
            return HandActionResult(tier: .urlAndWorkspace, summary: "Показано в Finder: \(app.displayName)")
        case "app.list_running":
            ctx.markFirst()
            let names = NSWorkspace.shared.runningApplications
                .filter { $0.activationPolicy == .regular }
                .compactMap(\.localizedName).sorted()
            let text = names.joined(separator: ", ")
            return HandActionResult(tier: .urlAndWorkspace, summary: "Запущено: \(names.count)", reply: text)
        case "app.frontmost":
            ctx.markFirst()
            let name = NSWorkspace.shared.frontmostApplication?.localizedName ?? "—"
            return HandActionResult(tier: .urlAndWorkspace, summary: "Активно: \(name)", reply: name)
        case "app.previous":
            guard let id = AppActivationTracker.shared.previous(), let app = ctx.catalog.app(bundleID: id) else {
                throw HandError.actionFailed("Нет предыдущего приложения")
            }
            return try await ctx.hands.url.openApp(app, activates: true, onFirstAction: ctx.onFirstAction)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    static func awaitTermination(_ apps: [NSRunningApplication], timeout: Double) async -> Bool {
        // Event-driven: wake on termination notifications, re-check on each one.
        // Not Sendable on its own: it holds a notification-center observer token (NSObjectProtocol) and a continuation behind its own lock.
        final class Waiter: @unchecked Sendable { var obs: NSObjectProtocol?; var cont: CheckedContinuation<Bool, Never>?; let lock = NSLock(); var done = false }
        let pids = Set(apps.map(\.processIdentifier))
        func allGone() -> Bool { apps.allSatisfy(\.isTerminated) }
        if allGone() { return true }
        let w = Waiter()
        return await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            w.cont = cont
            let finish: @Sendable (Bool) -> Void = { result in
                w.lock.lock()
                if w.done { w.lock.unlock(); return }
                w.done = true
                let o = w.obs
                w.lock.unlock()
                if let o { NSWorkspace.shared.notificationCenter.removeObserver(o) }
                w.cont?.resume(returning: result)
            }
            w.obs = NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: nil) { note in
                if let a = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, pids.contains(a.processIdentifier), allGone() {
                    finish(true)
                }
            }
            if allGone() { finish(true); return }
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) { finish(allGone()) }
        }
    }
}


/// «Создай новый документ / заметку / окно в …»: `make new <class>` from the app's own scripting dictionary.
struct AppMakeOps: OperationHandler {
    let ops = ["app.make"]
    func tier(of op: OpCall) -> HandTier { .appScript }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        let bundle = try OpArgs.string(op, "app")
        let cls = try OpArgs.string(op, "class")
        guard cls.allSatisfy({ $0.isLetter || $0 == " " }) else { throw HandError.actionFailed("недопустимое имя класса «\(cls)»") }
        guard let app = ctx.catalog.app(bundleID: bundle) else { throw HandError.appNotFound(bundle) }
        let source = """
        tell application id \(quoteAS(bundle))
            activate
            make new \(cls)
        end tell
        """
        _ = try await ctx.hands.script.runSource(source, onFirstAction: ctx.onFirstAction)
        return HandActionResult(tier: .appScript, summary: "Создано в \(app.displayName): \(cls)", reply: "Создал в \(app.displayName)")
    }
}
