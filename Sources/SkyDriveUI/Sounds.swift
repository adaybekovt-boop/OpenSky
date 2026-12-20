import AppKit

/// The app's few sounds, made with earshot (Resources/Sounds/earshot-spec.json): the start and end of a voice call,
/// a phrase heard, a task done or failed, a question waiting for «да», a sticker placed. Nothing for what happens by itself.
@MainActor
public enum Sounds {
    public enum Cue: String, CaseIterable { case callStart = "call_start", callEnd = "call_end", heard, done, error, question, sticker }

    public static let enabledKey = "skydrive.sounds"
    public static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: enabledKey) }
    }

    private static var cache: [Cue: NSSound] = [:]
    private static var lastPlayed: [Cue: Date] = [:]

    public static func play(_ cue: Cue) {
        guard enabled else { return }
        // The same cue twice within a moment is one event seen twice (state and phase), not two.
        if let t = lastPlayed[cue], Date().timeIntervalSince(t) < 0.35 { return }
        lastPlayed[cue] = Date()
        guard let s = sound(cue) else { return }
        s.stop()
        s.play()
    }

    private static func sound(_ cue: Cue) -> NSSound? {
        if let s = cache[cue] { return s }
        guard let url = Bundle.main.url(forResource: cue.rawValue, withExtension: "wav", subdirectory: "Sounds"),
              let s = NSSound(contentsOf: url, byReference: true) else { return nil }
        s.volume = 0.55
        cache[cue] = s
        return s
    }
}
