import AppKit
import Foundation

/// What a test harness may intercept instead of letting the hand touch the user's real apps and browser tabs.
public enum HandIntercept: Sendable {
    case openApp(AppEntry)
    case hideApp(AppEntry)
    case openURL(URL, AppEntry?)
}

// Not Sendable on its own: `interceptor` is a mutable test hook set before the hand is used; the rest is stateless NSWorkspace calls.
public final class URLWorkspaceHand: @unchecked Sendable {
    /// Test hook: return true to swallow the action (it is reported as done, nothing is launched or opened).
    public var interceptor: (@Sendable (HandIntercept) -> Bool)?

    public init() {}

    private func intercepted(_ what: HandIntercept, summary: String, onFirstAction: (@Sendable () -> Void)?) -> HandActionResult? {
        guard let hook = interceptor, hook(what) else { return nil }
        onFirstAction?()
        return HandActionResult(tier: .urlAndWorkspace, summary: summary, visibleConfirmed: false, detail: "intercepted")
    }

    /// Tier 1: Launch or activate an application via NSWorkspace, awaiting activation event (no fixed sleeps).
    public func openApp(
        _ app: AppEntry,
        activates: Bool = true,
        onFirstAction: (@Sendable () -> Void)? = nil
    ) async throws -> HandActionResult {
        try Task.checkCancellation()
        if let r = intercepted(.openApp(app), summary: "Открыто (перехвачено): \(app.displayName)", onFirstAction: onFirstAction) { return r }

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
                    visualEvidence: .targetActive,
                    detail: "already_frontmost pid=\(running.processIdentifier)"
                )
            }
            if activates {
                let confirmed = await activateAndAwait(running, bundleID: app.bundleID, timeoutSeconds: 1.5)
                return HandActionResult(
                    tier: .urlAndWorkspace,
                    summary: "Открыто: \(app.displayName)",
                    visibleConfirmed: confirmed,
                    visualEvidence: confirmed ? .targetActive : nil,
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
            visualEvidence: activates && confirmed ? .targetActive : nil,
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
        if let r = intercepted(.openURL(url, app), summary: "Открыт URL (перехвачено): \(url.absoluteString)", onFirstAction: onFirstAction) { return r }
        if url.isFileURL, url.hasDirectoryPath {
            guard let info = try? url.resourceValues(forKeys: [.isDirectoryKey, .isPackageKey]),
                  info.isDirectory == true, info.isPackage == false else {
                throw HandError.actionFailed("Не удалось проверить папку.")
            }
            try Task.checkCancellation()
        }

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
                visualEvidence: activates && confirmed ? .targetActive : nil,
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
                visualEvidence: activates && openedApp.bundleIdentifier != nil && confirmed ? .targetActive : nil,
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
        if let r = intercepted(.hideApp(app), summary: "Скрыто (перехвачено): \(app.displayName)", onFirstAction: onFirstAction) { return r }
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

        // Not Sendable on its own: it holds a notification-center observer token (NSObjectProtocol) next to its own lock.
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
