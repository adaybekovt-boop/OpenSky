import Foundation
import SkyDriveCore
import Testing

extension ExecutionEngine {
    /// An intercepted launch has to change the simulated front app as well.
    func trackFixtureActivations(_ active: Guarded<FrontApp?> = Guarded(nil)) {
        let hook = urlHand.interceptor
        urlHand.interceptor = { command in
            guard hook?(command) != false else { return true }
            if case .openApp(let app) = command {
                active.withLock { $0 = FrontApp(pid: .max, bundleID: app.bundleID, name: app.displayName) }
            }
            return true
        }
        setFrontAppResolver { active.withLock { $0 } }
    }

    /// Tests with simulated clicks and keystrokes also need a simulated front
    /// window. Locking the host Mac must not change their consent or routing.
    func useFixtureFront(_ bundle: String = "com.brave.browser", name: String = "Brave") {
        setFrontAppResolver { FrontApp(pid: .max, bundleID: bundle, name: name) }
    }
}

final class MockSnapshotEngine: WindowSnapshotEngine, @unchecked Sendable {
    let engineName = "MockAX"
    var trusted = true
    var clickedRefs: [Int] = []
    // Optional destinations, not inferred from a click or from a risky label.
    var opensView: [Int: String] = [:]
    private var snapshot: WindowSnapshot?

    init(elements: [SnapshotElement]? = nil) {
        let elems = elements ?? [
            SnapshotElement(ref: 1, axRole: "AXTextField", russianRole: "поле", title: "Поиск", states: ["пусто"]),
            SnapshotElement(ref: 2, axRole: "AXButton", russianRole: "кнопка", title: "Поиск"),
            SnapshotElement(ref: 3, axRole: "AXTab", russianRole: "вкладка", title: "Музыка", states: ["выбрана"]),
            SnapshotElement(ref: 4, axRole: "AXLink", russianRole: "ссылка", title: "Подписки"),
        ]
        self.snapshot = WindowSnapshot(
            appName: "Brave",
            bundleID: "com.brave.browser",
            windowTitle: "YouTube",
            elements: elems,
            durationMs: 12.4,
            visitedNodeCount: elems.count,
            truncated: false,
            engineName: "MockAX"
        )
    }

    func isAccessibilityTrusted() -> Bool { trusted }

    func captureActiveWindow(maxElements: Int) throws -> WindowSnapshot {
        guard trusted else { throw HandError.accessibilityPermissionDenied }
        guard let snapshot else { throw HandError.noActiveWindow }
        let capped = Array(snapshot.elements.prefix(min(maxElements, 300)))
        let updated = WindowSnapshot(
            appName: snapshot.appName,
            bundleID: snapshot.bundleID,
            windowTitle: snapshot.windowTitle,
            elements: capped,
            durationMs: snapshot.durationMs,
            visitedNodeCount: snapshot.visitedNodeCount,
            truncated: snapshot.elements.count > capped.count,
            engineName: engineName
        )
        self.snapshot = updated
        return updated
    }

    func captureApplication(pid: pid_t, appName: String, bundleID: String?, maxElements: Int) throws -> WindowSnapshot {
        try captureActiveWindow(maxElements: maxElements)
    }

    func click(ref: Int) throws -> ClickedElementInfo {
        guard trusted else { throw HandError.accessibilityPermissionDenied }
        guard let elem = snapshot?.elements.first(where: { $0.ref == ref }) else {
            throw HandError.elementNotFound("@\(ref)")
        }
        clickedRefs.append(ref)
        // Simulate the observable effect of selecting a tab or moving keyboard focus.
        // An AXPress acknowledgement alone no longer verifies that the UI changed.
        if let before = snapshot {
            let updated = before.elements.map { e in
                let state = e.axRole == "AXTab" ? "выбрана" : "фокус"
                let states = e.states.filter { $0 != state } + (e.ref == ref ? [state] : [])
                return SnapshotElement(ref: e.ref, axRole: e.axRole, russianRole: e.russianRole, title: e.title, states: states, frame: e.frame)
            }
            let title = opensView[ref] ?? before.windowTitle
            snapshot = WindowSnapshot(appName: before.appName, bundleID: before.bundleID, windowTitle: title,
                elements: updated, durationMs: before.durationMs, visitedNodeCount: before.visitedNodeCount,
                truncated: before.truncated, engineName: engineName)
        }
        return ClickedElementInfo(ref: ref, russianRole: elem.russianRole, title: elem.title, actionUsed: "AXPress", durationMs: 0.38)
    }

    func clickByName(_ query: String, preferredRole: String?) throws -> ClickedElementInfo {
        guard let snap = snapshot else { throw HandError.noActiveWindow }
        let norm = FuzzyMatcher.normalize(query)
        guard let elem = snap.elements.first(where: { FuzzyMatcher.normalize($0.title).contains(norm) }) else {
            throw HandError.elementNotFound(query)
        }
        return try click(ref: elem.ref)
    }

    func latestSnapshot() -> WindowSnapshot? { snapshot }
}

@Suite("SkyDriveCore Tests")
struct SkyDriveCoreTests {
    private func makeTestCatalog() -> AppCatalog {
        AppCatalog(entries: [
            AppEntry(
                bundleID: "com.brave.browser",
                englishName: "Brave Browser",
                localizedName: "Brave Browser",
                aliases: ["Brave", "Brave Browser", "Брейв", "Брэйв"],
                appURL: URL(fileURLWithPath: "/Applications/Brave Browser.app"),
                urlSchemes: ["http", "https"],
                hasScriptingDictionary: true
            ),
            AppEntry(
                bundleID: "com.apple.calculator",
                englishName: "Calculator",
                localizedName: "Калькулятор",
                aliases: ["Calculator", "Калькулятор", "Кальк"],
                appURL: URL(fileURLWithPath: "/System/Applications/Calculator.app"),
                urlSchemes: [],
                hasScriptingDictionary: false
            ),
            AppEntry(
                bundleID: "com.apple.Notes",
                englishName: "Notes",
                localizedName: "Заметки",
                aliases: ["Notes", "Заметки"],
                appURL: URL(fileURLWithPath: "/System/Applications/Notes.app"),
                urlSchemes: ["mobilenotes"],
                hasScriptingDictionary: true
            ),
            AppEntry(
                bundleID: "com.apple.finder",
                englishName: "Finder",
                localizedName: "Finder",
                aliases: ["Finder", "Файндер", "Проводник"],
                appURL: URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app"),
                urlSchemes: [],
                hasScriptingDictionary: true
            ),
        ])
    }

    @Test("Open Brave via Latin, Russian alias, and typo")
    func routeOpenBrave() {
        let router = CommandRouter(catalog: makeTestCatalog())
        for phrase in ["открой Brave", "открой Брейв", "откой брейв", "запусти Brave Browser"] {
            let plan = router.route(phrase)
            #expect(plan != nil)
            #expect(plan?.routeName == "app.open")
            if case .openApp(let app) = plan?.steps.first?.action {
                #expect(app.bundleID == "com.brave.browser")
            } else {
                Issue.record("Expected openApp for \(phrase)")
            }
        }
    }

    @Test("Dynamic YouTube search in Brave compiles to a single URL open step")
    func routeDynamicYouTubeSearch() {
        let router = CommandRouter(catalog: makeTestCatalog())
        let cases = [
            ("открой в Brave YouTube и найди ролик про Unreal Engine", "Unreal Engine"),
            ("открой в Брейв YouTube и найди видео про Swift Concurrency 6", "Swift Concurrency 6"),
            ("открой в Brave ютуб и поищи Metal shaders tutorial", "Metal shaders tutorial"),
        ]
        for (phrase, expectedQuery) in cases {
            let plan = router.route(phrase)
            #expect(plan != nil)
            #expect(plan?.steps.count == 1)
            if case .openURL(let url, let inApp) = plan?.steps.first?.action {
                #expect(inApp?.bundleID == "com.brave.browser")
                #expect(url.host == "www.youtube.com")
                #expect(url.path == "/results")
                let comps = URLComponents(url: url, resolvingAgainstBaseURL: false)
                let q = comps?.queryItems?.first(where: { $0.name == "search_query" })?.value
                #expect(q == expectedQuery)
            } else {
                Issue.record("Expected openURL for \(phrase)")
            }
        }
    }

    @Test("Parallel multi-app command builds independent DAG steps")
    func parallelMultiAppPlan() {
        let router = CommandRouter(catalog: makeTestCatalog())
        let plan = router.route("открой Калькулятор и Заметки")
        #expect(plan != nil)
        #expect(plan?.routeName == "app.open_parallel")
        #expect(plan?.steps.count == 2)
        #expect(plan?.steps.allSatisfy { $0.dependsOn.isEmpty } == true)
    }

    @Test("RiskPolicy blocks forbidden actions and flags confirmable actions")
    func riskPolicy() async {
        let router = CommandRouter(catalog: makeTestCatalog())
        let recorder = TraceRecorder(logFileURL: nil)
        let engine = ExecutionEngine(traceRecorder: recorder)

        let blocked = await engine.execute(text: "безвозвратно удали все файлы", using: router)
        #expect(blocked.trace.status == .failed)
        #expect(blocked.trace.errorMessage?.contains("безопасности") == true)

        let confirm = await engine.execute(text: "отправь письмо начальнику", using: router)
        #expect(confirm.trace.status == .requiresConfirmation)
    }

    @Test("Window snapshot format and click by @N ref")
    func snapshotAndClickByRef() async {
        let mockAX = MockSnapshotEngine()
        mockAX.opensView = [2: "Поиск"]
        let recorder = TraceRecorder(logFileURL: nil)
        let engine = ExecutionEngine(
            axHand: AccessibilityHand(snapshotEngine: mockAX),
            traceRecorder: recorder
        )
        let router = CommandRouter(catalog: makeTestCatalog())

        await engine.useFixtureFront()
        let snapOutcome = await engine.execute(text: "снимок окна", using: router)
        #expect(snapOutcome.trace.status == .succeeded)
        #expect(snapOutcome.trace.offsetMs(for: .snapshotCollected) != nil)
        let formatted = snapOutcome.snapshot?.formattedText ?? ""
        #expect(formatted.contains("Окно: Brave, YouTube"))
        #expect(formatted.contains("@1 поле «Поиск» [пусто]"))
        #expect(formatted.contains("@2 кнопка «Поиск»"))
        #expect(formatted.contains("@3 вкладка «Музыка» [выбрана]"))

        let clickOutcome = await engine.execute(text: "нажми @2", using: router)
        #expect(clickOutcome.trace.status == .succeeded)
        #expect(mockAX.clickedRefs == [2])
    }

    @Test("Window snapshot caps at 300 elements")
    func snapshot300Cap() throws {
        let many = (1...350).map {
            SnapshotElement(ref: $0, axRole: "AXButton", russianRole: "кнопка", title: "Btn \($0)")
        }
        let mock = MockSnapshotEngine(elements: many)
        let snap = try mock.captureActiveWindow(maxElements: 300)
        #expect(snap.elements.count == 300)
        #expect(snap.truncated == true)
    }

    @Test("SQLiteStore persists apps and command traces")
    func sqliteRoundTrip() async throws {
        let store = try SQLiteStore(path: ":memory:")
        let entries = makeTestCatalog().entries
        try await store.saveApps(entries)
        let loaded = try await store.loadApps()
        #expect(loaded.count == entries.count)
        #expect(loaded.first(where: { $0.bundleID == "com.brave.browser" })?.aliases.contains("Брейв") == true)

        let session = TraceSession(inputText: "открой Brave")
        session.setRoute(name: "app.open", handTier: 1)
        session.mark(.planSelected)
        session.mark(.firstAction)
        session.mark(.visibleResult)
        let trace = session.finish(status: .succeeded, summary: "Открыто: Brave")
        try await store.recordTrace(trace)

        let history = try await store.recentHistory(limit: 10)
        #expect(history.count == 1)
        #expect(history.first?.inputText == "открой Brave")
        #expect(history.first?.handTier == 1)
    }

    @Test("LatencyStats computes min, median, worst accurately")
    func latencyStats() {
        let stats = LatencyStats.compute(from: [10.0, 2.0, 8.0, 4.0, 6.0])
        #expect(stats?.minMs == 2.0)
        #expect(stats?.medianMs == 6.0)
        #expect(stats?.worstMs == 10.0)
    }

    @Test("AppScanner finds Brave, Calculator, Finder on this Mac")
    func realAppScanner() {
        let catalog = AppScanner().scan()
        #expect(catalog.entries.count > 20)
        #expect(catalog.bestMatch(for: "Brave") != nil)
        #expect(catalog.bestMatch(for: "Брейв") != nil)
        #expect(catalog.bestMatch(for: "Калькулятор") != nil)
        #expect(catalog.bestMatch(for: "Finder") != nil)
    }

    @Test("Self-corrections resolve to final target and never first target")
    func selfCorrectionResolution() {
        let catalog = AppCatalog(entries: makeTestCatalog().entries + [
            AppEntry(
                bundleID: "com.apple.Safari",
                englishName: "Safari",
                localizedName: "Safari",
                aliases: ["Safari", "Сафари"],
                appURL: URL(fileURLWithPath: "/Applications/Safari.app"),
                urlSchemes: ["http", "https"],
                hasScriptingDictionary: true
            ),
        ])
        let router = CommandRouter(catalog: catalog)

        let plan1 = router.route("открой Brave… нет, Safari")
        #expect(plan1?.routeName == "app.open")
        if case .openApp(let app) = plan1?.steps.first?.action {
            #expect(app.bundleID == "com.apple.Safari")
        } else {
            Issue.record("Expected Safari, not Brave")
        }

        let plan2 = router.route("открой Калькулятор, ой, Заметки.")
        #expect(plan2?.routeName == "app.open")
        if case .openApp(let app) = plan2?.steps.first?.action {
            #expect(app.bundleID == "com.apple.Notes")
        } else {
            Issue.record("Expected Notes, not Calculator")
        }

        let plan3 = router.route("открой папку Загрузки, вернее Документы")
        #expect(plan3?.routeName == "script.finder.documents")

        let aborted = router.route("открой Brave… нет, отмена")
        #expect(aborted == nil)
    }

    @Test("Incomplete mid-phrase detector blocks premature early start")
    func incompletePhraseDetector() {
        #expect(SpeechTextProcessor.isLikelyIncomplete("открой") == true)
        #expect(SpeechTextProcessor.isLikelyIncomplete("открой в Brave") == true)
        #expect(SpeechTextProcessor.isLikelyIncomplete("открой в Brave YouTube и найди ролик про") == true)
        #expect(SpeechTextProcessor.isLikelyIncomplete("открой папку") == true)
        #expect(SpeechTextProcessor.isLikelyIncomplete("открой Brave, нет") == true)
        #expect(SpeechTextProcessor.isLikelyIncomplete("открой Brave") == false)
        #expect(SpeechTextProcessor.isLikelyIncomplete("открой в Brave YouTube и найди ролик про Unreal Engine") == false)
    }

    @Test("Voice TraceSession records speech_end, vad_pause_end, text_ready, and first_action breakdown")
    func voiceTraceBreakdown() {
        let session = TraceSession(voiceInputText: "открой Brave", vadPauseMs: 450.0, asrMs: 120.0, interimCount: 2)
        session.setRoute(name: "app.open", handTier: 1)
        session.mark(.planSelected)
        session.mark(.firstAction)
        session.mark(.visibleResult)
        let trace = session.finish(status: .succeeded, summary: "Открыто: Brave Browser")

        #expect(trace.isVoiceTrace == true)
        #expect(abs((trace.speechToVadEndMs ?? 0) - 450.0) < 0.01)
        #expect(abs((trace.vadEndToTextReadyMs ?? 0) - 120.0) < 0.01)
        #expect((trace.textToFirstActionMs ?? -1) >= 0)
        #expect((trace.speechToFirstActionMs ?? 0) >= 570.0)
    }
}
