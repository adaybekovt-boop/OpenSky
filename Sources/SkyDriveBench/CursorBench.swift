import AppKit
import Foundation
import SkyDriveCore
import SkyDriveUI

/// `SkyDriveBench cursor-frames [--out docs/cursor]` and `SkyDriveBench cursor-idle [--seconds 60] [--out docs/cursor/idle.md]`
enum CursorBench {
    @MainActor
    static func frames(args: [String]) {
        UIBench.useRepositoryMark()
        let dir = URL(fileURLWithPath: value("--out", in: args) ?? FileManager.default.currentDirectoryPath + "/docs/cursor", isDirectory: true)
        do {
            let files = try CursorFrames.renderAll(to: dir)
            for f in files { print("записано: \(f.path)") }
        } catch {
            print("ошибка: \(error.localizedDescription)")
        }
    }

    /// Cursor visible and breathing for `seconds`, then hidden for a while: CPU and memory of this process, plus WindowServer's CPU time as context.
    @MainActor
    static func idle(args: [String]) {
        let seconds = Int(value("--seconds", in: args) ?? "") ?? 60
        let out = value("--out", in: args)
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        let controller = OverlayController()

        func cpuSeconds() -> Double {
            var u = rusage(); getrusage(RUSAGE_SELF, &u)
            return Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1_000_000
        }
        func footprintMB() -> Double {
            var info = task_vm_info_data_t()
            var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
            let r = withUnsafeMutablePointer(to: &info) {
                $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count) }
            }
            return r == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : -1
        }
        func windowServerCPU() -> Double? {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/bin/ps"); p.arguments = ["-o", "cputime=", "-p", windowServerPID() ?? "1"]
            let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
            guard (try? p.run()) != nil else { return nil }
            p.waitUntilExit()
            let s = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let parts = s.split(separator: ":").map(String.init)
            guard let last = parts.last, let sec = Double(last) else { return nil }
            let mins = parts.dropLast().reversed().enumerated().reduce(0.0) { $0 + (Double($1.element) ?? 0) * pow(60, Double($1.offset + 1)) }
            return mins + sec
        }
        func windowServerPID() -> String? {
            let p = Process(); p.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep"); p.arguments = ["-x", "WindowServer"]
            let pipe = Pipe(); p.standardOutput = pipe
            guard (try? p.run()) != nil else { return nil }
            p.waitUntilExit()
            return String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?.split(separator: "\n").first.map(String.init)
        }
        func pump(_ sec: Double) { RunLoop.main.run(until: Date().addingTimeInterval(sec)) }

        var md = "# Курсор в покое: CPU и память\n\n\(ISO8601DateFormatter().string(from: Date())) · дисплеев: \(NSScreen.screens.count)\n\n"
        md += "| этап | интервал, с | CPU процесса, % | память (phys footprint), МБ |\n|---|---|---|---|\n"
        func phase(_ title: String, _ total: Int, step: Int = 5) -> (Double, Double) {
            var sumCPU = 0.0, last = cpuSeconds(), lastT = Date()
            let startWS = windowServerCPU(), startT = Date()
            var elapsed = 0
            var peakMB = 0.0
            while elapsed < total {
                pump(Double(step))
                let c = cpuSeconds(), t = Date()
                let pct = (c - last) / t.timeIntervalSince(lastT) * 100
                sumCPU += c - last
                last = c; lastT = t
                let mb = footprintMB(); peakMB = max(peakMB, mb)
                elapsed += step
                md += "| \(title) | \(elapsed - step)–\(elapsed) | \(String(format: "%.2f", pct)) | \(String(format: "%.1f", mb)) |\n"
            }
            let wall = Date().timeIntervalSince(startT)
            let ws = windowServerCPU().flatMap { end in startWS.map { (end - $0) / wall * 100 } }
            let avg = sumCPU / wall * 100
            md += "| **\(title): среднее** | \(total) | **\(String(format: "%.2f", avg))** | пик \(String(format: "%.1f", peakMB)) |\n"
            if let ws { md += "| \(title): WindowServer за то же время (весь компьютер, для сравнения) | \(total) | \(String(format: "%.1f", ws)) | — |\n" }
            return (avg, peakMB)
        }

        let base = footprintMB()
        pump(1)
        controller.showAtRest()
        pump(1.5)
        let shown = phase("курсор виден, дышит", seconds)
        controller.hide()
        pump(1)
        let hidden = phase("курсор скрыт", min(seconds, 20))
        md += "\nПамять до показа: \(String(format: "%.1f", base)) МБ.\n"
        print(md)
        print("итого: виден \(String(format: "%.2f", shown.0)) % CPU, пик \(String(format: "%.1f", shown.1)) МБ; скрыт \(String(format: "%.2f", hidden.0)) % CPU")
        if let out { try? md.write(toFile: out, atomically: true, encoding: .utf8) }
    }

    static func value(_ flag: String, in args: [String]) -> String? {
        args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil }
    }
}
