import Foundation

/// One line Vision read off the screen. `box` is normalized (0…1) with the origin at the bottom-left, as Vision gives it.
public struct OCRLine: Sendable, Equatable {
    public let text: String
    public let box: CGRect
    public let confidence: Float
    public init(text: String, box: CGRect, confidence: Float) {
        self.text = text
        self.box = box
        self.confidence = confidence
    }
}

public enum OCRLayout {
    /// Lines in reading order: top to bottom, and left to right within a row. Lines whose middles are closer than
    /// half a line height count as one row and are joined with « · ». Unsure reads and empty lines are dropped.
    public static func readingOrder(_ lines: [OCRLine], minConfidence: Float = 0.3, limit: Int = 8000) -> String {
        let kept = lines.filter { $0.confidence >= minConfidence && !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }
        let sorted = kept.sorted { $0.box.midY > $1.box.midY }
        var rows: [[OCRLine]] = []
        for l in sorted {
            if var last = rows.last, let ref = last.first,
               abs(ref.box.midY - l.box.midY) < max(ref.box.height, l.box.height) * 0.5 {
                last.append(l)
                rows[rows.count - 1] = last
            } else {
                rows.append([l])
            }
        }
        var out: [String] = []
        var size = 0
        for row in rows {
            let line = row.sorted { $0.box.minX < $1.box.minX }.map { $0.text.trimmingCharacters(in: .whitespaces) }.joined(separator: " · ")
            size += line.count + 1
            if size > limit { out.append("…"); break }
            out.append(line)
        }
        return out.joined(separator: "\n")
    }
}
