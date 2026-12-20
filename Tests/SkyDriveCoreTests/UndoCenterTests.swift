import Foundation
import Testing
@testable import SkyDriveCore

final class TestClock: @unchecked Sendable {
    private let lock = NSLock()
    private var t = Date(timeIntervalSince1970: 1_000_000)
    var now: Date { lock.withLock { t } }
    func advance(_ s: TimeInterval) { lock.withLock { t = t.addingTimeInterval(s) } }
}

final class ChangeLog: @unchecked Sendable {
    private let lock = NSLock()
    private var _titles: [String?] = []
    var titles: [String?] { lock.withLock { _titles } }
    func add(_ s: String?) { lock.withLock { _titles.append(s) } }
}

@Suite("Universal Undo: the stack and the order of taking back")
struct UndoCenterTests {
    private func rec(_ title: String, _ ops: String...) -> UndoRecord {
        UndoRecord(title: title, inverse: ops.map { OpCall($0) })
    }

    @Test("one command is one entry; its steps are taken back newest first, each step's ops in their order")
    func order() throws {
        let u = UndoCenter()
        let e = try #require(u.record(steps: [rec("Громкость 70%", "a1", "a2"), rec("Тёмная тема", "b1"), rec("Wi-Fi", "c1")]))
        #expect(e.inverse.map(\.name) == ["c1", "b1", "a1", "a2"])
        #expect(e.title == "Громкость 70%; Тёмная тема; Wi-Fi")
        #expect(u.count == 1)
    }

    @Test("the newest command comes back first (LIFO), the stack is bounded")
    func lifo() {
        let u = UndoCenter(capacity: 3)
        for i in 1...5 { u.record(title: "c\(i)", steps: [rec("x", "op\(i)")]) }
        #expect(u.count == 3)
        #expect(u.pop()?.title == "c5")
        #expect(u.pop()?.title == "c4")
        #expect(u.latest?.title == "c3")
        #expect(u.pop()?.title == "c3")
        #expect(u.pop() == nil && !u.canUndo)
    }

    @Test("steps with nothing to take back make no entry")
    func empty() {
        let u = UndoCenter()
        #expect(u.record(steps: []) == nil)
        #expect(u.record(steps: [UndoRecord(title: "x", inverse: [])]) == nil)
        #expect(u.latest == nil)
    }

    @Test("an old entry is no longer offered")
    func expiry() {
        let clock = TestClock()
        let u = UndoCenter(lifetime: 600, now: { clock.now })
        u.record(title: "old", steps: [rec("x", "o")])
        clock.advance(300)
        u.record(title: "new", steps: [rec("y", "n")])
        clock.advance(400)                       // «old» is 700 s old, «new» 400 s
        #expect(u.count == 1 && u.latest?.title == "new")
        clock.advance(300)
        #expect(u.latest == nil && u.pop() == nil)
    }

    @Test("the UI hears every change of the top entry")
    func changes() {
        let log = ChangeLog()
        let u = UndoCenter()
        u.onChange = { log.add($0?.title) }
        u.record(title: "a", steps: [rec("x", "1")])
        u.record(title: "b", steps: [rec("y", "2")])
        _ = u.pop()
        _ = u.pop()
        _ = u.pop()                                 // nothing left: no event
        u.record(title: "c", steps: [rec("z", "3")])
        u.clear()
        u.clear()                                   // already empty: no event
        #expect(log.titles == ["a", "b", "a", nil, "c", nil])
    }

    @Test("long titles are cut for the button")
    func longTitle() throws {
        let u = UndoCenter()
        let e = try #require(u.record(steps: [rec(String(repeating: "д", count: 100), "x")]))
        #expect(e.title.count == 71 && e.title.hasSuffix("…"))
    }

    @Test("«отмени», «верни как было» are undo; «отмена», «стоп» and longer commands are not")
    func intent() {
        for s in ["отмени", "Отмени!", "ой, отмени", "отмени пожалуйста", "Верни как было", "верни всё как было", "верни назад",
                  "откати последнее действие", "отмени последнее действие", "undo", "Undo that", "сделай как было", "блин, верни как было"] {
            #expect(UndoIntent.matches(s), "\(s)")
        }
        for s in ["отмена", "стоп", "cancel", "нет", "отмени будильник", "отмени встречу в календаре", "открой калькулятор… нет, отмена",
                  "верни вкладку", "", "отмени отмену"] {
            #expect(!UndoIntent.matches(s), "\(s)")
        }
    }
}
