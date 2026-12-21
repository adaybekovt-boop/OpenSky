import Foundation

public enum ScriptTemplate: Sendable, Equatable {
    case finderOpenFolder(path: String, displayName: String)
    case finderNewWindow
    case finderFrontFolderPath
    case finderStartupDiskName
    case getFrontmostAppName
    case getSystemVolume
    case custom(source: String, description: String)

    public var source: String {
        switch self {
        case .finderOpenFolder(let path, _):
            let escaped = Self.escapeAppleScriptString(path)
            return """
            tell application "Finder"
                activate
                open (POSIX file "\(escaped)" as alias)
            end tell
            """
        case .finderNewWindow:
            return """
            tell application "Finder"
                activate
                make new Finder window
            end tell
            """
        case .finderFrontFolderPath:
            return """
            tell application "Finder"
                if (count of Finder windows) > 0 then
                    return POSIX path of (target of front Finder window as alias)
                else
                    return POSIX path of (desktop as alias)
                end if
            end tell
            """
        case .finderStartupDiskName:
            return """
            tell application "Finder" to get name of startup disk
            """
        case .getFrontmostAppName:
            return """
            tell application "System Events" to get name of first application process whose frontmost is true
            """
        case .getSystemVolume:
            return """
            output volume of (get volume settings)
            """
        case .custom(let source, _):
            return source
        }
    }

    public var label: String {
        switch self {
        case .finderOpenFolder(_, let name): return "Finder: открыть «\(name)»"
        case .finderNewWindow: return "Finder: новое окно"
        case .finderFrontFolderPath: return "Finder: текущая папка"
        case .finderStartupDiskName: return "Finder: системный диск"
        case .getFrontmostAppName: return "Активное приложение"
        case .getSystemVolume: return "Текущая громкость"
        case .custom(_, let desc): return desc
        }
    }

    // Only these built-in reads can be repeated after a child process permission failure.
    var isReadOnly: Bool {
        switch self {
        case .finderFrontFolderPath, .finderStartupDiskName, .getFrontmostAppName, .getSystemVolume: true
        case .finderOpenFolder, .finderNewWindow, .custom: false
        }
    }

    private static func escapeAppleScriptString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Tier 2: AppleScript. In the app every script that talks to another app runs in its own `osascript` process under watch
/// (`isolatesAppScripts`, see `runIsolated`): a hung app or «Стоп» ends it and the main thread is never held; if macOS does not let
/// that child process automate the app, a known read may run in this process. Before a script goes to an app, the app is asked a
/// trivial Accessibility question: one that does not answer is named and not sent to. In this process: precompiled `NSAppleScript`
/// on the main actor (AppleEvent replies need the main run loop; background queues can deadlock on Finder replies).
/// Also provides a subprocess `osascript` benchmark helper to measure process spawn overhead.
// Not Sendable on its own: the cache of compiled `NSAppleScript` objects is touched on the main actor only.
public final class ScriptHand: @unchecked Sendable {
    @MainActor
    private var compiledCache: [String: NSAppleScript] = [:]

    public init() {}

    // An instance-local OS boundary. An injected runner always consumes the call, even on failure.
    typealias Runner = @Sendable (String) async throws -> String
    private let runner = Guarded<Runner?>(nil)
    var interceptor: Runner? {
        get { runner.withLock { $0 } }
        set { runner.withLock { $0 = newValue } }
    }

    private static let appScriptIsolation = Guarded(false)
    /// The app turns this on at launch: every script that talks to another app then runs in its own watched `osascript` process
    /// (a hung app or «Стоп» ends it, the main thread is never held). Off by default, so tests and tools without real apps keep
    /// the plain in-process path.
    public static var isolatesAppScripts: Bool {
        get { appScriptIsolation.withLock { $0 } }
        set { appScriptIsolation.withLock { $0 = newValue } }
    }

    /// Whether the script names another app (`tell application "Safari"`, `application id "…"`).
    static func talksToApps(_ source: String) -> Bool { !ScriptTargets.names(in: source).isEmpty }

    /// Pre-compiles frequently used templates so runtime execution takes ~2-8 ms.
    @MainActor
    public func warmUp(_ templates: [ScriptTemplate]) {
        for template in templates {
            let source = ScriptTimeout.guarded(template.source)
            guard compiledCache[source] == nil, let script = NSAppleScript(source: source) else { continue }
            var errorDict: NSDictionary?
            if script.compileAndReturnError(&errorDict) {
                compiledCache[source] = script
            }
        }
    }

    public func execute(
        _ template: ScriptTemplate,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) async throws -> HandActionResult {
        try Task.checkCancellation()
        let source = ScriptTimeout.guarded(template.source)
        let label = template.label

        if let interceptor {
            onFirstAction?()
            try Task.checkCancellation()
            let output = try await interceptor(template.source)
            try Task.checkCancellation()
            return HandActionResult(tier: .appScript, summary: output.isEmpty ? label : "\(label) → \(output)", detail: "intercepted")
        }

        if Self.isolatesAppScripts, Self.talksToApps(template.source) {
            onFirstAction?()
            do {
                let output = try await Self.runIsolated(source, probe: { AppResponsiveness.hungApp(for: template.source, timeout: 0.5) })
                return HandActionResult(tier: .appScript, summary: output.isEmpty ? label : "\(label) → \(output)", visibleConfirmed: true,
                                        detail: "osascript_isolated")
            } catch let error as HandError {
                // The child process may not carry the app's «Автоматизация» permission: then the same script runs in this process.
                guard template.isReadOnly, case .permissionRequired = error else { throw error }
            }
        }

        return try await MainActor.run {
            try Task.checkCancellation()
            let script: NSAppleScript
            if let cached = self.compiledCache[source] {
                script = cached
            } else {
                guard let fresh = NSAppleScript(source: source) else {
                    throw HandError.scriptFailed("Не удалось инициализировать NSAppleScript")
                }
                var compileErr: NSDictionary?
                if fresh.compileAndReturnError(&compileErr) {
                    self.compiledCache[source] = fresh
                }
                script = fresh
            }

            onFirstAction?()
            try Task.checkCancellation()
            var errDict: NSDictionary?
            let descriptor = script.executeAndReturnError(&errDict)
            try Task.checkCancellation()
            if let errDict {
                let msg = (errDict[NSAppleScript.errorMessage] as? String)
                    ?? (errDict[NSAppleScript.errorBriefMessage] as? String)
                    ?? "\(errDict)"
                throw HandError.scriptFailed(msg)
            }
            let output = descriptor.stringValue ?? String(descriptor.int32Value)
            let summary = output.isEmpty ? label : "\(label) → \(output)"
            return HandActionResult(
                tier: .appScript,
                summary: summary,
                visibleConfirmed: true,
                detail: "in_process_nsapplescript"
            )
        }
    }

    /// Runs AppleScript source and returns its textual result (compiled scripts are cached).
    public func runSource(_ raw: String, onFirstAction: (@Sendable () -> Void)? = nil) async throws -> String {
        try Task.checkCancellation()
        return try await run(raw, readOnly: false, onFirstAction: onFirstAction)
    }

    /// Only call with an audited, read-only source. An arbitrary AppleScript can fail *after* a successful write.
    func readSource(_ raw: String) async throws -> String {
        try await run(raw, readOnly: true, onFirstAction: nil)
    }

    private func run(_ raw: String, readOnly: Bool, onFirstAction: (@Sendable () -> Void)?) async throws -> String {
        try Task.checkCancellation()
        if let interceptor {
            onFirstAction?()
            try Task.checkCancellation()
            let output = try await interceptor(raw)
            try Task.checkCancellation()
            return output
        }
        // An app that is not answering is named at once; the script is not sent to hold the main thread and the «Стоп» button.
        let health = await Task.detached(priority: .userInitiated, operation: { AppResponsiveness.health(for: raw) }).value
        try Task.checkCancellation()
        if case .hung(let name) = health {
            throw HandError.actionFailed("«\(name)» сейчас не отвечает. Попробуйте чуть позже")
        }
        let source = ScriptTimeout.guarded(raw)
        var sluggish = false
        if case .slow = health { sluggish = true }
        if sluggish || (Self.isolatesAppScripts && Self.talksToApps(raw)) {
            // A script for another app, or any script for a sluggish one, runs in a process of its own that is ended if the app
            // stops answering, or on «Стоп»: the main thread, the button and the island stay free.
            onFirstAction?()
            do {
                return try await Self.runIsolated(source, probe: { AppResponsiveness.hungApp(for: raw, timeout: 0.5) })
            } catch let error as HandError {
                // The child process may not carry the app's «Автоматизация» permission: then the same script runs in this process.
                guard readOnly, case .permissionRequired = error, !sluggish else { throw error }
            }
        }
        return try await MainActor.run {
            try Task.checkCancellation()
            let script: NSAppleScript
            if let cached = self.compiledCache[source] {
                script = cached
            } else {
                guard let fresh = NSAppleScript(source: source) else {
                    throw HandError.scriptFailed("Не удалось инициализировать NSAppleScript")
                }
                var compileErr: NSDictionary?
                if fresh.compileAndReturnError(&compileErr) {
                    // Scripts carry the user's words (names, URLs): the cache is small and forgets everything when it fills.
                    if self.compiledCache.count >= 64 { self.compiledCache.removeAll(keepingCapacity: true) }
                    self.compiledCache[source] = fresh
                }
                script = fresh
            }
            onFirstAction?()
            try Task.checkCancellation()
            var errDict: NSDictionary?
            let descriptor = script.executeAndReturnError(&errDict)
            try Task.checkCancellation()
            if let errDict {
                let msg = (errDict[NSAppleScript.errorMessage] as? String)
                    ?? (errDict[NSAppleScript.errorBriefMessage] as? String)
                    ?? "\(errDict)"
                let number = (errDict[NSAppleScript.errorNumber] as? Int) ?? 0
                if number == -1743 || number == -1744 {
                    throw HandError.permissionRequired("Автоматизация: macOS не разрешила управлять приложением (\(msg))")
                }
                if number == -1712 {
                    throw Self.lostResponse
                }
                throw HandError.scriptFailed(msg)
            }
            return descriptor.stringValue ?? String(descriptor.int32Value)
        }
    }

    /// Reference measurement helper to compare subprocess `osascript` overhead vs in-process `NSAppleScript`.
    public func executeViaOsascriptSubprocess(_ template: ScriptTemplate) async throws -> (output: String, durationMs: Double) {
        try Task.checkCancellation()
        let source = template.source
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInteractive).async {
                let clock = ContinuousClock()
                let t0 = clock.now
                let process = Process()
                process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
                process.arguments = ["-e", source]
                let stdout = Pipe()
                let stderr = Pipe()
                process.standardOutput = stdout
                process.standardError = stderr
                do {
                    try process.run()
                    process.waitUntilExit()
                    let dt = t0.duration(to: clock.now)
                    let ms = Double(dt.components.seconds) * 1000.0 + Double(dt.components.attoseconds) / 1e15
                    let outData = stdout.fileHandleForReading.readDataToEndOfFile()
                    let errData = stderr.fileHandleForReading.readDataToEndOfFile()
                    if process.terminationStatus != 0 {
                        let errMsg = String(decoding: errData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(throwing: HandError.scriptFailed(errMsg.isEmpty ? "exit \(process.terminationStatus)" : errMsg))
                    } else {
                        let out = String(decoding: outData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
                        continuation.resume(returning: (out, ms))
                    }
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
