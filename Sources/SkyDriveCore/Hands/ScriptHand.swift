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

    private static func escapeAppleScriptString(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}

/// Tier 2: In-process precompiled NSAppleScript execution with compiled script cache,
/// plus optional osascript subprocess benchmark helper.
public final class ScriptHand: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.skydrive.script-hand", qos: .userInteractive)
    private var compiledCache: [String: NSAppleScript] = [:]

    public init() {}

    /// Pre-compiles frequently used templates so runtime execution is ~2-8 ms.
    public func warmUp(_ templates: [ScriptTemplate]) {
        queue.sync {
            for template in templates {
                let source = template.source
                guard compiledCache[source] == nil, let script = NSAppleScript(source: source) else { continue }
                var errorDict: NSDictionary?
                if script.compileAndReturnError(&errorDict) {
                    compiledCache[source] = script
                }
            }
        }
    }

    public func execute(
        _ template: ScriptTemplate,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) async throws -> HandActionResult {
        try Task.checkCancellation()
        let source = template.source
        let label = template.label

        return try await withCheckedThrowingContinuation { continuation in
            queue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: HandError.cancelled)
                    return
                }
                let script: NSAppleScript
                if let cached = self.compiledCache[source] {
                    script = cached
                } else {
                    guard let fresh = NSAppleScript(source: source) else {
                        continuation.resume(throwing: HandError.scriptFailed("Не удалось инициализировать NSAppleScript"))
                        return
                    }
                    var compileErr: NSDictionary?
                    if fresh.compileAndReturnError(&compileErr) {
                        self.compiledCache[source] = fresh
                    }
                    script = fresh
                }

                onFirstAction?()
                var errDict: NSDictionary?
                let descriptor = script.executeAndReturnError(&errDict)
                if let errDict {
                    let msg = (errDict[NSAppleScript.errorMessage] as? String)
                        ?? (errDict[NSAppleScript.errorBriefMessage] as? String)
                        ?? "\(errDict)"
                    continuation.resume(throwing: HandError.scriptFailed(msg))
                    return
                }
                let output = descriptor.stringValue ?? String(descriptor.int32Value)
                let summary = output.isEmpty ? label : "\(label) → \(output)"
                continuation.resume(returning: HandActionResult(
                    tier: .appScript,
                    summary: summary,
                    visibleConfirmed: true,
                    detail: "in_process_nsapplescript"
                ))
            }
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
