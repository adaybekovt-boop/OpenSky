import AppKit
import ApplicationServices
import Foundation

public struct AppBadge: Sendable, Equatable {
    public let appName: String
    public let badge: String

    public init(appName: String, badge: String) {
        self.appName = appName
        self.badge = badge
    }
}

public enum NotificationsAnalyzer {
    public static func summarize(badges: [AppBadge], timers: [String], axTrusted: Bool) -> String {
        var parts: [String] = []
        if !badges.isEmpty {
            let list = badges.prefix(6).map { "\($0.appName) (\($0.badge))" }.joined(separator: ", ")
            let more = badges.count > 6 ? " и ещё \(badges.count - 6)" : ""
            parts.append("Непрочитанные: \(list)\(more).")
        } else if axTrusted {
            parts.append("Новых непрочитанных бейджей на иконках Dock нет.")
        } else {
            parts.append("Чтобы видеть бейджи непрочитанных в Dock, нужен доступ «Универсальный доступ».")
        }
        if !timers.isEmpty {
            parts.append("Таймеры: \(timers.joined(separator: "; ")).")
        }
        return parts.joined(separator: " ")
    }
}

/// Inspects Dock application badges (via Accessibility) + active timers to answer «Что я пропустил?».
struct NotificationsOps: OperationHandler {
    let ops = ["sys.notifications"]

    func tier(of op: OpCall) -> HandTier { .accessibility }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        let trusted = AXIsProcessTrusted()
        let badges = trusted ? Self.readDockBadges() : []
        let timers = TimerCenter.shared.status()
        let reply = NotificationsAnalyzer.summarize(badges: badges, timers: timers, axTrusted: trusted)
        var res = HandActionResult(tier: .accessibility, summary: reply, detail: reply, reply: reply)
        res.keepNote = true
        return res
    }

    static func readDockBadges() -> [AppBadge] {
        guard let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first else { return [] }
        let app = AXUIElementCreateApplication(dock.processIdentifier)
        AXUIElementSetMessagingTimeout(app, 0.5)
        var kidsRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXChildrenAttribute as CFString, &kidsRef) == .success,
              let topChildren = kidsRef as? [AXUIElement] else { return [] }
        var out: [AppBadge] = []
        for container in topChildren {
            var itemsRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(container, kAXChildrenAttribute as CFString, &itemsRef) == .success,
                  let items = itemsRef as? [AXUIElement] else { continue }
            for item in items {
                var statusRef: CFTypeRef?
                guard AXUIElementCopyAttributeValue(item, "AXStatusLabel" as CFString, &statusRef) == .success,
                      let badge = statusRef as? String, !badge.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                var titleRef: CFTypeRef?
                let title = (AXUIElementCopyAttributeValue(item, kAXTitleAttribute as CFString, &titleRef) == .success ? (titleRef as? String) : nil) ?? ""
                if !title.isEmpty {
                    out.append(AppBadge(appName: title, badge: badge.trimmingCharacters(in: .whitespacesAndNewlines)))
                }
            }
        }
        return out
    }
}
