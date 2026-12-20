import CoreGraphics
import Foundation

/// Cursor speed from the settings: «медленно / обычно / выкл».
public enum CursorSpeed: String, Sendable, CaseIterable {
    case slow, normal, off

    public static let defaultsKey = "skydrive.cursorSpeed"
    public static var stored: CursorSpeed {
        get { CursorSpeed(rawValue: UserDefaults.standard.string(forKey: defaultsKey) ?? "") ?? .normal }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: defaultsKey) }
    }

    /// Multiplier of the flight time.
    public var timeScale: Double {
        switch self { case .slow: return 1.9; case .normal: return 1.0; case .off: return 0 }
    }
}

/// One flight of the agent cursor: a gentle arc, soft take-off, a hint of overshoot, settling at the target.
/// Pure math: the live overlay samples it into one keyframe animation, the frame renderer samples the same path.
public struct CursorFlight: Sendable {
    public let from: CGPoint
    public let to: CGPoint
    public let control: CGPoint
    public let duration: Double

    /// Damping of the spring that drives progress along the arc, chosen per flight so that the overshoot is about 8 pt
    /// however far the cursor flies (never more than 3 % on short hops).
    public let damping: Double

    public init(from: CGPoint, to: CGPoint, speed: CursorSpeed = .normal) {
        self.from = from
        self.to = to
        let dx = to.x - from.x, dy = to.y - from.y
        let distance = (dx * dx + dy * dy).squareRoot()
        // Quick, like a hand that knows where it goes: short hops ~0.15 s, across the screen at most 0.4 s.
        let base = min(0.40, 0.14 + distance / 3800)
        let allowed = min(0.03, max(0.004, 8 / max(distance, 1)))
        let l = log(allowed)
        self.damping = -l / (Double.pi * Double.pi + l * l).squareRoot()
        self.duration = max(0.0, base * speed.timeScale)
        // The arc bends to the left of the direction of travel by 16 % of the distance (up to 90 pt).
        let bend = min(90, distance * 0.16)
        let nx = distance > 0 ? -dy / distance : 0
        let ny = distance > 0 ? dx / distance : 0
        self.control = CGPoint(x: (from.x + to.x) / 2 + nx * bend, y: (from.y + to.y) / 2 + ny * bend)
    }

    /// Progress 0…≈1.03…1 along the arc at time `t` (seconds). Time is warped a little (u^1.25) so the take-off is very soft,
    /// then a slightly under-damped spring brings the cursor in with a hint of overshoot.
    public func progress(at t: Double) -> Double {
        guard duration > 0 else { return 1 }
        let u = max(0, t) / duration
        let tau = u <= 1 ? pow(u, 1.25) : 1 + 1.25 * (u - 1)
        let z = damping
        let omega = 8.0 / z                         // the spring has settled to < 0.05 % at tau = 1
        let wd = omega * (1 - z * z).squareRoot()
        let decay = exp(-z * omega * tau)
        return 1 - decay * (cos(wd * tau) + (z * omega / wd) * sin(wd * tau))
    }

    public func position(at t: Double) -> CGPoint {
        let p = progress(at: t)
        let q = 1 - p
        return CGPoint(
            x: q * q * from.x + 2 * q * p * control.x + p * p * to.x,
            y: q * q * from.y + 2 * q * p * control.y + p * p * to.y
        )
    }

    /// Positions for a keyframe animation (one every ~8 ms) and their key times in 0…1.
    public func samples(framesPerSecond: Double = 120) -> (points: [CGPoint], keyTimes: [Double]) {
        guard duration > 0 else { return ([to], [0]) }
        let n = max(2, Int((duration * framesPerSecond).rounded(.up)))
        var pts: [CGPoint] = [], keys: [Double] = []
        for i in 0...n {
            let u = Double(i) / Double(n)
            pts.append(i == n ? to : position(at: u * duration))
            keys.append(u)
        }
        return (pts, keys)
    }

    /// Largest distance past the target during the flight (for tests and for the design check).
    public var overshoot: Double {
        guard duration > 0 else { return 0 }
        var m = 0.0
        var t = 0.0
        while t <= duration {
            m = max(m, progress(at: t) - 1)
            t += duration / 200
        }
        return m
    }
}
