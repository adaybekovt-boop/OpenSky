import Foundation

public extension UsageStats {
    /// Counts one finished command: on the Mac, or through the service its first model call went to.
    static func record(_ trace: CommandTrace, defaults: UserDefaults = .standard) {
        guard trace.status != .running else { return }
        let first = trace.events.first { $0.stage == .modelCall }
        record(service: first.map { $0.detail.flatMap(serviceName(fromModelCallDetail:)) ?? "модель" }, defaults: defaults)
    }
}
