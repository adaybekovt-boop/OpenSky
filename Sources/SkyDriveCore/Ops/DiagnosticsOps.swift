import Foundation

// MARK: - System diagnostics models & pure analyzer

public struct ProcessLoad: Sendable, Equatable {
    public let name: String
    public let cpuPercent: Double
    public let memPercent: Double

    public init(name: String, cpuPercent: Double, memPercent: Double) {
        self.name = name
        self.cpuPercent = cpuPercent
        self.memPercent = memPercent
    }
}

public struct SystemDiagnosticsSnapshot: Sendable, Equatable {
    public let load1m: Double
    public let cpuCores: Int
    public let ramUsedGB: Double
    public let ramTotalGB: Double
    public let diskFreeGB: Double
    public let thermalState: ProcessInfo.ThermalState
    public let topProcesses: [ProcessLoad]

    public init(
        load1m: Double,
        cpuCores: Int,
        ramUsedGB: Double,
        ramTotalGB: Double,
        diskFreeGB: Double,
        thermalState: ProcessInfo.ThermalState,
        topProcesses: [ProcessLoad]
    ) {
        self.load1m = load1m
        self.cpuCores = cpuCores
        self.ramUsedGB = ramUsedGB
        self.ramTotalGB = ramTotalGB
        self.diskFreeGB = diskFreeGB
        self.thermalState = thermalState
        self.topProcesses = topProcesses
    }
}

public enum DiagnosticsAnalyzer {
    /// Parses `ps -Aceo pcpu=,pmem=,comm=` output, grouping helper processes under their parent app name.
    public static func parseProcesses(_ stdout: String) -> [ProcessLoad] {
        var grouped: [String: (cpu: Double, mem: Double)] = [:]
        for rawLine in stdout.split(separator: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty else { continue }
            let parts = line.split(maxSplits: 2, omittingEmptySubsequences: true, whereSeparator: { $0.isWhitespace })
            guard parts.count == 3,
                  let cpu = Double(parts[0].replacingOccurrences(of: ",", with: ".")),
                  let mem = Double(parts[1].replacingOccurrences(of: ",", with: ".")) else { continue }
            let clean = normalizeAppName(String(parts[2]))
            guard !clean.isEmpty, clean != "ps", clean != "kernel_task" || cpu >= 40 else { continue }
            let cur = grouped[clean] ?? (0, 0)
            grouped[clean] = (cur.cpu + cpu, cur.mem + mem)
        }
        return grouped
            .map { ProcessLoad(name: $0.key, cpuPercent: $0.value.cpu, memPercent: $0.value.mem) }
            .sorted { ($0.cpuPercent + $0.memPercent * 2) > ($1.cpuPercent + $1.memPercent * 2) }
    }

    /// Collapses «Brave Browser Helper (Renderer)» → «Brave Browser», «Code Helper» → «Code», full paths → basename.
    static func normalizeAppName(_ raw: String) -> String {
        var name = URL(fileURLWithPath: raw).lastPathComponent
        let suffixes = [
            " Helper (Renderer)", " Helper (GPU)", " Helper (Plugin)", " Helper (Alerts)",
            " Helper", " Web Content", " Networking", " Graphics and Media",
        ]
        for s in suffixes {
            if let r = name.range(of: s, options: .caseInsensitive) {
                name = String(name[..<r.lowerBound])
            }
        }
        return name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Plain-language Russian explanation of why the Mac might feel slow (or confirming everything is healthy).
    public static func explain(_ s: SystemDiagnosticsSnapshot) -> String {
        let ramPct = s.ramTotalGB > 0 ? Int((s.ramUsedGB / s.ramTotalGB * 100).rounded()) : 0
        let heavyCPU = s.topProcesses.filter { $0.cpuPercent >= 25 }.prefix(3)
        let heavyRAM = s.topProcesses.sorted { $0.memPercent > $1.memPercent }.filter { $0.memPercent >= 10 }.prefix(2)

        var reasons: [String] = []
        if !heavyCPU.isEmpty {
            let list = heavyCPU.map { "\($0.name) (\(Int($0.cpuPercent.rounded()))% CPU)" }.joined(separator: ", ")
            reasons.append("Сильнее всего грузят процессор: \(list).")
        }
        if ramPct >= 82 {
            let ramList = heavyRAM.isEmpty ? "" : " (больше всего: " + heavyRAM.map {
                let gb = s.ramTotalGB * $0.memPercent / 100.0
                return String(format: "%@ %.1f ГБ", $0.name, gb)
            }.joined(separator: ", ") + ")"
            reasons.append(String(format: "Память почти забита: %.1f из %.0f ГБ (%d%%)%@.", s.ramUsedGB, s.ramTotalGB, ramPct, ramList))
        }
        if s.thermalState == .serious || s.thermalState == .critical {
            reasons.append("Mac сильно нагрет и снижает частоты.")
        }
        if s.diskFreeGB > 0 && s.diskFreeGB < 15 {
            reasons.append(String(format: "На диске осталось мало места: %.0f ГБ.", s.diskFreeGB))
        }

        if reasons.isEmpty {
            let topNote = s.topProcesses.first.map { " Самое активное сейчас: \($0.name) (\(Int($0.cpuPercent.rounded()))% CPU)." } ?? ""
            return String(format: "Система не перегружена: нагрузка %.1f на %d ядер, память %.1f из %.0f ГБ.%@", s.load1m, s.cpuCores, s.ramUsedGB, s.ramTotalGB, topNote)
        }
        return reasons.joined(separator: " ")
    }

    public static func modelDetail(_ s: SystemDiagnosticsSnapshot) -> String {
        var lines: [String] = [
            String(format: "CPU load (1m): %.2f, ядер: %d", s.load1m, s.cpuCores),
            String(format: "RAM: %.1f / %.0f ГБ", s.ramUsedGB, s.ramTotalGB),
            String(format: "Свободно на диске: %.0f ГБ", s.diskFreeGB),
            "Нагрев: \(thermalLabel(s.thermalState))",
        ]
        if !s.topProcesses.isEmpty {
            lines.append("Топ процессов:")
            for p in s.topProcesses.prefix(8) {
                let gb = s.ramTotalGB * p.memPercent / 100.0
                lines.append(String(format: "- %@: CPU %.0f%%, RAM %.1f ГБ (%.1f%%)", p.name, p.cpuPercent, gb, p.memPercent))
            }
        }
        return lines.joined(separator: "\n")
    }

    private static func thermalLabel(_ t: ProcessInfo.ThermalState) -> String {
        switch t {
        case .nominal: return "норма"
        case .fair: return "тёплый"
        case .serious: return "высокий"
        case .critical: return "критический"
        @unknown default: return "норма"
        }
    }
}

// MARK: - DiagnosticsOps handler

struct DiagnosticsOps: OperationHandler {
    let ops = ["sys.diagnose"]

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        let snap = await Self.capture()
        let reply = DiagnosticsAnalyzer.explain(snap)
        let detail = DiagnosticsAnalyzer.modelDetail(snap)
        var res = HandActionResult(tier: .urlAndWorkspace, summary: reply, detail: detail, reply: reply)
        res.keepNote = true
        return res
    }

    static func capture() async -> SystemDiagnosticsSnapshot {
        var loads = [Double](repeating: 0, count: 3)
        getloadavg(&loads, 3)
        let cores = max(1, ProcessInfo.processInfo.activeProcessorCount)
        let totalRAM = Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824

        var usedRAM = 0.0
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        if kr == KERN_SUCCESS {
            let page = Double(sysconf(_SC_PAGESIZE))
            usedRAM = Double(stats.active_count + stats.wire_count + stats.compressor_page_count) * page / 1_073_741_824
        }

        let freeDisk: Double = {
            let url = URL(fileURLWithPath: "/")
            let vals = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey])
            return Double(vals?.volumeAvailableCapacityForImportantUsage ?? 0) / 1e9
        }()

        let psOut = (try? await SystemOps.runProcess("/bin/ps", ["-Aceo", "pcpu=,pmem=,comm=", "-r"], timeout: 4))?.stdout ?? ""
        let procs = DiagnosticsAnalyzer.parseProcesses(psOut)

        return SystemDiagnosticsSnapshot(
            load1m: loads[0],
            cpuCores: cores,
            ramUsedGB: usedRAM,
            ramTotalGB: totalRAM,
            diskFreeGB: freeDisk,
            thermalState: ProcessInfo.processInfo.thermalState,
            topProcesses: procs
        )
    }
}
