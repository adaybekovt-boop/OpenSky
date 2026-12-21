import Foundation

/// Which screen a window is on, from the two coordinate systems that describe it: the window list reports bounds with the
/// origin at the top left of the main display (Quartz), screens have frames with the origin at its bottom left (AppKit).
public enum DisplayChoice {
    /// The index of the frame that holds the centre of `window`, or nil when it lies on none (a window half off every screen
    /// still has a centre on one; nil means «not on any display»). `mainHeight` is the height of the main display.
    public static func screenIndex(forWindowBounds window: CGRect, frames: [CGRect], mainHeight: CGFloat) -> Int? {
        guard window.width > 0, window.height > 0 else { return nil }
        let centre = CGPoint(x: window.midX, y: mainHeight - window.midY)
        return frames.firstIndex { $0.contains(centre) }
    }
}
