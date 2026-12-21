import Foundation
import SkyDriveCore

/// End-to-end smoke test for a packaged build. Fixed input, temporary storage,
/// no real apps, settings, network, audio, timers or volume changes.
enum AgentSelfTest {
    private final class Recorder: OperationHandler {
        let ops = ["timer.start", "vol.change"]
        let steps = Guarded<[String]>([])
        func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }
        func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
            let value = op["seconds"] ?? op["delta"] ?? ""
            steps.withLock { $0.append("\(op.name) \(value)") }
            return HandActionResult(tier: .urlAndWorkspace, summary: op.name)
        }
    }

    static func run() async -> Bool {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("SkyDrive-test-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let store = RoutineStore(root: root)
        let fixture = AppEntry(bundleID: "test.Notes", englishName: "Notes", localizedName: "Заметки",
                               aliases: ["Заметки"], appURL: root.appendingPathComponent("Notes.app"),
                               urlSchemes: [], hasScriptingDictionary: false)
        let recorder = Recorder()
        let library = CommandLibrary.load(includeUser: false, knownOps: OpRegistry.allKnownOps)
        let rt = SkyDriveRuntime(catalog: AppCatalog(entries: [fixture]), store: nil,
                                 traceRecorder: TraceRecorder(logFileURL: nil), library: library,
                                 registry: OpRegistry(handlers: [recorder]), routineStore: store)
        let hand = await rt.engine.urlHand
        hand.interceptor = { event in
            if case .openApp(let app) = event { recorder.steps.withLock { $0.append(app.bundleID) } }
            else { recorder.steps.withLock { $0.append("unexpected") } }
            return true
        }
        rt.router.policy.simpleOnly = true
        guard rt.router.libraryMatch("громкость 30") != nil else {
            print("FAIL command resources")
            return false
        }

        let input = "Когда я говорю фокус, открой Заметки, сделай звук потише и поставь таймер на 25 минут"
        let task = Task { await rt.run(command: input) }
        defer { task.cancel() }
        for _ in 0..<250 {
            if rt.broker.pending != nil { break }
            try? await Task.sleep(for: .milliseconds(10))
        }
        guard rt.broker.pending?.items.count == 3, recorder.steps.withLock({ $0.isEmpty }), store.load().isEmpty,
              rt.broker.handleSpoken("да", spoken: true), await task.value.trace.status == .succeeded,
              store.load().first?.phrase == "фокус", recorder.steps.withLock({ $0.isEmpty }) else {
            print("FAIL scenario review")
            return false
        }
        let run = await rt.run(command: "Фокус!")
        guard run.trace.status == .succeeded, run.trace.modelCalls == 0,
              recorder.steps.withLock({ $0 == ["test.Notes", "vol.change -10", "timer.start 1500"] })
        else { print("FAIL ordered steps"); return false }
        print("PASS teach=3 before_approval=0 after_save=0 triggered=3 model=off microphone=off")
        return true
    }
}
