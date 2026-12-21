import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Offline routing and latency boundaries (mock only)")
struct LatencyV2Tests {
    @Test func sampleAnchorSelectsActualBlockEvenWhenCallbacksAreDelayed() {
        let t = ContinuousClock.now
        var timeline = AudioCaptureTimeline()
        timeline.append(count: 800, capturedAt: t) // 50ms of audio
        timeline.append(count: 800, capturedAt: t.advanced(by: .milliseconds(150)))
        #expect(timeline.instant(endSample: 400) == t.advanced(by: .milliseconds(-25)))
        #expect(timeline.instant(endSample: 800) == t)
        #expect(timeline.instant(endSample: 1200) == t.advanced(by: .milliseconds(125)))
        #expect(timeline.instant(endSample: 1601) == nil)
        timeline.reset()
        #expect(timeline.instant(endSample: 800) == nil)
        for i in 0..<257 { timeline.append(count: 16, capturedAt: t.advanced(by: .milliseconds(i))) }
        #expect(timeline.instant(endSample: 16) == nil)
        #expect(timeline.instant(endSample: 32) == t.advanced(by: .milliseconds(1)))
    }

    @Test func previewsCacheMissesWithoutReplayingAnAction() {
        var memo = InterimPreviewMemo<String?>()
        var calls = 0
        func resolve(_ text: String) -> String? {
            calls += 1
            return text == "?" ? nil : text
        }
        let fixture = ["открой", "открой", "открой A", "открой A", "?", "?", "открой B", "открой B"]
        let outputs = fixture.map { memo.preview($0, using: resolve) }
        #expect(outputs == fixture.map { $0 == "?" ? nil : $0 })
        #expect(calls == 4)
        memo.reset()
        _ = memo.preview("открой B", using: resolve)
        #expect(calls == 5)
    }

    @Test func memoLookupSeparatesAMissFromNothingRemembered() {
        var memo = InterimPreviewMemo<String?>()
        #expect(memo.cached("?") == nil)               // nothing remembered
        memo.store("?", nil)                           // a remembered preview miss
        let hit = memo.cached("?")
        #expect(hit != nil)
        #expect(hit! == nil)
        #expect(memo.cached("другое") == nil)
        memo.store("открой A", "plan")
        #expect(memo.cached("?") == nil)               // one entry per capture: the newer text replaced it
        #expect(memo.cached("открой A")! == "plan")
    }

    @Test func voiceMismatchRetainsRealOriginAndPersistsOnce() async throws {
        let t = ContinuousClock.now.advanced(by: .seconds(-1))
        let anchors = try #require(LiveVoiceMarks(speechEnd: t, vadDetected: t.advanced(by: .milliseconds(480)),
            asrStarted: t.advanced(by: .milliseconds(515)), textReady: t.advanced(by: .milliseconds(562))))
        var v = SkyDriveRuntime.VoiceTiming(vadPauseMs: 480, asrMs: 47)
        v.capture = anchors
        let recorder = TraceRecorder(logFileURL: nil)
        let rt = SkyDriveRuntime(catalog: AppCatalog(entries: []), store: nil, traceRecorder: recorder,
                                 library: nil, registry: OpRegistry(handlers: []))
        let trace = await rt.run(command: "фынмэла", voice: v).trace
        #expect(trace.status == .failed)
        #expect(trace.offsetMs(for: .asrStarted) == 515)
        #expect(trace.offsetMs(for: .textReady) == 562)
        #expect((trace.offsetMs(for: .failed) ?? 0) >= 1000)
        #expect(trace.textToFirstActionMs == nil && trace.speechToVisibleResultMs == nil)
        let saved = await recorder.all()
        #expect(saved.count == 1 && saved.first?.id == trace.id)
    }

    @Test func successfulCompletionAndConfirmationAreNotVisualEvidence() async {
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil),
                                     registry: OpRegistry(handlers: []))
        let plan = ExecutionPlan(inputText: "mock", routeName: "reply", confidence: 1,
            steps: [PlanStep(id: "1", action: .op(OpCall("reply", ["text": "ответ"])), description: "reply")])
        let t = await engine.execute(plan: plan).trace
        #expect(t.status == .succeeded && t.textToCompletedMs != nil && t.textToFirstActionMs != nil)
        #expect(t.textToVisibleResultMs == nil)
        let s = TraceSession(voiceInputText: "mock", vadPauseMs: 10, asrMs: 3)
        let confirmation = s.finish(status: .requiresConfirmation)
        #expect(confirmation.speechToCompletedMs == nil && confirmation.textToCompletedMs == nil)
        #expect(confirmation.speechToFirstActionMs == nil && confirmation.speechToVisibleResultMs == nil)
    }

    @Test func effectOnFirstWaveIsNotCompletionOfLaterWave() async throws {
        struct Handler: OperationHandler {
            let ops = ["mock.visible", "mock.wait"]
            func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }
            func perform(_ op: OpCall, context: ExecContext) async throws -> HandActionResult {
                context.markFirst()
                if op.name == "mock.wait" { try await Task.sleep(for: .milliseconds(40)) }
                return HandActionResult(tier: .urlAndWorkspace, summary: "fixture",
                    visualEvidence: .targetActive)
            }
        }
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil),
                                     registry: OpRegistry(handlers: [Handler()]))
        let plan = ExecutionPlan(inputText: "mock", routeName: "test", confidence: 1, steps: [
            PlanStep(id: "a", action: .op(OpCall("mock.visible")), description: "A"),
            PlanStep(id: "b", action: .op(OpCall("mock.wait")), dependsOn: ["a"], description: "B")
        ])
        let trace = await engine.execute(plan: plan).trace
        #expect(trace.status == .succeeded)
        let a = try #require(trace.textToFirstActionMs)
        let b = try #require(trace.textToVisibleResultMs)
        let c = try #require(trace.textToCompletedMs)
        #expect(a <= b && c - b >= 30)
        #expect(trace.events.filter { $0.stage == .visibleResult }.count == 1)
    }
}
