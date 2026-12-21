import CoreGraphics
import Foundation
import Testing
@testable import SkyDriveCore

@Suite("Local screen reads")
struct SceneReaderTests {
    private let scope = SceneFixture.scope

    @Test func stopBeforeOrDuringVisionCompletesExactlyOnce() async throws {
        for before in [false, true] {
            let job = ScreenOCR.ReadJob()
            if before { job.cancel() }
            await #expect(throws: CancellationError.self) {
                try await withCheckedThrowingContinuation { (c: ScreenOCR.ReadJob.Continuation) in
                    if job.start(c) { job.cancel() }
                    job.finish(.success([]))
                    job.cancel()
                }
            }
        }
        let completed = ScreenOCR.ReadJob()
        let answer = try await withCheckedThrowingContinuation { (c: ScreenOCR.ReadJob.Continuation) in
            if completed.start(c) { completed.finish(.success([])) }
            completed.cancel()
        }
        #expect(answer.isEmpty)
    }

    @Test func switchingOrDisablingCancelsLiveRecognitionWithoutWaitingForIt() async throws {
        for restart in [false, true] {
            let memory = SceneBuffer()
            let revision = memory.begin(scope)
            let (signal, ready) = AsyncStream<Void>.makeStream()
            let read = Task {
                try await memory.whileCurrent(revision) {
                    ready.yield()
                    ready.finish()
                    try await Task.sleep(for: .seconds(4))
                    return "stale"
                }
            }
            for await _ in signal { break }
            let started = ContinuousClock.now
            if restart { memory.begin(scope) } else { memory.clear() }
            await #expect(throws: CancellationError.self) { try await read.value }
            #expect(ContinuousClock.now - started < .seconds(2))
        }
    }

    @Test func archivedTextExpiresWithItsFrame() throws {
        let b = SceneBuffer()
        let rev = b.begin(scope)
        let old = try SceneFixture.add(b, rev, 1, 0)
        b.remember("old", for: old)
        try SceneFixture.add(b, rev, 3, 200)
        #expect(b.text(for: old) == "old")
        b.prune(at: 21.1)
        #expect(b.text(for: old) == nil)
        b.remember("too late", for: old)
        #expect(b.text(for: old) == nil)
    }

    @Test func phrasesAreWholeInstructions() throws {
        let cases: [(String, SceneRequest.Target, Bool)] = [
            ("Что там под курсором?", .pointer, false),
            ("Ну, подскажи, что под мышкой, пожалуйста", .pointer, false),
            ("Прочитай текст под указателем", .pointer, false),
            ("Что было на экране до этого?", .previous, false),
            ("Что только что было в этом окне", .previous, false),
            ("Скажи, что изменилось на экране?", .changes, false),
            ("Что на экране поменялось", .changes, false),
            ("Что на экране?", .current, false),
            ("Что ты видишь на экране", .current, false),
            ("Прочти, что здесь написано", .current, false),
            ("Переведи текст под курсором", .pointer, true),
            ("Объясни ошибку на экране", .current, true),
            ("Что за ошибка на экране?", .current, true)
        ]
        for (raw, target, asks) in cases {
            let parsed = try #require(SceneRequest.parse(raw), "\(raw)")
            #expect(parsed.target == target && parsed.explain == asks)
            #expect(parsed.plan(raw, hasModel: true).routeName == "scene." + target.rawValue)
        }
        for raw in ["Не читай экран", "Открой заметку что было на экране", "Напиши «Что под курсором?»",
                    "Что под курсором и нажми", "Как на экране поменять обои", "Что изменилось в расписании?",
                    "Покажи под курсором мой пароль", "Что под курсором? Отмена", String(repeating: "а ", count: 1000)] {
            #expect(SceneRequest.parse(raw) == nil, "\(raw.prefix(64))")
        }
    }

    @Test func noSensitiveSources() {
        #expect(SceneFocus.matches(scope.frame, scope.frame.offsetBy(dx: 1, dy: 0)))
        #expect(!SceneFocus.matches(scope.frame, scope.frame.offsetBy(dx: 20, dy: 0)))
        #expect(SceneFocus.allowsSession(onConsole: true, locked: false))
        #expect(!SceneFocus.allowsSession(onConsole: true, locked: true))
        #expect(!SceneFocus.allowsSession(onConsole: false, locked: false))
        #expect(!SceneFocus.allowsSession(onConsole: nil, locked: nil))
        let browser = FrontApp(pid: 123, bundleID: "com.apple.Safari", name: "Safari")
        for title in [nil, "", "Enter your password", "Доступ — Частный доступ", "Incognito",
                      "ПРИВАТНОЕ ОКНО", "Вкладка — Private Browsing", "Проект под NDA"] as [String?] {
            #expect(!SceneFocus.allows(front: browser, title: title, extraBundles: [], extraTitles: ["под NDA"]))
        }
        #expect(SceneFocus.allows(front: browser, title: "Проект", extraBundles: [], extraTitles: []))
        #expect(!SceneFocus.allows(front: browser, title: "Проект", extraBundles: ["com.apple.Safari"], extraTitles: []))
        let passwords = FrontApp(pid: 22, bundleID: "com.apple.Passwords", name: "Passwords")
        #expect(!SceneFocus.allows(front: passwords, title: "Any", extraBundles: [], extraTitles: []))
        for role in ["AXTextArea", "AXTextField", "AXWebArea", "AXSecureTextField", "AXWindow"] {
            #expect(PointerLabel.safeText(role: role, subrole: nil, title: "hidden", description: nil, staticValue: "bad") == nil)
        }
        #expect(PointerLabel.safeText(role: "AXButton", subrole: "AXSecureTextField", title: "bad", description: nil, staticValue: nil) == nil)
        #expect(PointerLabel.safeText(role: "AXStaticText", subrole: nil, title: nil, description: nil, staticValue: "  ОК ") == "ОК")
        #expect(PointerLabel.safeText(role: "AXButton", subrole: nil, title: "  Назад ", description: nil, staticValue: nil) == "Назад")
    }

    @Test func clippedCropUsesRealHotSpotOnSecondDisplay() throws {
        let b = SceneBuffer()
        let frame = try SceneFixture.add(b, b.begin(scope), 1, 1)
        let region = try #require(PointerCrop(frame: frame, position: CGPoint(x: -1198, y: 103)))
        #expect(region.target.x == 2 && region.target.y == region.rect.height - 3)
        let lines = [
            OCRLine(text: "В центре", box: CGRect(x: 0.4, y: 0.4, width: 0.2, height: 0.2), confidence: 0.99),
            OCRLine(text: "Низ", box: CGRect(x: 0, y: 0, width: 0.1, height: 0.1), confidence: 0.99),
            OCRLine(text: "Верх", box: CGRect(x: 0, y: 0.88, width: 0.1, height: 0.12), confidence: 0.9)
        ]
        #expect(region.nearest(lines) == "Верх")
        #expect(PointerCrop(frame: frame, position: .zero) == nil)
        let normal = try #require(PointerCrop(frame: frame, position: CGPoint(x: -800, y: 300)))
        #expect(normal.rect.size == CGSize(width: 460, height: 124))
    }

    @Test func cachedReadsPointerAndChangesStayLocal() async throws {
        let b = SceneBuffer(), s = scope, count = Guarded(0)
        let token = b.begin(scope)
        try SceneFixture.add(b, token, 1, 0)
        try SceneFixture.add(b, token, 3, 128)
        let reader = SceneReader(buffer: b, focus: { .window(s) }, clock: { 3.2 },
                                 cursor: { CGPoint(x: -650, y: 300) }, label: { _,_ in "Сохранить" },
                                 recognize: { frame, _ in
            count.withLock { $0 += 1 }
            return frame.id == 1 ? "Проект\nЗагрузка" : "Проект\nГотово"
        }, snapshot: { _ in throw CancellationError() })
        let label = try await reader.read(.pointer)
        #expect(label == "Сохранить")
        #expect(count.withLock { $0 } == 0)
        let first = try await reader.read(.current)
        let second = try await reader.read(.current)
        #expect(first == second && first.contains("Готово"))
        #expect(count.withLock { $0 } == 1)
        let change = try await reader.read(.changes)
        #expect(change == "Появилось\nГотово\n\nИсчезло\nЗагрузка")
        let previous = try await reader.read(.previous)
        #expect(previous.contains("Загрузка"))
        #expect(count.withLock { $0 } == 2)
    }

    @Test func oneShotDoesNotPopulateHistoryOrRecaptureAnExcludedWindow() async throws {
        let b = SceneBuffer(), s = scope
        let frame = SceneFrame(scope: s, image: try SceneFixture.image(), time: 1, id: 0, revision: 0)
        let count = Guarded(0)
        let focus = Guarded(SceneFocus.window(s))
        let reader = SceneReader(buffer: b, focus: { focus.withLock { $0 } }, clock: { 1 },
                                 cursor: { CGPoint(x: -650, y: 300) }, label: { _,_ in nil },
                                 recognize: { _, crop in crop == nil ? "Полный" : "Фрагмент" },
                                 snapshot: { _ in count.withLock { $0 += 1 }; return frame })
        let result = try await reader.read(.pointer)
        #expect(result == "Фрагмент")
        #expect(b.footprint.bytes == 0)
        await #expect(throws: (any Error).self) { try await reader.read(.previous) }
        for unavailable in [SceneFocus.permission, .shielded, .unavailable, .asleep] {
            focus.withLock { $0 = unavailable }
            await #expect(throws: (any Error).self) { try await reader.read(.current) }
        }
        #expect(count.withLock { $0 } == 1)
    }

    @Test func switchingOrDisablingDuringOCRDiscardsResult() async throws {
        for switching in [true, false] {
            let b = SceneBuffer(), s = scope
            let focus = Guarded(SceneFocus.window(s))
            let frame = try SceneFixture.add(b, b.begin(scope), 1, 0)
            let reader = SceneReader(buffer: b, focus: { focus.withLock { $0 } }, clock: { 1 },
                                     cursor: { nil }, label: { _,_ in nil },
                                     recognize: { _, _ in
                if switching { focus.withLock { $0 = .shielded } } else { b.clear() }
                return "secret"
            }, snapshot: { _ in throw CancellationError() })
            await #expect(throws: (any Error).self) { try await reader.read(.current) }
            #expect(b.footprint.bytes == 0)
            #expect(b.text(for: frame) == nil)
        }
    }

    @Test func excerptsFocusRedactAndBoundText() {
        let text = String(repeating: "Навигация\n", count: 500) + "Build error\nsk-ant-123456789099\nкод 123456"
        let excerpt = SceneRequest.modelExcerpt(text, question: "Объясни ошибку на экране")
        #expect(excerpt.count < 140 && excerpt.contains("Build error"))
        #expect(!excerpt.contains("123456"))
        #expect(SceneRequest.modelExcerpt(text, question: "Переведи текст на экране").count == 2200)
        #expect(SceneRequest.difference(previous: "A   B", current: " A B  ").contains("изменений нет"))
    }
}
