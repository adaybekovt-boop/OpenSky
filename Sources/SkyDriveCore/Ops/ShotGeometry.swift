import Foundation

/// Where the last screenshot the model saw was taken: its size in pixels and the area of the screen it shows (global points,
/// origin top-left). A point the model names in that picture becomes a point on the screen.
public struct ShotGeometry: Sendable, Equatable {
    public let pixelWidth: Int
    public let pixelHeight: Int
    public let frame: CGRect

    public init(pixelWidth: Int, pixelHeight: Int, frame: CGRect) {
        self.pixelWidth = pixelWidth
        self.pixelHeight = pixelHeight
        self.frame = frame
    }

    /// The screen point for pixel (x, y) of the picture; nil outside it or for a picture with no size.
    public func point(x: Double, y: Double) -> CGPoint? {
        guard pixelWidth > 0, pixelHeight > 0, frame.width > 0, frame.height > 0,
              x.isFinite, y.isFinite, x >= 0, y >= 0, x <= Double(pixelWidth), y <= Double(pixelHeight) else { return nil }
        return CGPoint(x: frame.minX + x * frame.width / Double(pixelWidth),
                       y: frame.minY + y * frame.height / Double(pixelHeight))
    }

    /// A rectangle of the picture (x, y, width, height in pixels) on the screen.
    public func rect(x: Double, y: Double, width: Double, height: Double) -> CGRect? {
        guard let a = point(x: x, y: y), let b = point(x: min(Double(pixelWidth), x + max(0, width)), y: min(Double(pixelHeight), y + max(0, height))) else { return nil }
        return CGRect(x: a.x, y: a.y, width: b.x - a.x, height: b.y - a.y)
    }
}

/// The last screenshot's geometry, for the steps that point into it. A picture older than `lifetime` is not trusted:
/// the window may have moved.
public enum LastShot {
    public static let lifetime: TimeInterval = 180
    private static let stored = Guarded<(geometry: ShotGeometry, at: Date)?>(nil)

    public static func remember(_ g: ShotGeometry, at: Date = Date()) { stored.withLock { $0 = (g, at) } }
    public static func current(now: Date = Date()) -> ShotGeometry? {
        stored.withLock { s in
            guard let s, now.timeIntervalSince(s.at) < lifetime else { return nil }
            return s.geometry
        }
    }
    public static func forget() { stored.withLock { $0 = nil } }
}

/// What to draw over the screen to show the user something: a ring round a thing, a box, or an arrow to it, with a short label.
public struct Annotation: Sendable, Equatable {
    public enum Kind: String, Sendable, CaseIterable { case circle, box, arrow }
    public let kind: Kind
    /// Global points, origin top-left. For an arrow: from the start to the end of the arrow.
    public let from: CGPoint
    public let to: CGPoint
    public let label: String?

    public init(kind: Kind, from: CGPoint, to: CGPoint, label: String?) {
        self.kind = kind
        self.from = from
        self.to = to
        self.label = label
    }

    /// The area a ring or a box covers (both corners given).
    public var rect: CGRect {
        CGRect(x: min(from.x, to.x), y: min(from.y, to.y), width: abs(to.x - from.x), height: abs(to.y - from.y))
    }
}
