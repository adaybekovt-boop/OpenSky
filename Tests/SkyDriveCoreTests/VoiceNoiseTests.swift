import Testing
@testable import SkyDriveCore

@Suite("Microphone noise gate")
struct VoiceNoiseTests {
    @Test func recordedNoiseNeverStartsACommand() {
        for text in [".", "Д.", "О.", "O.", "…", "Д. Д.", "Эм", "Мм", "Да.", "Ага", "Yeah, yeah.", "No key."] {
            #expect(YesNo.ignoreVoice(text, awaitingAnswer: false), "\(text)")
        }
    }

    @Test func shortAnswersAndRealCommandsSurvive() {
        for text in ["да", "нет", "отправляй", "стоп"] {
            #expect(!YesNo.ignoreVoice(text, awaitingAnswer: true))
        }
        for text in ["Д.", "O.", "..."] {
            #expect(YesNo.ignoreVoice(text, awaitingAnswer: true))
        }
        for text in ["стоп", "нет", "отмена", "фокус", "Ещё", "5", "Открой YouTube", "Да, сделай тише", "Open Safari"] {
            #expect(!YesNo.ignoreVoice(text, awaitingAnswer: false), "\(text)")
        }
    }
}
