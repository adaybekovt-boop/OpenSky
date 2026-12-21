import Foundation

/// The seven sounds; the raw value is the file name in Resources/Sounds.
public enum SoundCue: String, CaseIterable, Sendable {
    case callStart = "call_start", callEnd = "call_end", heard, done, error, question, sticker

    /// A cue the person has to hear even while the microphone is open.
    var essential: Bool { self == .question || self == .callStart || self == .callEnd }
}

@MainActor public protocol CueSink: AnyObject {
    func play(_ cue: SoundCue)
    /// Silences what is playing now (mute).
    func stopAll()
}

@MainActor public protocol CueScheduler: AnyObject {
    /// Runs `work` after `delay`; the returned closure cancels it.
    func after(_ delay: TimeInterval, _ work: @escaping @MainActor () -> Void) -> @MainActor () -> Void
}

/// Decides which sound is heard. At most one acceptance tick per command, one question cue per question and one
/// terminal cue per result; nothing for clicks, noise, a silent re-arm, history or cancellation.
@MainActor public final class SoundDirector {
    /// A command that finishes faster than this gets only its terminal cue.
    public static let acceptDelay: TimeInterval = 0.18

    public var isEnabled: () -> Bool = { true }
    /// The microphone is capturing now.
    public var micCapturing: () -> Bool = { false }
    /// A hands-free call is on: the microphone comes back by itself right after a result.
    public var callActive: () -> Bool = { false }

    private let sink: any CueSink
    private let scheduler: any CueScheduler
    private var ticked: [Int] = []
    private var asked: [Int] = []
    private var reported: [UUID] = []
    private var pendingTick: (@MainActor () -> Void)?

    public init(sink: any CueSink, scheduler: any CueScheduler) {
        self.sink = sink
        self.scheduler = scheduler
    }

    /// A spoken command was taken for execution.
    public func accepted(run: Int) {
        guard Self.remember(run, in: &ticked) else { return }
        cancelPending()
        guard isEnabled() else { return }
        pendingTick = scheduler.after(Self.acceptDelay) { [weak self] in
            self?.pendingTick = nil
            self?.emit(.heard)
        }
    }

    public func question(id: Int) {
        guard Self.remember(id, in: &asked) else { return }
        cancelPending()
        emit(.question)
    }

    /// The result of one trace. A nil cue still uses up the trace's turn.
    public func finished(trace: UUID, cue: SoundCue?) {
        guard Self.remember(trace, in: &reported), let cue else { return }
        if emit(cue) { cancelPending() }
    }

    public func call(started: Bool) { emit(started ? .callStart : .callEnd) }

    public func sticker() { emit(.sticker) }

    /// «Стоп», a new command: what was about to sound does not.
    public func cancelPending() {
        pendingTick?()
        pendingTick = nil
    }

    /// Call after the mute preference changes.
    public func muteChanged() {
        guard !isEnabled() else { return }
        cancelPending()
        sink.stopAll()
    }

    /// The listen button in Settings.
    public func preview(_ cue: SoundCue) {
        guard isEnabled() else { return }
        sink.stopAll()
        sink.play(cue)
    }

    @discardableResult
    private func emit(_ cue: SoundCue) -> Bool {
        guard isEnabled() else { return false }
        // Where the microphone is, or is about to be, open, a nonessential cue stays silent.
        if !cue.essential, micCapturing() || (cue != .heard && callActive()) { return false }
        sink.play(cue)
        return true
    }

    private static func remember<T: Equatable>(_ value: T, in list: inout [T]) -> Bool {
        guard !list.contains(value) else { return false }
        list.append(value)
        if list.count > 64 { list.removeFirst(list.count - 64) }
        return true
    }
}
