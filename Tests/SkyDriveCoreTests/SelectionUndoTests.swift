import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Taking back a replaced selection")
struct SelectionUndoTests {
    @Test("the inserted text is found once; absent, empty or repeated text is not touched")
    func locate() {
        let value = "Здравствуйте, Анна! Встреча во вторник."
        #expect(SelectionUndo.locate("Встреча во вторник.", in: value) == NSRange(location: 20, length: 19))
        #expect(SelectionUndo.locate("в среду", in: value) == nil)
        #expect(SelectionUndo.locate("", in: value) == nil)
        #expect(SelectionUndo.locate("а", in: "а и а") == nil)                // twice: which one is ours?
        #expect(SelectionUndo.locate("аа", in: "ааа") == nil)                 // overlapping counts as twice
        #expect(SelectionUndo.locate("x", in: "x") == NSRange(location: 0, length: 1))
        // emoji and combining marks: ranges are in UTF-16 units, as Accessibility counts them
        #expect(SelectionUndo.locate("б", in: "😀а б") == NSRange(location: 4, length: 1))
    }

    @Test("the record asks for sel.undo with both texts, and the op is known to the registry")
    func record() {
        let r = SelectionUndo.record(title: "Выделение заменено", inserted: "новое", original: "старое")
        #expect(r.inverse == [OpCall("sel.undo", ["inserted": "новое", "original": "старое"])])
        #expect(OpRegistry.allKnownOps.contains("sel.undo"))
    }
}
