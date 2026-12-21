import Foundation
import Testing
@testable import SkyDriveCore

/// Only substitutes the OS script runner. The real command handlers still emit and check each read/write.
final class AstraDevice: Sendable {
    struct Device {
        var volume = 50
        var muted = false
        var writes: [String] = []
        var reminder: String?
        var ignoreWrite = false
        var corruptRead = false
        var loseReply = false
        var changeTitle = false
    }
    let state = Guarded(Device())

    func run(_ script: String) throws -> String {
        try state.withLock { device in
            switch script {
            case "output volume of (get volume settings)": return device.corruptRead ? "?" : String(device.volume)
            case "output muted of (get volume settings)": return device.corruptRead ? "?" : String(device.muted)
            default: break
            }
            device.writes.append(script)
            let last = script.split(separator: " ").last.map(String.init) ?? ""
            if script.hasPrefix("set volume output volume "), let level = Int(last) {
                if !device.ignoreWrite { device.volume = level }
            } else if script.hasPrefix("set volume output muted "), let flag = Bool(last) {
                if !device.ignoreWrite { device.muted = flag }
            } else if script.contains("make new reminder") {
                if !device.ignoreWrite {
                    device.reminder = device.changeTitle ? "другое" : script.firstMatch(of: /name:"([^"]+)"/).map { String($0.1) }
                }
                if device.loseReply { throw ScriptHand.lostResponse }
                guard script.contains("id of createdReminder"), script.contains("name of createdReminder"),
                      script.contains("due date of createdReminder") else { return "" }
                return device.reminder ?? ""
            } else { throw HandError.actionFailed("Неожиданное действие") }
            if device.loseReply { throw ScriptHand.lostResponse }
            return ""
        }
    }

    func runtime(_ stub: StubProvider, events: AstraEvents = AstraEvents()) async -> SkyDriveRuntime {
        let rt = await astraRuntime(AstraWindow(), stub, events: events, registry: OpRegistry(handlers: [SystemOps(), PIMOps()]))
        rt.scriptHand.interceptor = { try self.run($0) }
        return rt
    }
}

@Suite struct AstraNativeTests {
    @Test func requireVolumeReadbackAndPreserveUndo() async {
        for command in ["Поставь громкость на 35 процентов", "Сделай потише", "Погромче", "Выключи звук"] {
            for fault in ["ok", "ignored", "invalid", "timeout"] {
                let fake = AstraDevice()
                fake.state.withLock {
                    $0.ignoreWrite = fault == "ignored"
                    $0.corruptRead = fault == "invalid"
                    $0.loseReply = fault == "timeout"
                }
                let stub = StubProvider(turns: [])
                let rt = await fake.runtime(stub)
                let out = await rt.run(command: command)
                let good = fault == "ok"
                #expect(out.trace.status == (good ? .succeeded : .failed), "\(fault) \(command)")
                #expect(fake.state.withLock { $0.writes.count } == (fault == "invalid" ? 0 : 1))
                #expect((rt.undoTitle != nil) == good)
                if good {
                    let reversed = await rt.undo()
                    #expect(reversed?.trace.status == .succeeded)
                    #expect(fake.state.withLock { $0.volume == 50 && !$0.muted && $0.writes.count == 2 })
                } else {
                    #expect(out.reply == nil && out.trace.offsetMs(for: .visibleResult) == nil)
                }
                #expect(stub.requests.isEmpty)
            }
        }
    }

    @Test func oneReminderWithVerifiedTitleAndTimeOrHonestFailure() async {
        for fault in ["ok", "ignored", "title", "timeout"] {
            let fake = AstraDevice()
            fake.state.withLock {
                $0.ignoreWrite = fault == "ignored"
                $0.changeTitle = fault == "title"
                $0.loseReply = fault == "timeout"
            }
            let stub = StubProvider(turns: [])
            let rt = await fake.runtime(stub)
            let out = await rt.run(command: "Напомни завтра в девять утра позвонить маме")
            #expect(out.trace.status == (fault == "ok" ? .succeeded : .failed), "\(fault)")
            let scripts = fake.state.withLock { $0.writes }
            #expect(scripts.count == 1 && stub.requests.isEmpty)
            #expect(scripts.first?.contains("time of requestedDate to 32400") == true)
            #expect(scripts.first?.contains("due date of createdReminder") == true)
            if fault == "ok" {
                #expect(fake.state.withLock { $0.reminder } == "позвонить маме")
                #expect(out.reply?.contains("09:00") == true)
            } else { #expect(out.reply == nil) }
        }
    }
}

extension AstraNativeTests {
    @Test func requireTheFrontFinderFolder() async {
        for scenario in ["correct", "wrongPath", "frontChanged", "noAccess"] {
            let w = AstraWindow()
            let calls = Guarded(0)
            let stub = StubProvider(turns: [])
            let rt = await astraRuntime(w, stub, registry: OpRegistry(handlers: [FileOps()]))
            let hand = await rt.engine.urlHand
            hand.interceptor = { action in
                guard case .openURL(let url, _) = action else { return true }
                calls.withLock { $0 += 1 }
                w.state.withLock { s in
                    s.permission = scenario != "noAccess"
                    if scenario != "frontChanged" { s.bundle = "com.apple.finder"; s.app = "Finder" }
                    s.page = BrowserObservation(document: scenario == "wrongPath" ? "file:///other/Downloads/" : url.absoluteString)
                }
                return true
            }
            let out = await rt.run(command: "Открой загрузки")
            #expect(out.trace.status == (scenario == "correct" ? .succeeded : .failed))
            #expect((out.trace.offsetMs(for: .visibleResult) != nil) == (scenario == "correct"))
            #expect(stub.requests.isEmpty && calls.withLock { $0 } == 1)
        }
    }
}
