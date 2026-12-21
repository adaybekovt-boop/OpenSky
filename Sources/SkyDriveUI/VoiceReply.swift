import AVFoundation
import SkyDriveCore

/// A short spoken answer after a spoken command: «Готово» and what exactly, in a Russian system voice. Works without the network.
/// Only the first sentence is said, never a long text (that stays on the card). Off in Settings → «Отвечать голосом».
@MainActor
enum VoiceReply {
    private static let synthesizer = AVSpeechSynthesizer()

    static var enabled: Bool { UserDefaults.standard.object(forKey: "skydrive.voiceReply") as? Bool ?? true }

    /// What to say for a finished command: its own short answer, or «Готово» / «Не получилось».
    static func line(reply: String?, succeeded: Bool) -> String {
        let text = (reply ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return succeeded ? "Готово" : "Не получилось" }
        let first = text.split(whereSeparator: { ".!?\n".contains($0) }).first.map(String.init) ?? text
        return String(first.prefix(120))
    }

    static func say(_ text: String) {
        guard enabled, !text.isEmpty else { return }
        if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) }
        let u = AVSpeechUtterance(string: text)
        u.voice = AVSpeechSynthesisVoice(language: "ru-RU")
        u.rate = AVSpeechUtteranceDefaultSpeechRate * 1.08
        synthesizer.speak(u)
    }

    static func stop() { if synthesizer.isSpeaking { synthesizer.stopSpeaking(at: .immediate) } }
}
