import Foundation
import Testing
@testable import SkyDriveCore

// Pure logic: script timeouts, the route memo, trace masking, release checksums.

@Suite("Runtime reliability and privacy (pure)")
struct ReliabilityPrivacyTests {
    @Test("every plain script gets an Apple Event timeout; scripts with top-level declarations are left alone")
    func scriptTimeout() {
        #expect(ScriptTimeout.guarded("output volume of (get volume settings)", seconds: 12)
            == "with timeout of 12 seconds\noutput volume of (get volume settings)\nend timeout")
        let tryBlock = "tell application \"Finder\"\ntry\nreturn 1\non error\nreturn 0\nend try\nend tell"
        #expect(ScriptTimeout.guarded(tryBlock).hasPrefix("with timeout of"))
        for src in ["on run\nreturn 1\nend run", "property x : 1\nreturn x", "use framework \"Foundation\"\nreturn 1",
                    "with timeout of 1 second\nreturn 1\nend timeout", "  to greet()\nend greet"] {
            #expect(ScriptTimeout.guarded(src) == src, "\(src)")
        }
    }

    @Test("the route memo asks once per text and policy, and forgets after its lifetime")
    func routeMemo() {
        final class Clock: @unchecked Sendable { var t = Date(timeIntervalSince1970: 0) }
        let clock = Clock()
        var calls = 0
        let memo = RouteMemo<String?>(capacity: 2, lifetime: 5, now: { clock.t })
        func ask(_ s: String, _ p: String = "all") -> String? { memo.value(s, policy: p) { calls += 1; return $0 == "miss" ? nil : $0.uppercased() } }
        #expect(ask("открой") == "ОТКРОЙ" && ask("открой") == "ОТКРОЙ" && calls == 1)
        #expect(ask("miss") == nil && ask("miss") == nil && calls == 2)        // a miss is remembered too
        #expect(ask("открой", "simple") == "ОТКРОЙ" && calls == 3)              // another policy is another answer
        _ = ask("x"); _ = ask("y")                                             // capacity 2: «открой» is gone
        #expect(ask("открой") == "ОТКРОЙ" && calls == 6)
        clock.t = clock.t.addingTimeInterval(6)
        #expect(ask("открой") == "ОТКРОЙ" && calls == 7)
    }

    @Test("traces on disk keep no dictated texts, long quotes or keys; everyday commands stay readable")
    func traceMasking() {
        let message = "привет, я опаздываю минут на двадцать, начинайте без меня пожалуйста"
        let t = CommandTrace(inputText: "напиши Маше \(message)", routeName: "msg.send", status: .succeeded,
                             outputSummary: "Отправлено: «\(message)»", errorMessage: nil,
                             events: [TraceEvent(stage: .confirmationAsked, offsetMs: 1, detail: "Отправить сообщение: «\(message)» key=sk-ant-abcdefghijklmnop1234")],
                             planSource: "reflex")
        let m = TracePrivacy.masked(t, full: false)
        #expect(!m.inputText.contains("опаздываю") && m.inputText.contains("симв."))
        #expect(m.outputSummary == "Отправлено: «‹\(message.count) симв.›»")
        let detail = m.events.first?.detail ?? ""
        #expect(!detail.contains("опаздываю") && !detail.contains("sk-ant-abcdefghijklmnop1234"))
        #expect(m.id == t.id && m.status == t.status && m.events.count == 1 && m.events[0].stage == .confirmationAsked)
        let plain = CommandTrace(inputText: "открой Brave", routeName: "app.open", status: .succeeded, outputSummary: "Открыто: «Brave»")
        #expect(TracePrivacy.masked(plain, full: false).inputText == "открой Brave")
        #expect(TracePrivacy.masked(plain, full: false).outputSummary == "Открыто: «Brave»")
        #expect(TracePrivacy.masked(t, full: true) == t)
        #expect(TracePrivacy.clean("незакрытая «" + String(repeating: "я", count: 60)) == "незакрытая «‹60 симв.›")
    }

    @Test("a release checksum is found in a digest, a SHA256SUMS file or the notes, and only for its own zip")
    func checksums() {
        let h = String(repeating: "ab", count: 32)
        let other = String(repeating: "cd", count: 32)
        #expect(ReleaseChecksum.fromDigest("sha256:" + h.uppercased()) == h)
        #expect(ReleaseChecksum.fromDigest("sha256:123") == nil && ReleaseChecksum.fromDigest(nil) == nil)
        #expect(ReleaseChecksum.find(for: "SkyDrive-1.0.zip", in: "\(other)  SkyDrive-0.9.zip\n\(h)  SkyDrive-1.0.zip\n") == h)
        #expect(ReleaseChecksum.find(for: "SkyDrive-1.0.zip", in: "\(h) *SkyDrive-1.0.zip") == h)
        #expect(ReleaseChecksum.find(for: "SkyDrive-1.0.zip", in: "SHA256 (SkyDrive-1.0.zip) = \(h)") == h)
        #expect(ReleaseChecksum.find(for: "SkyDrive-1.0.zip", in: h + "\n") == h)
        #expect(ReleaseChecksum.find(for: "SkyDrive-1.0.zip", in: "## Что нового\n- SkyDrive-1.0.zip — sha256 `\(h)`") == h)
        #expect(ReleaseChecksum.find(for: "SkyDrive-1.0.zip", in: "\(other)  SkyDrive-0.9.zip") == nil)
        #expect(ReleaseChecksum.find(for: "SkyDrive-1.0.zip", in: "Исправлены ошибки") == nil)
    }
}
