import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Local application dialogue (planner only; no effects)")
struct LocalDialogueTests {
    private func router(_ entries: [(String, String, [String])] = [("notes", "Notes", ["Заметки"]), ("safari", "Safari", ["Сафари"])]) -> CommandRouter {
        let apps = entries.map { id, name, aliases in
            AppEntry(bundleID: id, englishName: name, localizedName: name, aliases: aliases,
                     appURL: URL(fileURLWithPath: "/fixtures/\(id).app"), urlSchemes: [], hasScriptingDictionary: false)
        }
        return CommandRouter(catalog: AppCatalog(entries: apps))
    }

    @Test func colloquialRequestsPreserveTheExactTarget() {
        let r = router()
        for phrase in ["Верни на передний план Заметки", "Ну, выведи мне на экран «Заметки», пожалуйста!",
                       "Не могла бы ты мне вернуть Заметки?", "Заметки на экран", "Switch me to Notes", "Слушай, выведи мне, пожалуйста, Заметки на экран"] {
            guard case let .openApp(app)? = r.route(phrase)?.steps.first?.action else { Issue.record("\(phrase) not open"); continue }
            #expect(app.bundleID == "notes")
        }
        for phrase in ["Отправь на задний план Safari", "Could you hide the app Safari?", "Safari с глаз"] {
            guard case let .hideApp(app)? = r.route(phrase)?.steps.first?.action else { Issue.record("\(phrase) not hide"); continue }
            #expect(app.bundleID == "safari")
        }
    }

    @Test func questionIsNeverAComputerAction() {
        let r = router()
        for s in ["Не открывай Notes", "Как открыть Safari?", "Если захочу, открой Safari",
                  "Открой Notes или Safari?", "Верни на экран Notess", "Спрячь приложение",
                  "Что ты умеешь офлайн?", "Пожалуйста, спрячь Safari на минутку", "закрой окно Safari, а не сам Safari",
                  "Открой Заметки или Safari, без разницы", "открой Safari, но не трогай Notes"] {
            let p = r.route(s)
            #expect(p?.steps.count == 1, "\(s)")
            guard case let .op(op)? = p?.steps.first?.action else { Issue.record("\(s) not a reply"); continue }
            #expect(op.name == "say")
            #expect(!(op.args["text"] ?? "").isEmpty)
        }
    }

    @Test func sequenceIsOrderedAndNotPartlyExecuted() {
        let r = router()
        let p = r.route("Сначала выведи на экран Notes, а затем убери с глаз Safari")
        #expect(p?.steps.count == 2)
        guard let a = p?.steps.first, let b = p?.steps.last else { Issue.record("missing steps"); return }
        #expect(b.dependsOn == [a.id])
        if case let .openApp(x) = a.action { #expect(x.bundleID == "notes") } else { Issue.record("bad first action") }
        if case let .hideApp(x) = b.action { #expect(x.bundleID == "safari") } else { Issue.record("bad second action") }
        #expect(r.route("Выведи на экран Notes и потом спрячь неизвестное приложение")?.routeName == "dialogue.sequence")
    }

    @Test func ambiguityIsOrderIndependent() {
        let sample = [("pro", "Writer Pro", ["Писатель"]), ("lite", "Writer Lite", ["Писатель"])]
        for apps in [sample, Array(sample.reversed())] {
            let r = router(apps)
            #expect(r.route("Открой Писатель")?.routeName == "dialogue.ambiguous")
            #expect(r.route("Открой Writer")?.routeName == "dialogue.ambiguous")
            #expect(r.route("Писатель")?.routeName == "dialogue.ambiguous")
            guard case let .openApp(app)? = r.route("Верни на экран Writer Lite")?.steps.first?.action else {
                Issue.record("full name should work"); continue
            }
            #expect(app.bundleID == "lite")
        }
    }

    @Test func punctuationCollisionNeverRunsTheWrongApp() {
        let apps = [("plain", "Notes", [] as [String]), ("plus", "Notes+", [] as [String])]
        for cat in [apps, Array(apps.reversed())] {
            let r = router(cat)
            let p = r.route("Открой Notes+")
            switch p?.steps.first?.action {
            case let .openApp(app)?: #expect(app.bundleID == "plus")
            case let .op(op)?: #expect(op.name == "say") // canonical router can't disambiguate
            default: Issue.record("expected exact app or clarification")
            }
        }
    }

    @Test func generalHelpIsNotTheOfflineReply() {
        let r = router()
        for s in ["что ты умеешь", "Какие команды"] {
            #expect(r.localDialoguePlan(s) == nil, "\(s) must reach the regular help command")
        }
        for s in ["Что ты умеешь без модели?", "Какие есть команды для приложений?", "What can you do offline?"] {
            #expect(r.localDialoguePlan(s)?.routeName == "dialogue.help")
        }
    }

    @Test func cancellationsAndLiteralSpeech() {
        for s in ["Отмена!", "Я передумала.", "cancel that", "ничего не делай", "Ой, отмена, ничего не запускай"] {
            guard case .aborted = SpeechTextProcessor.resolveSelfCorrection(s) else { Issue.record("\(s) not cancelled"); continue }
        }
        for s in ["найди «нет, подожди»", "найди «на самом деле нет, верни на экран Safari»", "найди слово отмена"] {
            #expect(SpeechTextProcessor.resolveSelfCorrection(s) == .unchanged(s))
        }
    }
}
