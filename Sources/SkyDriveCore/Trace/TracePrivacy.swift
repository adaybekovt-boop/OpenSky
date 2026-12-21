import Foundation

/// What a trace may keep on disk (traces.jsonl, the history table). By default: no text dictated or typed for someone
/// else (only its length, as in the step log), no long quoted texts (a message, a page, a selection), no keys or tokens.
/// `skydrive.privacy.fullTraces = true` keeps everything, for debugging on one's own Mac.
public enum TracePrivacy {
    public static let fullTextKey = "skydrive.privacy.fullTraces"
    public static var storesFullText: Bool { UserDefaults.standard.bool(forKey: fullTextKey) }

    /// Quoted texts longer than this are replaced by their length.
    static let quoteLimit = 40

    public static func masked(_ t: CommandTrace, full: Bool = TracePrivacy.storesFullText) -> CommandTrace {
        guard !full else { return t }
        let events = t.events.map { e in
            TraceEvent(id: e.id, stage: e.stage, offsetMs: e.offsetMs, timestamp: e.timestamp, detail: e.detail.map(clean))
        }
        var m = CommandTrace(id: t.id, inputText: StepRecord.safeText(t.inputText, op: t.routeName ?? ""), startedAt: t.startedAt,
                             routeName: t.routeName, handTier: t.handTier, status: t.status,
                             outputSummary: t.outputSummary.map(clean), errorMessage: t.errorMessage.map(clean),
                             events: events, planSource: t.planSource)
        m.latencySchemaVersion = t.latencySchemaVersion
        return m
    }

    /// Secrets masked; «…» and "…" quotes longer than `quoteLimit` become «‹N симв.›».
    public static func clean(_ s: String) -> String {
        var out = ""
        var quote: String?
        var closing: Character = "»"
        for ch in s {
            if var q = quote {
                if ch == closing {
                    out += q.count > quoteLimit ? "‹\(q.count) симв.›" : q
                    out.append(ch)
                    quote = nil
                } else {
                    q.append(ch)
                    quote = q
                }
            } else {
                out.append(ch)
                if ch == "«" { quote = ""; closing = "»" } else if ch == "\"" { quote = ""; closing = "\"" }
            }
        }
        if let q = quote { out += q.count > quoteLimit ? "‹\(q.count) симв.›" : q }
        return Secrets.redact(out)
    }
}
