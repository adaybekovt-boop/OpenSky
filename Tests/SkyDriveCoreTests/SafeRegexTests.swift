import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Regular expressions in the source never stop the process")
struct SafeRegexTests {
    @Test("a pattern that does not compile is nil, a good one is not, and the fallback matches nothing")
    func compileAndFallback() {
        #expect(SafeRegex.compile("(") == nil)
        #expect(SafeRegex.compile("[a-") == nil)
        #expect(SafeRegex.compile("a+", options: .caseInsensitive) != nil)
        let never = SafeRegex.neverMatching
        for text in ["", "a", "открой Safari", "\n", "(?!)", "😀"] {
            #expect(never.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) == nil, "«\(text)»")
        }
    }

    @Test("every literal pattern of the router, the speech cleanup and the app-name dictionary compiles")
    func literalsCompile() {
        // Each of these is a lazy static: it is made the first time it is used, so use all of them.
        _ = SpeechTextProcessor.resolveSelfCorrection("открой Brave, а нет, Safari")
        _ = SpeechTextProcessor.resolveSelfCorrection("открой Brave, отмена")
        _ = SpeechTextProcessor.isLikelyIncomplete("напиши в Gemini")
        _ = SpeechTextProcessor.normalizeASRPhonetics("открой Brave")
        _ = EntityDictionary.looksLikeRussianWord("первую")
        _ = EntityDictionary.appPhrase("открой Safari")
        let router = CommandRouter(catalog: AppCatalog(entries: []), library: CommandLibrary(commands: [], tables: .empty, knownOps: nil))
        _ = router.route("Пожалуйста, спрячь Safari на минутку")
        _ = router.localDialoguePlan("Не открывай Notes")
        _ = router.localDialoguePlan("Ой, отмена, ничего не запускай")
        let plan = ExecutionPlan(inputText: "создай папку тест и добавь дату", routeName: "fs.new_folder", confidence: 1, steps: [])
        _ = SimpleCommand.rejection(plan, raw: "создай папку тест и добавь дату")
        _ = SimpleCommand.rejection(plan, raw: "найди песню «объясни мне» в гугле")
        #expect(SafeRegex.failures.isEmpty, "patterns that did not compile: \(SafeRegex.failures)")
    }
}
