import AppKit
import Foundation

public final class URLWorkspaceHand: @unchecked Sendable {
    public init() {}

    /// Tier 1: Launch or activate an application via NSWorkspace, awaiting activation event (no fixed sleeps).
    public func openApp(
        _ app: AppEntry,
        activates: Bool = true,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) async throws -> HandActionResult {
        try Task.checkCancellation()

        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID)
            .first(where: { !$0.isTerminated })

        if let running {
            let alreadyFront = running.isActive
            onFirstAction?()
            if alreadyFront {
                return HandActionResult(
                    tier: .urlAndWorkspace,
                    summary: "Активно: \(app.displayName)",
                    visibleConfirmed: true,
                    detail: "already_frontmost pid=\(running.processIdentifier)"
                )
            }
            if activates {
                let confirmed = await activateAndAwait(running, bundleID: app.bundleID, timeoutSeconds: 1.5)
                return HandActionResult(
                    tier: .urlAndWorkspace,
                    summary: "Открыто: \(app.displayName)",
                    visibleConfirmed: confirmed,
                    detail: "activated pid=\(running.processIdentifier)"
                )
            } else {
                return HandActionResult(
                    tier: .urlAndWorkspace,
                    summary: "Запущено: \(app.displayName)",
                    visibleConfirmed: true,
                    detail: "running pid=\(running.processIdentifier)"
                )
            }
        }

        // Cold launch via NSWorkspace
        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates
        config.hides = false

        onFirstAction?()
        let launched = try await NSWorkspace.shared.openApplication(at: app.appURL, configuration: config)
        let confirmed: Bool
        if activates {
            if launched.isActive {
                confirmed = true
            } else {
                confirmed = await waitForActivation(bundleID: app.bundleID, timeoutSeconds: 3.0)
            }
        } else {
            confirmed = true
        }
        return HandActionResult(
            tier: .urlAndWorkspace,
            summary: "Запущено: \(app.displayName)",
            visibleConfirmed: confirmed,
            detail: "launched pid=\(launched.processIdentifier)"
        )
    }

    /// Tier 1: Open a URL directly in a specific app (e.g. YouTube search URL in Brave) or the default handler.
    public func openURL(
        _ url: URL,
        inApp app: AppEntry? = nil,
        activates: Bool = true,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) async throws -> HandActionResult {
        try Task.checkCancellation()

        let config = NSWorkspace.OpenConfiguration()
        config.activates = activates

        if let app {
            onFirstAction?()
            let openedApp = try await openURLs([url], withApplicationAt: app.appURL, configuration: config)
            let confirmed: Bool
            if activates {
                if openedApp.isActive {
                    confirmed = true
                } else {
                    confirmed = await waitForActivation(bundleID: app.bundleID, timeoutSeconds: 2.0)
                }
            } else {
                confirmed = true
            }
            return HandActionResult(
                tier: .urlAndWorkspace,
                summary: "Открыт URL в \(app.displayName): \(url.absoluteString)",
                visibleConfirmed: confirmed,
                detail: "bundle=\(app.bundleID) pid=\(openedApp.processIdentifier)"
            )
        } else {
            onFirstAction?()
            let openedApp = try await NSWorkspace.shared.open(url, configuration: config)
            let confirmed: Bool
            if activates, let bid = openedApp.bundleIdentifier {
                if openedApp.isActive {
                    confirmed = true
                } else {
                    confirmed = await waitForActivation(bundleID: bid, timeoutSeconds: 2.0)
                }
            } else {
                confirmed = true
            }
            return HandActionResult(
                tier: .urlAndWorkspace,
                summary: "Открыт URL: \(url.absoluteString)",
                visibleConfirmed: confirmed,
                detail: "handler=\(openedApp.bundleIdentifier ?? "unknown")"
            )
        }
    }

    /// Tier 1: Hide a running application immediately.
    public func hideApp(
        _ app: AppEntry,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) async throws -> HandActionResult {
        try Task.checkCancellation()
        onFirstAction?()
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: app.bundleID)
            .first(where: { !$0.isTerminated })
        guard let running else {
            return HandActionResult(
                tier: .urlAndWorkspace,
                summary: "\(app.displayName) не запущено",
                visibleConfirmed: true,
                detail: "not_running"
            )
        }
        let ok = running.hide()
        return HandActionResult(
            tier: .urlAndWorkspace,
            summary: ok ? "Скрыто: \(app.displayName)" : "Не удалось скрыть: \(app.displayName)",
            visibleConfirmed: ok,
            detail: "pid=\(running.processIdentifier)"
        )
    }

    private func openURLs(
        _ urls: [URL],
        withApplicationAt appURL: URL,
        configuration: NSWorkspace.OpenConfiguration
    ) async throws -> NSRunningApplication {
        try await withCheckedThrowingContinuation { continuation in
            NSWorkspace.shared.open(urls, withApplicationAt: appURL, configuration: configuration) { app, error in
                if let error {
                    continuation.resume(throwing: error)
                } else if let app {
                    continuation.resume(returning: app)
                } else {
                    continuation.resume(throwing: HandError.actionFailed("NSWorkspace не вернул приложение"))
                }
            }
        }
    }

    private func activateAndAwait(
        _ app: NSRunningApplication,
        bundleID: String,
        timeoutSeconds: Double
    ) async -> Bool {
        if app.isActive { return true }
        let waitTask = Task { await waitForActivation(bundleID: bundleID, timeoutSeconds: timeoutSeconds) }
        app.activate(options: [])
        return await waitTask.value
    }

    private func waitForActivation(bundleID: String, timeoutSeconds: Double) async -> Bool {
        let lowerTarget = bundleID.lowercased()
        if NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == lowerTarget {
            return true
        }

        final class WaitState: @unchecked Sendable {
            let lock = NSLock()
            var finished = false
            var observer: NSObjectProtocol?
        }

        let state = WaitState()

        return await withCheckedContinuation { continuation in
            let center = NSWorkspace.shared.notificationCenter
            let finish: @Sendable (Bool) -> Void = { result in
                state.lock.lock()
                guard !state.finished else {
                    state.lock.unlock()
                    return
                }
                state.finished = true
                let obs = state.observer
                state.observer = nil
                state.lock.unlock()

                if let obs {
                    center.removeObserver(obs)
                }
                continuation.resume(returning: result)
            }

            let obs = center.addObserver(
                forName: NSWorkspace.didActivateApplicationNotification,
                object: nil,
                queue: nil
            ) { notification in
                if let activated = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   activated.bundleIdentifier?.lowercased() == lowerTarget {
                    finish(true)
                }
            }

            state.lock.lock()
            if state.finished {
                state.lock.unlock()
                center.removeObserver(obs)
                return
            }
            state.observer = obs
            state.lock.unlock()

            // Re-check immediately after subscribing to close any race window.
            if NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == lowerTarget {
                finish(true)
                return
            }

            DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + timeoutSeconds) {
                let activeNow = NSWorkspace.shared.frontmostApplication?.bundleIdentifier?.lowercased() == lowerTarget
                finish(activeNow)
            }
        }
    }
}
