import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Tabs: duplicates and links for a note")
struct TabToolsTests {
    @Test("one page is one page whatever the anchor, tracking marks, case of the host or default port")
    func canonical() {
        let page = "https://example.com/a?id=7"
        #expect(TabURL.canonical("https://example.com/a?id=7#section-2") == page)
        #expect(TabURL.canonical("https://EXAMPLE.com/a?id=7") == page)
        #expect(TabURL.canonical("https://example.com:443/a?id=7") == page)
        #expect(TabURL.canonical("https://example.com/a?utm_source=tg&id=7&utm_medium=social") == page)
        #expect(TabURL.canonical("https://example.com/a?id=7&fbclid=XYZ&gclid=1") == page)
        #expect(TabURL.canonical("https://example.com/a?UTM_Campaign=x&id=7") == page)
        #expect(TabURL.canonical("https://example.com") == TabURL.canonical("https://example.com/"))
        #expect(TabURL.canonical("https://example.com/?utm_source=a#top") == "https://example.com/")
        // different pages stay different
        #expect(TabURL.canonical("https://example.com/a?id=8") != page)
        #expect(TabURL.canonical("https://example.com/b?id=7") != page)
        #expect(TabURL.canonical("http://example.com/a?id=7") != page)
        #expect(TabURL.canonical("https://www.example.com/a?id=7") != page)
        #expect(TabURL.canonical("https://example.com:8443/a?id=7") != page)
    }

    @Test("blank tabs and browser pages are never duplicates")
    func internalPages() {
        for raw in ["", "   ", "about:blank", "chrome://newtab/", "chrome://settings", "favorites://", "javascript:void(0)", "not a url"] {
            #expect(TabURL.canonical(raw) == nil, "«\(raw)»")
        }
        #expect(TabURL.duplicateIndices(["about:blank", "about:blank", "chrome://newtab/", "chrome://newtab/", ""]).isEmpty)
    }

    @Test("the first tab of each page stays, the later ones are closed, in order")
    func duplicates() {
        let urls = [
            "https://a.com/x",                      // 0 stays
            "https://b.com/",                       // 1 stays
            "https://a.com/x#comments",             // 2 duplicate of 0
            "https://a.com/x?utm_source=tw",        // 3 duplicate of 0
            "https://b.com",                        // 4 duplicate of 1
            "https://a.com/y",                      // 5 stays
            "about:blank",                          // 6 ignored
            "https://a.com/x?page=2",               // 7 another page
            "https://a.com/y?ref_src=twsrc",        // 8 duplicate of 5
        ]
        #expect(TabURL.duplicateIndices(urls) == [2, 3, 4, 8])
        #expect(TabURL.duplicateIndices([]).isEmpty)
        #expect(TabURL.duplicateIndices(["https://a.com"]).isEmpty)
    }

    @Test("a note lists each page once, with a name, only web addresses")
    func pages() {
        let tabs: [(title: String, url: String)] = [
            (title: "Почта", url: "https://mail.example.com/inbox"),
            (title: "Почта (копия)", url: "https://mail.example.com/inbox#new"),
            (title: "", url: "https://news.example.org/a?utm_source=x"),
            (title: "Настройки", url: "chrome://settings"),
            (title: "Пустая", url: "about:blank"),
            (title: "Файл", url: "file:///Users/me/doc.pdf"),
            (title: "Статья", url: "http://example.net/p"),
        ]
        let pages = TabLinks.pages(tabs)
        #expect(pages.map(\.url) == ["https://mail.example.com/inbox", "https://news.example.org/a?utm_source=x", "http://example.net/p"])
        #expect(pages.map(\.title) == ["Почта", "https://news.example.org/a?utm_source=x", "Статья"])
    }

    @Test("the note has a dated title, a list, and nothing from a page can break out of it")
    func html() {
        var cal = Calendar(identifier: .gregorian)
        let utc = TimeZone(identifier: "UTC") ?? .gmt
        cal.timeZone = utc
        let date = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 12)) ?? Date(timeIntervalSince1970: 0)
        #expect(TabLinks.noteTitle(browser: "Safari", date: date, timeZone: utc) == "Ссылки из Safari — 05.12.2026")
        let html = TabLinks.noteHTML(title: "Т <1>", pages: [(title: "A & \"B\" <script>", url: "https://x.com/?a=1&b=2")])
        #expect(html == "<div><b>Т &lt;1&gt;</b></div><div><br></div><ul><li>A &amp; &quot;B&quot; &lt;script&gt; — <a href=\"https://x.com/?a=1&amp;b=2\">https://x.com/?a=1&amp;b=2</a></li></ul>")
        #expect(!html.contains("<script>"))
        #expect(TabLinks.summary(count: 1, browser: "Brave") == "Сохранил 1 ссылку из окна Brave в Заметки")
        #expect(TabLinks.summary(count: 12, browser: "Brave") == "Сохранил 12 ссылок из окна Brave в Заметки")
    }
}
