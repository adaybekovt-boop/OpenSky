import AppKit
import Foundation
import AVFoundation
import QuartzCore
import Testing
@testable import SkyDriveCore
@testable import SkyDriveUI

@Suite("Launch and command delivery")
struct LaunchTests {
    private func isolatedRuntime() -> SkyDriveRuntime {
        let app = AppEntry(bundleID: "com.brave.Browser", englishName: "Brave Browser", localizedName: "Brave",
                           aliases: ["Brave", "Брейв"], appURL: URL(fileURLWithPath: "/test/Brave.app"),
                           urlSchemes: [], hasScriptingDictionary: false)
        return SkyDriveRuntime(catalog: AppCatalog(entries: [app]), store: nil, traceRecorder: TraceRecorder(logFileURL: nil),
                               library: nil, registry: OpRegistry(handlers: []))
    }

    @Test @MainActor func coldInput() async throws {
        let rt = isolatedRuntime()
        let hand = await rt.engine.urlHand
        hand.interceptor = { _ in true }
        await rt.engine.trackFixtureActivations()
        var loads = 0
        var attached = 0
        let vm = SkyDriveViewModel(makeRuntime: { loads += 1; await Task.yield(); return rt })
        vm.onRuntimeReady = { _ in await Task.yield(); attached += 1 }
        let setup = SetupModel(viewModel: vm)
        let before = setup.state(.microphone)
        vm.inputText = "открой Brave"
        vm.executeCurrentInput()
        #expect(vm.uiState == .running)
        await vm.bootstrap()
        await vm.waitForCurrentCommand()
        #expect(setup.state(.microphone) == before)      // a command never touches the setup screen
        #expect(loads == 1 && attached == 1)
        #expect(vm.traces.count == 1)
        let trace = try #require(vm.traces.first)
        #expect(trace.status == .succeeded && trace.routeName == "app.open")
        #expect(trace.modelCalls == 0 && trace.textToFirstActionMs != nil)
        #expect(trace.outputSummary?.contains("перехвачено") == true)
    }

    @Test @MainActor func closeCancelsEarlyIntent() async {
        let rt = isolatedRuntime()
        let hand = await rt.engine.urlHand
        hand.interceptor = { _ in true }
        let vm = SkyDriveViewModel(makeRuntime: { rt })
        vm.requestListening()
        #expect(vm.isStartingVoice)
        vm.inputClosed()
        #expect(!vm.isStartingVoice && !vm.isListening)
        vm.execute(command: "открой Brave")
        vm.inputClosed()
        await vm.waitForCurrentCommand()
        #expect(vm.traces.isEmpty)
        #expect(await rt.traceRecorder.all().isEmpty)
    }

    @Test @MainActor func vadFailureIsVisible() async throws {
        let rt = isolatedRuntime()
        let vm = SkyDriveViewModel(makeRuntime: { rt })
        await vm.bootstrap()
        let controller = try #require(vm.voiceController)
        vm.isListening = true
        try await controller.startListening(using: { emit in
            emit(AudioChunk(samples: [0])) // no VAD model loaded
            return 0
        })
        for _ in 0..<100 where vm.uiState != .error { try await Task.sleep(for: .milliseconds(10)) }
        #expect(vm.uiState == .error && vm.statusMessage.contains("VAD"))
        #expect(!vm.isListening)
        #expect(await controller.isCurrentlyListening() == false)
    }

    @Test func failedStartIsRetryable() async throws {
        // This probe must never record audio or request permission.
        let runtime = SkyDriveRuntime(catalog: AppCatalog(entries: []), store: nil, traceRecorder: TraceRecorder(logFileURL: nil), library: nil)
        let vc = VoiceSessionController(runtime: runtime)
        for _ in 0..<2 {
            do { _ = try await vc.startListening(using: { _ in throw MicrophoneError.permissionDenied }); Issue.record("Reported a start without a microphone") }
            catch is MicrophoneError {}
            #expect(await vc.isCurrentlyListening() == false)
            let mic = await vc.microphone; #expect(!mic.isRecording)
        }
        await vc.stopListening()
    }

    @Test @MainActor func setupNeverBlocksTheStart() {
        let setup = SetupModel(viewModel: SkyDriveViewModel())
        setup.preview([:])
        #expect(setup.canStart && !setup.recommendedReady)        // nothing done: typing still works, «Начать» is there
        setup.preview([.microphone: .done, .accessibility: .done, .voice: .working(0.5)])
        #expect(setup.canStart && !setup.recommendedReady)        // the voice model is still downloading in the background
        setup.preview([.microphone: .done, .accessibility: .done, .voice: .done, .screenRecording: .missing])
        #expect(setup.canStart && setup.recommendedReady)         // the optional ones never matter
        #expect(SetupItem.allCases.filter(\.isRecommended) == [.microphone, .accessibility, .voice])
        #expect(!SetupItem.allCases.map(\.rawValue).contains("key"))     // the cloud model is never a step of the first run
    }

    @Test @MainActor func mainAndSpareServicesCanBeReplacedAndSwapped() {
        let groq = ProviderCatalog.preset(.groq), claude = ProviderCatalog.preset(.anthropic)
        let main = ProviderSlotModel(slot: ModelSlot(providerID: .groq, model: groq.fastModel, baseURL: groq.baseURL))
        let spare = ProviderSlotModel(slot: ModelSlot(providerID: .anthropic, model: claude.fastModel, baseURL: claude.baseURL), role: .smart)
        let first = main.slot, second = spare.slot
        main.apply(second)
        spare.apply(first)
        #expect(main.slot == second && spare.slot == first)           // whole choices change places, nothing is reset to a default
        #expect(main.modelName == "claude-haiku-5-5" && spare.modelName == groq.fastModel)
        #expect(main.keyDraft.isEmpty && main.probe == nil && main.models.isEmpty)
    }

    @Test func riskyRepeatNeedsNewConsent() async {
        let handler = CountingHandler(ops: ["msg.send"])
        let yes = ScriptedConfirmation(answer: true)
        let engine = ExecutionEngine(traceRecorder: TraceRecorder(logFileURL: nil), registry: OpRegistry(handlers: [handler]), confirmation: yes)
        func plan(_ op: String) -> ExecutionPlan {
            ExecutionPlan(inputText: op, routeName: op, confidence: 1, steps: [PlanStep(id: "s", action: .op(OpCall(op)), description: op)])
        }
        let first = await engine.execute(plan: plan("msg.send"))
        #expect(first.trace.status == .succeeded && yes.asked.count == 1)
        let no = ScriptedConfirmation(answer: false)
        await engine.configure(confirmation: .some(no))
        let second = await engine.execute(plan: plan("agent.repeat"))
        #expect(second.trace.status == .cancelled)
        #expect(no.asked.count == 1)
        #expect(handler.count == 1)
    }

    @Test @MainActor func cursorResetsBetweenRuns() {
        let cursor = AgentCursor()
        func count(_ name: String, in layer: CALayer) -> Int {
            (layer.animation(forKey: name) == nil ? 0 : 1)
                + (layer.sublayers ?? []).reduce(0) { $0 + count(name, in: $1) }
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }
        for _ in 0..<2 {
            cursor.startBreathing()
            cursor.startBreathing()
            cursor.setThinking(true)
            cursor.fly(to: CGPoint(x: 810, y: 120), speed: .normal)
            cursor.click()
            // With Reduce Motion on (as on some build machines) the cursor animates nothing, by design.
            let on = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0 : 1
            #expect(count("breath", in: cursor.holder) == 2 * on)
            #expect(count("spin", in: cursor.holder) == on)
            #expect(count("ripple", in: cursor.holder) == on)
            cursor.cancelFlight()
            cursor.removeAllAnimations()
            for key in ["breath", "spin", "fly", "squeeze", "ripple"] {
                #expect(count(key, in: cursor.holder) == 0)
            }
        }
    }

    @Test @MainActor func stopMonitorIgnoresSyntheticInput() throws {
        let monitor = StopMonitor()
        var stops = 0
        monitor.onDoubleEsc = { stops += 1 }
        let event = try #require(CGEvent(source: nil))
        SyntheticEvent.tag(event)
        monitor.handle(type: .mouseMoved, event: event)
        #expect(!monitor.gate.isActive)
        let user = try #require(CGEvent(source: nil))
        monitor.handle(type: .mouseMoved, event: user)
        #expect(monitor.gate.isActive)
        monitor.feedKey(code: 53, at: 1)
        monitor.feedKey(code: 53, at: 1.2)
        #expect(stops == 1)
    }

    @Test(.enabled(if: ProcessInfo.processInfo.environment["SKYDRIVE_TEST_WAV"] != nil))
    @MainActor func offlineAudio() async throws {
        guard let path = ProcessInfo.processInfo.environment["SKYDRIVE_TEST_WAV"] else { return }
        let rt = SkyDriveRuntime(catalog: AppScanner().scan(), store: nil, traceRecorder: TraceRecorder(logFileURL: nil), library: .load(includeUser: false, knownOps: OpRegistry.allKnownOps))
        let vm = SkyDriveViewModel(makeRuntime: { rt })
        await vm.bootstrap()
        let vc = try #require(vm.voiceController)
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        try #require(file.processingFormat.sampleRate == 16000 && file.processingFormat.channelCount == 1)
        let buf = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buf)
        let samples = Array(UnsafeBufferPointer(start: buf.floatChannelData![0], count: Int(buf.frameLength)))
        let audio = [Float](repeating: 0, count: 3200) + samples + [Float](repeating: 0, count: 17600)
        _ = try await vc.prepareAll(warmMic: false)
        let results = try await vc.replayAudioStream(samples16k: audio, executeAction: false, runInterimPasses: false)
        #expect(results.count == 1)
        let result = try #require(results.first)
        let plan = try #require(rt.router.route(result.finalTranscript))
        print("offline VAD=\(result.vadPauseMs) ms, route=\(plan.routeName)")
        try #require(plan.steps.count == 1)
        guard case .openApp(let app) = plan.steps.first?.action else { Issue.record("Wrong action"); return }
        try #require(app.bundleID.lowercased() == "com.brave.browser")
        let hand = await rt.engine.urlHand; hand.interceptor = { _ in true }
        await rt.engine.trackFixtureActivations()
        let out = await rt.run(command: result.finalTranscript, voice: .init(vadPauseMs: result.vadPauseMs, asrMs: result.asrDurationMs))
        #expect(out.stepResults.first?.detail == "intercepted")
        // Feed the actual live consumer too. Unknown or misheard audio must not cause real actions.
        await rt.setDryRun(true, persist: false)
        vm.isListening = true
        try await vc.startListening(using: { emit in
            for i in stride(from: 0, to: audio.count, by: 512) {
                emit(AudioChunk(samples: Array(audio[i..<min(audio.count, i + 512)])))
            }
            return 0
        })
        for _ in 0..<500 where vm.traces.isEmpty && vm.uiState != .error { try await Task.sleep(for: .milliseconds(20)) }
        await vc.stopListening()
        let trace = try #require(vm.traces.first)
        #expect(vm.traces.count == 1 && !vm.isListening && vm.uiState == .ready)
        #expect(trace.status == .succeeded && trace.routeName == "app.open" && trace.modelCalls == 0)
        #expect(trace.speechToVadEndMs != nil && trace.textToFirstActionMs == nil)
        print("handoff=\(out.stepResults.first?.detail ?? "none") bundle=\(app.bundleID) streaming=\(trace.status) dryRun=true")
    }
}
