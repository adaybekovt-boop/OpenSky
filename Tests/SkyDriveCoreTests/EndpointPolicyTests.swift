import Foundation
import Testing
@testable import SkyDriveCore

@Suite("End of phrase: the pause follows what was heard")
struct EndpointPolicyTests {
    @Test("short known commands end fast, long and unfinished ones wait")
    func kinds() {
        let lib = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let router = CommandRouter(catalog: AppCatalog(entries: []), library: lib)
        func kind(_ s: String) -> EndpointPolicy.Kind { EndpointPolicy.kind(text: s, plan: router.route(s)) }
        #expect(kind("пауза") == .fast)
        #expect(kind("громкость 30") == .fast)
        #expect(kind("открой папку и") == .incomplete)
        #expect(kind("Открой папку и.") == .incomplete)
        #expect(SpeechTextProcessor.isLikelyIncomplete("Открой заметки и."))
        #expect(kind("найди видео чтобы") == .incomplete)
        #expect(kind("открой настройки") == .extended)
        #expect(kind("напиши промпт для спокойной атмосферной песни") == .extended)
        #expect(EndpointPolicy.silenceMs(.fast, base: 450) == 256)
        #expect(EndpointPolicy.silenceMs(.recognized, base: 450) == 352)
        #expect(EndpointPolicy.silenceMs(.recognized, base: 240) == 240)
        #expect(EndpointPolicy.silenceMs(.normal, base: 450) == 450)
        #expect(EndpointPolicy.silenceMs(.extended, base: 450) == 850)
        #expect(EndpointPolicy.silenceMs(.incomplete, base: 450) == 1300)
    }

    @Test("A pause after an address or the first side of a layout is internal")
    func internalPause() {
        for address in ["Скай.", "Эй, Скай!", "скай дайв", "SKYNT", "Skydive"] {
            #expect(EndpointPolicy.kind(text: address, plan: nil) == .incomplete)
        }
        for first in ["Открой Safari слева.", "Заметки справа"] {
            #expect(EndpointPolicy.kind(text: first, plan: nil) == .extended)
        }
        #expect(EndpointPolicy.kind(text: "Safari слева, а Заметки справа", plan: nil) == .recognized)
        #expect(EndpointPolicy.kind(text: "Скай, научись новой команде.", plan: nil) == .normal)
        #expect(EndpointPolicy.kind(text: "Когда я говорю фокус, открой Заметки", plan: nil) == .incomplete)
        #expect(EndpointPolicy.kind(text: "Открой Скай", plan: nil) != .incomplete)
    }

    @Test("long phrases are re-read less often")
    func interimPace() {
        #expect(EndpointPolicy.interimIntervalMs(bufferSeconds: 1, base: 300) == 300)
        #expect(EndpointPolicy.interimIntervalMs(bufferSeconds: 4, base: 300) == 400)
        #expect(EndpointPolicy.interimIntervalMs(bufferSeconds: 8, base: 300) == 600)
        #expect(EndpointPolicy.interimIntervalMs(bufferSeconds: 14, base: 300) == 800)
    }

    @Test("barge-in: a phrase made only of stop words stops the task, «напиши слово стоп» does not")
    func bargeStop() {
        for s in ["стоп", "Стоп!", "хватит уже", "нет, отмена", "подожди", "стоп агент", "Скай, стоп.", "Скай Дайв, остановись!", "Хватит. Уже."] {
            #expect(VoiceSessionController.isBargeStop(s), "\(s)")
        }
        for s in ["напиши слово стоп", "открой стопку документов", "отмени подписку на сервис", "Скай, напечатай стоп.", "не останавливай", ""] {
            #expect(!VoiceSessionController.isBargeStop(s), "\(s)")
        }
    }
}
