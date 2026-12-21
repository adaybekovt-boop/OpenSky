import Foundation

/// «Приложение умирает сразу после запуска»: a launch that never reached the end of its probation (a few seconds alive,
/// or a normal quit) counts as an early death. Two in a row put the settings that can cause one into the safe state,
/// so the app comes up instead of looping on the same fault.
public enum CrashGuard {
    static let pendingKey = "skydrive.launch.pending"
    static let streakKey = "skydrive.launch.earlyDeaths"

    /// How long a launch must stay alive to count as healthy.
    public static let probation: TimeInterval = 8
    /// Early deaths in a row that switch the safe mode on.
    public static let threshold = 2

    /// Call first thing at launch. Returns how many launches in a row ended early before this one.
    @discardableResult
    public static func begin(defaults d: UserDefaults = .standard, now: Date = Date()) -> Int {
        let previousNeverFinished = d.object(forKey: pendingKey) != nil
        let streak = previousNeverFinished ? d.integer(forKey: streakKey) + 1 : 0
        d.set(streak, forKey: streakKey)
        d.set(now.timeIntervalSince1970, forKey: pendingKey)
        return streak
    }

    /// The launch lived long enough, or the person quit it: nothing is wrong.
    public static func markHealthy(defaults d: UserDefaults = .standard) {
        d.removeObject(forKey: pendingKey)
        d.set(0, forKey: streakKey)
    }

    public static func needsSafeMode(streak: Int) -> Bool { streak >= threshold }
}
