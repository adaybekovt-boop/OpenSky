import AppKit
import Foundation
import IOKit.ps

/// Timers that live inside the app; they report through the event sink when they fire.
public final class TimerCenter: Sendable {
    public static let shared = TimerCenter()
    private struct State {
        var timers: [Int: (label: String, fireAt: Date, task: Task<Void, Never>)] = [:]
        var nextID = 1
        var onChange: (@Sendable () -> Void)?
    }
    private let state = Guarded(State())

    /// Called (off the main thread) whenever a timer starts, ends or is cancelled: the island shows the nearest one.
    public var onChange: (@Sendable () -> Void)? {
        get { state.withLock { $0.onChange } }
        set { state.withLock { $0.onChange = newValue } }
    }

    /// When the nearest running timer ends; nil when none runs.
    public var nextFireDate: Date? { state.withLock { $0.timers.values.map(\.fireAt).min() } }

    private func notify() { onChange?() }

    func start(seconds: Int, label: String, events: (any AgentEventSink)?) -> Int {
        schedule(seconds: seconds, label: label, replacing: nil, events: events)!
    }

    func remainingSeconds(id: Int) -> Int? {
        state.withLock { state in
            guard let end = state.timers[id]?.fireAt, end.timeIntervalSinceNow > 0 else { return nil }
            return Int(ceil(end.timeIntervalSinceNow))
        }
    }

    func adjust(id: Int, seconds: Int, events: (any AgentEventSink)?) -> Int? {
        schedule(seconds: seconds, label: "", replacing: id, events: events)
    }

    private func schedule(seconds: Int, label: String, replacing: Int?, events: (any AgentEventSink)?) -> Int? {
        // The task is made under the lock: it cannot report its end before its entry is in the table.
        let id: Int? = state.withLock { s in
            var label = label
            if let replacing {
                guard let old = s.timers.removeValue(forKey: replacing) else { return nil }
                old.task.cancel()
                label = old.label
            }
            let timerLabel = label
            let id = s.nextID
            s.nextID += 1
            let fireAt = Date().addingTimeInterval(Double(seconds))
            let task = Task { [weak self] in
                try? await Task.sleep(for: .seconds(seconds))
                guard !Task.isCancelled else { return }
                guard self?.finish(id) == true else { return }
                let text = timerLabel.isEmpty ? "Таймер сработал" : "Таймер: \(timerLabel)"
                events?.emit(.reply(text))
                await MainActor.run { if NSSound(named: "Glass")?.play() != true { NSSound.beep() } }
            }
            s.timers[id] = (label, fireAt, task)
            return id
        }
        notify()
        return id
    }

    private func finish(_ id: Int) -> Bool {
        guard state.withLock({ $0.timers.removeValue(forKey: id) != nil }) else { return false }
        notify()
        return true
    }

    @discardableResult func cancel(_ id: Int) -> Bool {
        guard let timer = state.withLock({ $0.timers.removeValue(forKey: id) }) else { return false }
        timer.task.cancel()
        notify()
        return true
    }

    @discardableResult public func cancelAll() -> Int {
        let all: [Int: (label: String, fireAt: Date, task: Task<Void, Never>)] = state.withLock { s in
            let all = s.timers
            s.timers.removeAll()
            return all
        }
        for (_, t) in all { t.task.cancel() }
        notify()
        return all.count
    }

    public func status() -> [String] {
        state.withLock { s in
            s.timers.values.sorted { $0.fireAt < $1.fireAt }.map { t in
                let left = max(0, Int(t.fireAt.timeIntervalSinceNow))
                return (t.label.isEmpty ? "Таймер" : t.label) + " — осталось " + SlotResolver.formatDuration(left)
            }
        }
    }
}

struct LocalOps: OperationHandler {
    let ops = ["calc.eval", "convert.unit", "random.roll", "info.get", "time.in_city", "timer.start", "timer.adjust", "timer.cancel", "timer.status", "say"]

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        switch op.name {
        case "say":
            let t = try OpArgs.string(op, "text")
            var result = HandActionResult(tier: .urlAndWorkspace, summary: t, reply: t)
            result.keepNote = true
            return result
        case "calc.eval":
            let expr = try OpArgs.string(op, "expr")
            guard let v = MathEval.evaluate(expr) else { throw HandError.actionFailed("Не удалось вычислить «\(expr)»") }
            let text = "\(MathEval.format(v))"
            return HandActionResult(tier: .urlAndWorkspace, summary: "= \(text)", reply: text)
        case "convert.unit":
            guard let value = Double((op.args["value"] ?? "").replacingOccurrences(of: ",", with: ".")) else { throw HandError.actionFailed("Нет числа для конвертации") }
            let from = try OpArgs.string(op, "from"), to = try OpArgs.string(op, "to")
            guard let a = ctx.tables.units.first(where: { $0.id == from }), let b = ctx.tables.units.first(where: { $0.id == to }) else {
                throw HandError.actionFailed("Неизвестная единица")
            }
            guard a.kind == b.kind else { throw HandError.actionFailed("Нельзя перевести \(a.kind) в \(b.kind)") }
            if a.kind == "currency" {
                // Rates are kept on the Mac; with none yet, they are fetched once, now, because the person asked.
                var rates = CurrencyRates.stored()
                if rates == nil { rates = await CurrencyRatesFetch.refresh() }
                guard let rates, let converted = rates.convert(value, from: from, to: to) else {
                    throw HandError.actionFailed("Курсов валют ещё нет: подключитесь к интернету и повторите")
                }
                let text = "\(MathEval.format(value)) \(from.uppercased()) = \(MathEval.format((converted * 100).rounded() / 100)) \(to.uppercased()) (\(rates.dateNote))"
                return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
            }
            let base = value * a.factor + (a.offset ?? 0)
            let result = (base - (b.offset ?? 0)) / b.factor
            let text = "\(MathEval.format(value)) \(from) = \(MathEval.format((result * 10000).rounded() / 10000)) \(to)"
            return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
        case "random.roll":
            let kind = op.args["kind"] ?? "dice"
            switch kind {
            case "coin":
                let t = Bool.random() ? "Орёл" : "Решка"
                return HandActionResult(tier: .urlAndWorkspace, summary: t, reply: t)
            case "number":
                let lo = try OpArgs.int(op, "min", default: 1), hi = try OpArgs.int(op, "max", default: 100)
                let (a, b) = (min(lo, hi), max(lo, hi))
                let t = String(Int.random(in: a...b))
                return HandActionResult(tier: .urlAndWorkspace, summary: t, reply: t)
            default:
                let sides = try OpArgs.int(op, "sides", default: 6)
                let t = String(Int.random(in: 1...max(2, sides)))
                return HandActionResult(tier: .urlAndWorkspace, summary: t, reply: t)
            }
        case "time.in_city":
            let tz = try OpArgs.string(op, "tz")
            guard let zone = TimeZone(identifier: tz) else { throw HandError.actionFailed("Неизвестный часовой пояс") }
            let f = DateFormatter()
            f.locale = Locale(identifier: "ru_RU")
            f.timeZone = zone
            f.dateFormat = "HH:mm, EEEE"
            let city = op.args["city"] ?? tz
            let text = "\(city): \(f.string(from: Date()))"
            return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
        case "timer.start", "timer.adjust":
            var secs = try OpArgs.int(op, "seconds")
            guard (1...31_622_400).contains(secs) else { throw HandError.actionFailed("Уточни длительность таймера.") }
            let label = op.args["label"] ?? ""
            let id: Int
            if op.name == "timer.adjust" {
                let previous = try OpArgs.int(op, "id")
                if op["extend"] == "1" {
                    guard let remaining = TimerCenter.shared.remainingSeconds(id: previous), secs <= 86400 else {
                        throw HandError.actionFailed("Этот таймер уже завершён или отменён.")
                    }
                    secs += remaining
                }
                guard let updated = TimerCenter.shared.adjust(id: previous, seconds: secs, events: ctx.events) else {
                    throw HandError.actionFailed("Этот таймер уже завершён или отменён.")
                }
                id = updated
            } else {
                id = TimerCenter.shared.start(seconds: secs, label: label, events: ctx.events)
            }
            let text = "Таймер на \(SlotResolver.formatDuration(secs))"
            var result = HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
            result.timerID = id
            result.undo = UndoRecord(title: text, inverse: [OpCall("timer.cancel", ["id":"\(id)"])])
            return result
        case "timer.cancel":
            if let token = op["id"] {
                guard let id = Int(token) else { throw HandError.actionFailed("Неизвестный таймер") }
                let text = TimerCenter.shared.cancel(id) ? "Таймер отменён" : "Этот таймер уже завершён"
                return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
            }
            let n = TimerCenter.shared.cancelAll()
            let text = n == 0 ? "Таймеров нет" : "Таймеров отменено: \(n)"
            return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
        case "timer.status":
            let list = TimerCenter.shared.status()
            let text = list.isEmpty ? "Таймеров нет" : list.joined(separator: "\n")
            return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
        case "info.get":
            let what = op.args["what"] ?? "time"
            let text = try Self.info(what)
            return HandActionResult(tier: .urlAndWorkspace, summary: text, reply: text)
        default:
            throw HandError.unsupported("Неизвестная операция \(op.name)")
        }
    }

    static func info(_ what: String) throws -> String {
        let ru = Locale(identifier: "ru_RU")
        switch what {
        case "time":
            let f = DateFormatter(); f.locale = ru; f.dateFormat = "HH:mm"
            return f.string(from: Date())
        case "date":
            let f = DateFormatter(); f.locale = ru; f.dateFormat = "d MMMM yyyy, EEEE"
            return f.string(from: Date())
        case "weekday":
            let f = DateFormatter(); f.locale = ru; f.dateFormat = "EEEE"
            return f.string(from: Date())
        case "version":
            return ProcessInfo.processInfo.operatingSystemVersionString.replacingOccurrences(of: "Version", with: "macOS")
        case "uptime":
            let s = Int(ProcessInfo.processInfo.systemUptime)
            return "Работает \(s / 86400) д \((s % 86400) / 3600) ч \((s % 3600) / 60) мин"
        case "hostname":
            return Host.current().localizedName ?? ProcessInfo.processInfo.hostName
        case "disk":
            let url = URL(fileURLWithPath: "/")
            let v = try url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey, .volumeTotalCapacityKey])
            let free = Double(v.volumeAvailableCapacityForImportantUsage ?? 0) / 1e9
            let total = Double(v.volumeTotalCapacity ?? 0) / 1e9
            return String(format: "Свободно %.0f ГБ из %.0f ГБ", free, total)
        case "memory":
            let total = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824
            var stats = vm_statistics64()
            var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
            let kr = withUnsafeMutablePointer(to: &stats) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count) }
            }
            if kr == KERN_SUCCESS {
                let page = Double(sysconf(_SC_PAGESIZE))
                let used = Double(stats.active_count + stats.wire_count + stats.compressor_page_count) * page / 1_073_741_824
                return String(format: "Память: занято %.1f ГБ из %.0f ГБ", used, total)
            }
            return String(format: "Память: %.0f ГБ", total)
        case "cpu":
            var l = [Double](repeating: 0, count: 3)
            getloadavg(&l, 3)
            return String(format: "Нагрузка: %.2f / %.2f / %.2f (1/5/15 мин), ядер: %d", l[0], l[1], l[2], ProcessInfo.processInfo.activeProcessorCount)
        case "ip":
            var addr: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&addr) == 0, let first = addr else { throw HandError.actionFailed("Нет сети") }
            defer { freeifaddrs(addr) }
            var ptr: UnsafeMutablePointer<ifaddrs>? = first
            while let p = ptr {
                let name = String(cString: p.pointee.ifa_name)
                if name.hasPrefix("en"), let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        return "IP: \(String(cString: host)) (\(name))"
                    }
                }
                ptr = p.pointee.ifa_next
            }
            throw HandError.actionFailed("Нет подключения")
        case "battery":
            guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
                  let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef],
                  let first = list.first,
                  let d = IOPSGetPowerSourceDescription(blob, first)?.takeUnretainedValue() as? [String: Any] else {
                return "Батареи нет (питание от сети)"
            }
            let cap = d[kIOPSCurrentCapacityKey as String] as? Int ?? 0
            let state = d[kIOPSPowerSourceStateKey as String] as? String
            let charging = d[kIOPSIsChargingKey as String] as? Bool ?? false
            let src = state == kIOPSACPowerValue ? (charging ? "заряжается" : "от сети") : "от батареи"
            return "Заряд \(cap)%, \(src)"
        default:
            throw HandError.unsupported("Нет такой справки: \(what)")
        }
    }
}
