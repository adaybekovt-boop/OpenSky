import Foundation
import Testing
@testable import SkyDriveCore

// Pure logic behind the agent tools 2.0: element search, prompt slicing, Spotlight queries, OCR reading order.

private func el(_ ref: Int, _ role: String, _ title: String, _ states: [String] = []) -> SnapshotElement {
    let ru = ["AXButton": "кнопка", "AXTextField": "поле", "AXLink": "ссылка", "AXStaticText": "текст", "AXTab": "вкладка"][role] ?? "элемент"
    return SnapshotElement(ref: ref, axRole: role, russianRole: ru, title: title, states: states)
}

@Suite("click_element: the element is found locally")
struct ElementFinderTests {
    @Test("an exact title wins at once")
    func exact() {
        let els = [el(1, "AXButton", "Отправить"), el(2, "AXButton", "Отмена"), el(3, "AXStaticText", "Отправить сообщение позже")]
        #expect(ElementFinder.decide("отправить", in: els) == .unique(1))
        #expect(ElementFinder.decide("Отмена", in: els) == .unique(2))
    }

    @Test("a control beats a label with the same words; a role decides between a field and a button")
    func roles() {
        let els = [el(1, "AXTextField", "Поиск"), el(2, "AXButton", "Поиск"), el(3, "AXStaticText", "Поиск")]
        #expect(ElementFinder.decide("Поиск", in: els) == .unique(2))
        #expect(ElementFinder.decide("Поиск", role: "field", in: els) == .unique(1))
        #expect(ElementFinder.decide("поиск", role: "поле", in: els) == .unique(1))
        #expect(ElementFinder.decide("Поиск", role: "кнопка", in: els) == .unique(2))
    }

    @Test("two equal buttons are ambiguous: the model chooses between their refs")
    func ambiguous() {
        let els = [el(4, "AXButton", "Купить"), el(9, "AXButton", "Купить"), el(5, "AXLink", "Корзина")]
        #expect(ElementFinder.decide("купить", in: els) == .ambiguous([4, 9]))
    }

    @Test("partial words, Russian endings and ё match; unrelated titles do not")
    func partial() {
        let els = [el(1, "AXButton", "Отправить сообщение"), el(2, "AXLink", "Настройки"), el(3, "AXButton", "Ещё")]
        #expect(ElementFinder.decide("сообщение", in: els) == .unique(1))
        #expect(ElementFinder.decide("отправь сообщ", in: els) == .unique(1))
        #expect(ElementFinder.decide("еще", in: els) == .unique(3))
        #expect(ElementFinder.decide("удалить", in: els) == .none)
        #expect(ElementFinder.decide("", in: els) == .none)
    }

    @Test("a disabled button loses to an enabled one")
    func disabled() {
        let els = [el(1, "AXButton", "Сохранить", ["недоступна"]), el(2, "AXButton", "Сохранить")]
        #expect(ElementFinder.decide("сохранить", in: els) == .unique(2))
    }

    @Test("scores order exact > word > prefix > substring")
    func scores() {
        let exact = ElementFinder.score(query: "Пуск", title: "пуск")
        let word = ElementFinder.score(query: "пуск", title: "Кнопка пуск")
        let prefix = ElementFinder.score(query: "пуск", title: "Пусковой")
        let inside = ElementFinder.score(query: "пуск", title: "Запуск")
        #expect(exact == 1 && exact > word && word > prefix && prefix > inside && inside > 0.72)
        #expect(ElementFinder.score(query: "файл", title: "Правка") == 0)
    }
}

@Suite("Prompt slicing for providers with token limits")
struct PromptSlicerTests {
    private let commands = [
        PromptSlicer.Command(id: "vol.set", title: "Громкость", phrases: ["(громкость|звук) {n}", "сделай громче"]),
        PromptSlicer.Command(id: "vol.mute", title: "Выключить звук", phrases: ["(выключи|отключи) звук"]),
        PromptSlicer.Command(id: "bright.set", title: "Яркость", phrases: ["яркость {n}"]),
        PromptSlicer.Command(id: "br.tabs.close", title: "Закрыть вкладки", phrases: ["закрой (вкладки|все вкладки)"]),
        PromptSlicer.Command(id: "app.open", title: "Открыть приложение", phrases: ["(открой|запусти) {app}"]),
        PromptSlicer.Command(id: "notes.new", title: "Новая заметка", phrases: ["создай заметку {text}"]),
    ]

    @Test("the commands that share words with the phrase come first, staples fill the rest")
    func commandsForPhrase() {
        let top = PromptSlicer.topCommands(for: "сделай громче", in: commands, k: 3)
        #expect(top == ["vol.set", "app.open"])                        // a staple fills a free place
        let mute = PromptSlicer.topCommands(for: "выключи звук", in: commands, k: 3)
        #expect(mute.first == "vol.mute" && mute.contains("vol.set") && mute.count == 3)
        let tabs = PromptSlicer.topCommands(for: "закрой все вкладки про ютуб", in: commands, k: 2)
        #expect(tabs.first == "br.tabs.close")
        #expect(PromptSlicer.topCommands(for: "сделай громче", in: commands, k: 15).count == 2)   // vol.set + the one staple present
    }

    @Test("the same phrase always gets the same slice")
    func stable() {
        let a = PromptSlicer.topCommands(for: "открой заметки и создай заметку", in: commands)
        let b = PromptSlicer.topCommands(for: "открой заметки и создай заметку", in: commands)
        #expect(a == b && a.first == "notes.new")
    }

    @Test("the front app comes first, then the apps named in the phrase")
    func apps() {
        let apps = [
            PromptSlicer.App(bundleID: "com.apple.Notes", names: ["Notes", "Заметки"]),
            PromptSlicer.App(bundleID: "com.apple.Safari", names: ["Safari", "Сафари"]),
            PromptSlicer.App(bundleID: "ru.keepcoder.Telegram", names: ["Telegram", "Телеграм"]),
        ]
        #expect(PromptSlicer.topApps(for: "напиши в телеграм", in: apps, front: "com.apple.Safari") == ["com.apple.Safari", "ru.keepcoder.Telegram"])
        #expect(PromptSlicer.topApps(for: "открой заметки", in: apps, front: nil) == ["com.apple.Notes"])
        #expect(PromptSlicer.topApps(for: "открой заметки", in: apps, front: "com.unknown") == ["com.apple.Notes"])
    }
}

@Suite("spotlight_search query building")
struct SpotlightQueryTests {
    @Test("words, kind and age become one index query")
    func build() {
        #expect(SpotlightQuery.build(query: "отчёт за май") ==
            #"kMDItemDisplayName == "*отчёт*"cd && kMDItemDisplayName == "*за*"cd && kMDItemDisplayName == "*май*"cd"#)
        #expect(SpotlightQuery.build(query: "договор", kind: "pdf", recentDays: 7) ==
            #"kMDItemDisplayName == "*договор*"cd && kMDItemContentTypeTree == "com.adobe.pdf" && kMDItemFSContentChangeDate >= $time.today(-7)"#)
        #expect(SpotlightQuery.build(query: "", kind: "картинки") == #"kMDItemContentTypeTree == "public.image""#)
        #expect(SpotlightQuery.build(query: "  ") == nil)
    }

    @Test("quotes, backslashes and wildcards in the words cannot break out of the query")
    func escaping() {
        let q = SpotlightQuery.build(query: #"a"b\c*"#) ?? ""
        #expect(q == #"kMDItemDisplayName == "*a\"b\\c\**"cd"#)
    }

    @Test("folder narrows the search; results drop system noise and show the home folder as ~")
    func argsAndResults() {
        #expect(SpotlightQuery.arguments(query: "x", folder: "~/Documents", home: "/Users/u") ==
            ["-onlyin", "/Users/u/Documents", #"kMDItemDisplayName == "*x*"cd"#])
        let out = "/Users/u/Documents/a.pdf\n/Users/u/Library/Caches/x.pdf\n/Applications/B.app\n\n/Users/u/.Trash/old.pdf\n"
        #expect(SpotlightQuery.results(out, home: "/Users/u") == ["~/Documents/a.pdf", "/Applications/B.app"])
        let many = (1...40).map { "/Users/u/f\($0).txt" }.joined(separator: "\n")
        #expect(SpotlightQuery.results(many, home: "/Users/u", limit: 15).count == 15)
    }
}

@Suite("screen_ocr reading order")
struct OCRLayoutTests {
    private func line(_ t: String, x: Double, y: Double, h: Double = 0.02, c: Float = 0.9) -> OCRLine {
        OCRLine(text: t, box: CGRect(x: x, y: y, width: 0.1, height: h), confidence: c)
    }

    @Test("top to bottom, left to right within a row; unsure reads dropped")
    func order() {
        let lines = [
            line("Итого", x: 0.1, y: 0.10),
            line("Заголовок", x: 0.1, y: 0.90),
            line("Цена", x: 0.6, y: 0.50),
            line("Товар", x: 0.1, y: 0.505),
            line("шум", x: 0.5, y: 0.3, c: 0.1),
            line("   ", x: 0.5, y: 0.2),
        ]
        #expect(OCRLayout.readingOrder(lines) == "Заголовок\nТовар · Цена\nИтого")
    }

    @Test("a long screen is cut")
    func limit() {
        let lines = (0..<500).map { line("строка номер \($0)", x: 0.1, y: 1 - Double($0) * 0.0019, h: 0.001) }
        let text = OCRLayout.readingOrder(lines, limit: 200)
        #expect(text.count <= 230 && text.hasSuffix("…"))
    }
}
