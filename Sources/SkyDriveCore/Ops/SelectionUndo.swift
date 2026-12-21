import Foundation

/// Taking back a replaced selection: the text that was put in is found again in the field, and only if it is there exactly once.
enum SelectionUndo {
    /// The UTF-16 range of `inserted` in `value`, or nil when it is empty, absent, or occurs more than once
    /// (then it is unclear which one is ours and nothing is touched).
    static func locate(_ inserted: String, in value: String) -> NSRange? {
        guard !inserted.isEmpty else { return nil }
        let text = value as NSString
        let first = text.range(of: inserted)
        guard first.location != NSNotFound else { return nil }
        let next = first.location + 1
        guard next <= text.length else { return first }
        let again = text.range(of: inserted, options: [], range: NSRange(location: next, length: text.length - next))
        return again.location == NSNotFound ? first : nil
    }

    static func record(title: String, inserted: String, original: String) -> UndoRecord {
        UndoRecord(title: title, inverse: [OpCall("sel.undo", ["inserted": inserted, "original": original])])
    }
}
