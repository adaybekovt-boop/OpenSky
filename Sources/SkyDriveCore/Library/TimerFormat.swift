import Foundation

/// How a running timer reads in the small island: «4:59», «1:05:00».
public enum TimerFormat {
    public static func countdown(seconds: Int) -> String {
        let s = max(0, seconds)
        let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
    }

    /// Seconds left until `end`, rounded up so the last second still shows «0:01».
    public static func remaining(until end: Date, now: Date = Date()) -> Int {
        max(0, Int(end.timeIntervalSince(now).rounded(.up)))
    }
}
