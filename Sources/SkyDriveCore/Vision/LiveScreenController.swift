import AppKit
import Combine
import Foundation
@preconcurrency import ScreenCaptureKit

/// UI-facing state contains no titles, text, images, coordinates or per-frame updates.
@MainActor
public final class LiveScreenController: ObservableObject {
    public enum Status: Equatable, Sendable {
        case off, waiting, permission, starting, active, shielded, fullscreen, asleep, cooling, pressure, retry

        public var label: String {
            switch self {
            case .off: return "Выключено"
            case .waiting: return "Ожидаю окно другого приложения"
            case .permission: return "Нужен доступ к записи экрана"
            case .starting: return "Подключаю окно"
            case .active: return "Активное окно · локально"
            case .shielded: return "Пауза для защищённого окна"
            case .fullscreen: return "Пауза в полноэкранном режиме"
            case .asleep: return "Экран заблокирован или выключен"
            case .cooling: return "Пауза для экономии энергии"
            case .pressure: return "Пауза из-за нехватки памяти"
            case .retry: return "Ожидаю доступное окно"
            }
        }
    }

    public static let shared = LiveScreenController()
    public static let defaultsKey = "skydrive.liveScreen.enabled"
    @Published public private(set) var enabled = false
    @Published public private(set) var status: Status = .off
    private let memory = SceneBuffer.shared
    private let focusWatch = SceneWindowWatch()
    private var stream: SCStream?
    private var sink: SceneStream?
    private var rate: SceneRate?
    private var subscriptions = Set<AnyCancellable>()
    private var timer: Timer?
    private var pressure: DispatchSourceMemoryPressure?
    private var working = false
    private var sleepReasons = Set<String>()
    private var pressureUntil: TimeInterval = 0
    private var retryAfter: TimeInterval = 0
    private var failureCount = 0
    private var generation: UInt64 = 0
    private var needsRefresh = false
    private var refreshing = false
    private var launched = false

    private init() {}

    /// The headless test runner never calls this. New installations opt in explicitly.
    public func launch() {
        guard !launched else { return }
        launched = true
        subscribe()
        if UserDefaults.standard.bool(forKey: Self.defaultsKey) {
            setEnabled(true)
        }
    }

    /// The system permission prompt is limited to an intentional click, never launch or retry.
    public func setByUser(_ value: Bool) {
        setEnabled(value)
        guard value, !CGPreflightScreenCaptureAccess() else { return }
        Task { [weak self] in
            guard let self, self.enabled else { return }
            _ = await PermissionCenter.shared.ensure(.screenRecording, reason: "Читать активное окно на этом Mac")
            if self.enabled { self.requestRefresh() }
        }
    }

    public func setEnabled(_ value: Bool) {
        guard value != enabled else { return }
        UserDefaults.standard.set(value, forKey: Self.defaultsKey)
        enabled = value
        retryAfter = 0
        pressureUntil = 0
        failureCount = 0
        timer?.invalidate()
        timer = nil
        if value {
            let heartbeat = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestRefresh() }
            }
            heartbeat.tolerance = 0.35
            if !sleepReasons.isEmpty { heartbeat.fireDate = .distantFuture }
            RunLoop.main.add(heartbeat, forMode: .common)
            timer = heartbeat
            watchMemory()
        } else {
            pressure?.cancel()
            pressure = nil
        }
        invalidate(value ? .starting : .off)
    }

    public func setWorking(_ value: Bool) {
        guard value != working else { return }
        working = value
        if enabled { requestRefresh() }
    }

    /// Apply a new exclusion immediately, including to any frames already in RAM.
    public func exclusionsChanged() {
        if enabled { invalidate(.waiting) }
    }

    public func shutdown() {
        launched = false
        enabled = false
        generation &+= 1
        memory.clear()
        timer?.invalidate()
        timer = nil
        pressure?.cancel()
        pressure = nil
        subscriptions.removeAll()
        focusWatch.stop()
        sleepReasons.removeAll()
        stream?.stopCapture(completionHandler: nil)
        stream = nil
        sink = nil
        rate = nil
        status = .off
    }

    private func subscribe() {
        let workspace = NSWorkspace.shared.notificationCenter
        func observe(_ center: NotificationCenter, _ name: Notification.Name,
                     _ handler: @escaping @MainActor (LiveScreenController) -> Void) {
            center.publisher(for: name).receive(on: DispatchQueue.main).sink { [weak self] _ in
                MainActor.assumeIsolated { if let self { handler(self) } }
            }.store(in: &subscriptions)
        }
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            observe(workspace, name) { s in
                if s.enabled { s.retryAfter = 0; s.invalidate(.waiting) }
            }
        }
        for (reason, sleep, wake) in [
            ("machine", NSWorkspace.willSleepNotification, NSWorkspace.didWakeNotification),
            ("display", NSWorkspace.screensDidSleepNotification, NSWorkspace.screensDidWakeNotification),
            ("session", NSWorkspace.sessionDidResignActiveNotification, NSWorkspace.sessionDidBecomeActiveNotification)
        ] {
            observe(workspace, sleep) { $0.setSleep(reason, asleep: true) }
            observe(workspace, wake) { $0.setSleep(reason, asleep: false) }
        }
        observe(.default, ProcessInfo.thermalStateDidChangeNotification) { s in
            if s.enabled { s.requestRefresh() }
        }
        observe(.default, .NSProcessInfoPowerStateDidChange) { s in
            if s.enabled { s.requestRefresh() }
        }
    }

    private func setSleep(_ reason: String, asleep: Bool) {
        if asleep { sleepReasons.insert(reason) } else { sleepReasons.remove(reason) }
        if enabled {
            timer?.fireDate = sleepReasons.isEmpty ? Date(timeIntervalSinceNow: 2) : .distantFuture
            invalidate(sleepReasons.isEmpty ? .waiting : .asleep)
        }
    }

    private func watchMemory() {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical, .normal], queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.enabled, let event = self.pressure?.data else { return }
                if event.contains(.critical) || event.contains(.warning) {
                    self.pressureUntil = .infinity
                    self.invalidate(.pressure)
                } else if event.contains(.normal) {
                    self.pressureUntil = ProcessInfo.processInfo.systemUptime + 10
                    self.requestRefresh()
                }
            }
        }
        pressure = source
        source.resume()
    }

    private func show(_ next: Status) {
        if status != next { status = next }
    }

    private func invalidate(_ next: Status) {
        generation &+= 1
        focusWatch.stop()
        memory.clear()
        show(next)
        requestRefresh()
    }

    /// Serialize start/update/stop calls. Many app activations during a slow start
    /// coalesce into a single follow-up. Generation checks reject stale callbacks.
    private func requestRefresh() {
        needsRefresh = true
        guard !refreshing else { return }
        refreshing = true
        Task { [weak self] in
            guard let self else { return }
            while self.needsRefresh {
                self.needsRefresh = false
                await self.refresh(self.generation)
            }
            self.refreshing = false
        }
    }

    private func pause(_ next: Status) async {
        if stream == nil, sink == nil, status == next { return }
        show(next)
        focusWatch.stop()
        memory.clear()
        let old = stream
        stream = nil
        sink = nil
        rate = nil
        if let old { try? await old.stopCapture() }
    }

    private func failed() {
        failureCount = min(failureCount + 1, 5)
        retryAfter = ProcessInfo.processInfo.systemUptime + Double(1 << failureCount)
        invalidate(.retry)
    }

    private func streamEnded(revision: UInt64, reason: SceneStream.End) {
        guard sink?.revision == revision, enabled else { return }
        switch reason {
        case .stoppedByUser: setEnabled(false)
        case .scopeChanged: invalidate(.waiting)
        case .blank, .failed: failed()
        }
    }

    private func refresh(_ ticket: UInt64) async {
        guard launched, enabled else { return await pause(.off) }
        guard sleepReasons.isEmpty else { return await pause(.asleep) }
        if status == .asleep && !SceneFocus.sessionAvailable() { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now >= pressureUntil else { return await pause(.pressure) }
        guard now >= retryAfter else { return await pause(.retry) }
        memory.prune(at: now)
        let (level, focus) = await Task.detached(priority: .utility) {
            let level = LoadGovernor.now().level
            return (level, level == .minimal ? SceneFocus.unavailable : SceneFocus.current())
        }.value
        guard ticket == generation, enabled else { return }
        guard level != .minimal else { return await pause(.cooling) }
        let scope: SceneScope
        switch focus {
        case .asleep: return await pause(.asleep)
        case .permission: return await pause(.permission)
        case .shielded: return await pause(.shielded)
        case .unavailable: return await pause(.waiting)
        case .window(let target): scope = target
        }
        guard let desired = SceneRate.choose(level: level, active: working,
                                             fullscreen: SceneFocus.fullscreen(scope),
                                             moving: memory.isMoving(at: now)) else { return await pause(.fullscreen) }
        if let stream, let sink, sink.scope == scope, memory.accepts(sink.revision) {
            if memory.footprint.count > 0 { failureCount = 0 }
            guard rate != desired else { return }
            do {
                try await stream.updateConfiguration(SceneStream.configuration(scope: scope, rate: desired))
                if ticket == generation { rate = desired }
            } catch { if ticket == generation { failed() } }
            return
        }
        await pause(.starting)
        guard ticket == generation, enabled else { return }
        do {
            let list = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            guard ticket == generation, enabled else { return }
            guard let window = list.windows.first(where: { $0.windowID == scope.windowID }),
                  window.owningApplication?.processID == scope.pid, window.isOnScreen else { return show(.waiting) }
            let checked = await Task.detached(priority: .utility) { SceneFocus.current() }.value
            guard ticket == generation, enabled, checked == .window(scope) else { return }
            let output = SceneStream(scope: scope, buffer: memory) { [weak self] revision, reason in
                Task { @MainActor in self?.streamEnded(revision: revision, reason: reason) }
            }
            let candidate = try output.makeStream(window: window, rate: desired)
            sink = output
            stream = candidate
            rate = desired
            try await candidate.startCapture()
            guard ticket == generation, enabled, memory.accepts(output.revision) else {
                return await pause(enabled ? .waiting : .off)
            }
            let revision = output.revision
            focusWatch.start(pid: scope.pid) { [weak self] in
                guard let self, self.enabled, self.memory.accepts(revision) else { return }
                self.invalidate(.waiting)
            }
            show(.active)
        } catch {
            guard ticket == generation else { return }
            if (error as NSError).code == SCStreamError.Code.userDeclined.rawValue ||
                (error as NSError).code == SCStreamError.Code.userStopped.rawValue {
                setEnabled(false)
            } else { failed() }
        }
    }
}
