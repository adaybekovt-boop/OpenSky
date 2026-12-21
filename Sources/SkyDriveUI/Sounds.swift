import AppKit

/// The app's few sounds (Resources/Sounds, made by scripts/ux_sounds.py). `SoundDirector` decides what is heard;
/// this is the preference, the loaded files and the playback.
@MainActor
public enum Sounds {
    public typealias Cue = SoundCue

    public static let enabledKey = "skydrive.sounds"
    public static var enabled: Bool {
        get { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
        set {
            UserDefaults.standard.set(newValue, forKey: enabledKey)
            director.muteChanged()          // silence is immediate, wherever the switch was flipped
        }
    }

    public static let director: SoundDirector = {
        let director = SoundDirector(sink: player, scheduler: MainQueueScheduler())
        director.isEnabled = { Sounds.enabled }
        return director
    }()

    private static let player = SoundPlayer()

    /// Reads the files before the first cue, off the path of a command.
    public static func preload() { player.preload() }
}

@MainActor private final class SoundPlayer: CueSink {
    private var cache: [SoundCue: NSSound] = [:]
    private var missing: Set<SoundCue> = []

    func preload() { for cue in SoundCue.allCases { _ = sound(cue) } }

    func play(_ cue: SoundCue) {
        guard let s = sound(cue) else { return }
        s.stop()
        s.play()
    }

    func stopAll() { for s in cache.values { s.stop() } }

    /// A missing file is quiet, and is looked for once.
    private func sound(_ cue: SoundCue) -> NSSound? {
        if let s = cache[cue] { return s }
        guard !missing.contains(cue) else { return nil }
        guard let url = Bundle.main.url(forResource: cue.rawValue, withExtension: "wav", subdirectory: "Sounds"),
              let s = NSSound(contentsOf: url, byReference: false) else {
            missing.insert(cue)
            return nil
        }
        s.volume = 0.6
        cache[cue] = s
        return s
    }
}

@MainActor private final class MainQueueScheduler: CueScheduler {
    func after(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> @MainActor () -> Void {
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
        return { item.cancel() }
    }
}
