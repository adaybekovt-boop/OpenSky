import Foundation
#if canImport(Darwin)
import Darwin
#endif

/// An AppleScript run in its own `osascript` process, watched from outside. In-process scripts hold the main thread (and the
/// «Стоп» button) while the target app answers; a process can simply be stopped. This path is for apps that already answer
/// slowly: if the app stops answering Accessibility requests for `hungFor` seconds, or the script runs past `hardLimit`,
/// the process is ended and the person is told which app is not responding.
extension ScriptHand {
    /// The text the script returns (a trailing line break removed), or a `HandError`.
    /// `probe` answers with the name of an app that is not responding right now, or nil when all answer.
    public static func runIsolated(
        _ source: String,
        hardLimit: TimeInterval = TimeInterval(ScriptTimeout.seconds + 3),
        hungFor: TimeInterval = 1.5,
        probeEvery: TimeInterval = 0.4,
        probe: @escaping @Sendable () -> String?
    ) async throws -> String {
        try Task.checkCancellation()
        let fm = FileManager.default
        let stem = fm.temporaryDirectory.appendingPathComponent("skydrive-as-\(UUID().uuidString)")
        let outURL = stem.appendingPathExtension("out"), errURL = stem.appendingPathExtension("err")
        guard fm.createFile(atPath: outURL.path, contents: nil, attributes: [.posixPermissions: 0o600]),
              fm.createFile(atPath: errURL.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw HandError.scriptFailed("Не удалось подготовить запуск скрипта")
        }
        defer { try? fm.removeItem(at: outURL); try? fm.removeItem(at: errURL) }
        let out = try FileHandle(forWritingTo: outURL)
        let err = try FileHandle(forWritingTo: errURL)
        defer { try? out.close(); try? err.close() }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        // Message text, names and addresses must not appear in process listings.
        let input = Pipe()
        let writer = input.fileHandleForWriting
        defer { try? writer.close() }
        #if canImport(Darwin)
        guard fcntl(writer.fileDescriptor, F_SETNOSIGPIPE, 1) != -1 else {
            throw HandError.scriptFailed("Не удалось подготовить канал для скрипта")
        }
        #endif
        process.arguments = ["-"]
        process.standardInput = input
        process.standardOutput = out
        process.standardError = err
        try Task.checkCancellation()
        try process.run()
        defer { if process.isRunning { process.terminate() } }       // a cancelled task or a thrown error ends the script too

        try Task.checkCancellation()
        try writer.write(contentsOf: Data(source.utf8))
        try writer.close()
        let clock = ContinuousClock()
        let started = clock.now
        var lastProbe = started
        var hungSince: ContinuousClock.Instant?
        while process.isRunning {
            try await Task.sleep(for: .milliseconds(60))
            let now = clock.now
            if started.duration(to: now) > .seconds(hardLimit) {
                process.terminate()
                throw HandError.scriptFailed("Скрипт не завершился за \(Int(hardLimit)) с и остановлен")
            }
            if lastProbe.duration(to: now) >= .seconds(probeEvery) {
                lastProbe = now
                let hung = await Task.detached(priority: .userInitiated) { probe() }.value
                try Task.checkCancellation()
                if let hung {
                    let since = hungSince ?? now
                    hungSince = since
                    if since.duration(to: now) >= .seconds(hungFor) {
                        process.terminate()
                        throw HandError.actionFailed("«\(hung)» сейчас не отвечает. Попробуйте чуть позже")
                    }
                } else {
                    hungSince = nil
                }
            }
        }
        process.waitUntilExit()
        try Task.checkCancellation()
        let text = (try? String(contentsOf: outURL, encoding: .utf8)) ?? ""
        let errorText = ((try? String(contentsOf: errURL, encoding: .utf8)) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else { throw failure(errorText, status: process.terminationStatus) }
        return text.hasSuffix("\n") ? String(text.dropLast()) : text
    }

    // -1712 is an unknown outcome, including when the target already performed a write.
    static var lostResponse: HandError {
        .actionFailed("Приложение не ответило за \(ScriptTimeout.seconds) с. Результат неизвестен. Проверь приложение.")
    }

    /// osascript writes «script:1:2: execution error: … (-1743)» to stderr: the same codes NSAppleScript reports.
    static func failure(_ stderr: String, status: Int32) -> HandError {
        var message = stderr
        if let range = message.range(of: "execution error: ") { message = String(message[range.upperBound...]) }
        var number = 0
        if let open = message.lastIndex(of: "("), message.hasSuffix(")"),
           let n = Int(message[message.index(after: open)..<message.index(before: message.endIndex)]) {
            number = n
            message = String(message[..<open]).trimmingCharacters(in: .whitespaces)
        }
        if number == -1743 || number == -1744 {
            return HandError.permissionRequired("Автоматизация: macOS не разрешила управлять приложением (\(message))")
        }
        if number == -1712 {
            return lostResponse
        }
        return HandError.scriptFailed(message.isEmpty ? "osascript: код \(status)" : message)
    }
}
