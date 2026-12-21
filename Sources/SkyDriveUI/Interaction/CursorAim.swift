import Foundation

/// Where the mascot's tip goes for a control (global, top-left origin): low on its right edge, so the body sits
/// beside the label and not on it. A whole window or a text area is pointed at in the middle.
public enum CursorAim {
    public static func point(in rect: CGRect) -> CGPoint {
        if rect.width > 420 || rect.height > 120 { return CGPoint(x: rect.midX, y: rect.midY) }
        return CGPoint(x: rect.maxX - min(8, rect.width * 0.2), y: rect.maxY - min(5, rect.height * 0.2))
    }
}
