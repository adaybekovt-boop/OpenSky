import AppKit
import Foundation
import Network
import SkyDriveCore

/// What the user's own Brave looked like: process ids and the on-screen windows of those processes.
struct BraveFootprint: Codable, Equatable, Sendable {
    struct Win: Codable, Equatable, Sendable { let number: Int; let title: String; let x: Int; let y: Int; let w: Int; let h: Int }
    var pids: [Int32]
    var windows: [Win]

    static func capture(bundleID: String) -> BraveFootprint {
        let pids = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).map(\.processIdentifier).sorted()
        var wins: [Win] = []
        let list = (CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]]) ?? []
        for w in list {
            guard let pid = w[kCGWindowOwnerPID as String] as? Int32, pids.contains(pid) else { continue }
            let layer = w[kCGWindowLayer as String] as? Int ?? 0
            if layer != 0 { continue }
            let b = w[kCGWindowBounds as String] as? [String: Any] ?? [:]
            let num = w[kCGWindowNumber as String] as? Int ?? 0
            wins.append(Win(number: num, title: w[kCGWindowName as String] as? String ?? "",
                            x: Int((b["X"] as? Double) ?? 0), y: Int((b["Y"] as? Double) ?? 0),
                            w: Int((b["Width"] as? Double) ?? 0), h: Int((b["Height"] as? Double) ?? 0)))
        }
        return BraveFootprint(pids: pids, windows: wins.sorted { $0.number < $1.number })
    }
}

/// A tiny loopback HTTP server: every request gets a page whose <title> comes from a fixture table.
// Not Sendable on its own: it holds an NWListener (Network framework) and is started and stopped from one place by the bench.
final class FixtureServer: @unchecked Sendable {
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "skydrive.fixture.server")
    private(set) var port: UInt16 = 0
    private let titles: [String: String]

    init(titles: [String: String]) { self.titles = titles }

    func start() async throws {
        let l = try NWListener(using: .tcp, on: .any)
        listener = l
        l.newConnectionHandler = { [titles] conn in
            conn.start(queue: DispatchQueue.global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                let req = String(decoding: data ?? Data(), as: UTF8.self)
                let first = req.split(separator: "\r\n").first.map(String.init) ?? ""
                let path = first.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
                var host = ""
                for line in req.split(separator: "\r\n") where line.lowercased().hasPrefix("host:") {
                    host = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                    if let c = host.firstIndex(of: ":") { host = String(host[..<c]) }
                }
                let title = titles["\(host)\(path)"] ?? titles["\(host)/"] ?? "SkyDrive test page"
                let body = "<!doctype html><html><head><meta charset=\"utf-8\"><title>\(title)</title></head><body><h1>\(title)</h1></body></html>"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            nonisolated(unsafe) var resumed = false
            l.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    if !resumed { resumed = true; cont.resume() }
                case .failed(let e):
                    if !resumed { resumed = true; cont.resume(throwing: e) }
                default: break
                }
            }
            l.start(queue: queue)
        }
        port = l.port?.rawValue ?? 0
    }

    func stop() { listener?.cancel(); listener = nil }
}

/// A separate Brave instance (own temporary profile, own window, remote-debugging port) with test tabs only.
// Not Sendable on its own: it holds a Process (the Brave child) and temporary-profile state, driven from one place by the bench.
final class BraveSandbox: @unchecked Sendable {
    struct Fixture { let key: String; let title: String }

    static let fixture: [(host: String, path: String, title: String)] = [
        ("youtube.localhost", "/watch/unreal", "Unreal Engine 5 — уроки — YouTube"),
        ("github.localhost", "/axterminator", "AXTerminator · GitHub"),
        ("wikipedia.localhost", "/swift", "Swift — Википедия"),
        ("habr.localhost", "/rust", "Статья про Rust — Хабр"),
        ("youtube.localhost", "/watch/swiftui", "SwiftUI animations — YouTube"),
        ("docs.localhost", "/concurrency", "Документация: Swift Concurrency"),
        ("test.localhost", "/home", "Тестовая вкладка SkyDrive"),
    ]

    let bundleID: String
    let appURL: URL
    let profileDir: URL
    let cdpPort: Int
    private(set) var server: FixtureServer?
    private(set) var pid: Int32?
    let backend: CDPChromiumBackend

    init?(bundleID: String, appURL: URL, supportDir: URL) {
        self.bundleID = bundleID
        self.appURL = appURL
        self.profileDir = supportDir.appendingPathComponent("sandbox-browser-\(UUID().uuidString.prefix(8))", isDirectory: true)
        self.cdpPort = Int.random(in: 49300...49899)
        self.backend = CDPChromiumBackend(port: cdpPort)
    }

    func start() async throws {
        var titles: [String: String] = [:]
        // Titles are keyed by host+path; the port is part of the Host header, which the server strips.
        for f in Self.fixture { titles["\(f.host)\(f.path)"] = f.title }
        let s = FixtureServer(titles: titles)
        try await s.start()
        server = s
        try FileManager.default.createDirectory(at: profileDir, withIntermediateDirectories: true)

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = ["-n", "-g", "-a", appURL.path, "--args",
                       "--user-data-dir=\(profileDir.path)", "--remote-debugging-port=\(cdpPort)",
                       "--no-first-run", "--no-default-browser-check", "--disable-sync",
                       "--new-window", "about:blank"]
        try p.run()
        p.waitUntilExit()

        for _ in 0..<80 {
            if await backend.isReachable() { break }
            try await Task.sleep(for: .milliseconds(250))
        }
        guard await backend.isReachable() else { throw HandError.actionFailed("sandbox-браузер не поднялся") }
        pid = Self.findPID(profile: profileDir.path)
    }

    static func findPID(profile: String) -> Int32? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,command="]
        let out = Pipe()
        p.standardOutput = out
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        var best: Int32?
        for line in String(decoding: data, as: UTF8.self).split(separator: "\n") {
            guard line.contains("--user-data-dir=\(profile)"), !line.contains("--type=") else { continue }
            if let pidStr = line.split(separator: " ").first, let pid = Int32(pidStr) { best = min(best ?? pid, pid) }
        }
        return best
    }

    func url(_ host: String, _ path: String) -> String { "http://\(host):\(server?.port ?? 0)\(path)" }

    /// Replace everything with the fixture; the last tab ("test.localhost/home") ends up active.
    func resetFixture() async throws {
        let old = try await backend.listTabs(bundleID: bundleID)
        for f in Self.fixture { try await backend.openTab(bundleID: bundleID, url: url(f.host, f.path), windowID: nil) }
        try await backend.closeTabs(bundleID: bundleID, tabs: old)
        // wait until all titles are loaded
        for _ in 0..<40 {
            let tabs = try await backend.listTabs(bundleID: bundleID)
            if tabs.count == Self.fixture.count, tabs.allSatisfy({ !$0.title.isEmpty && !$0.title.hasPrefix("localhost") && $0.title != "about:blank" }) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    func shutdown() async {
        await backend.closeBrowser()
        for _ in 0..<40 {
            if await !backend.isReachable() { break }
            try? await Task.sleep(for: .milliseconds(150))
        }
        // Only the process we started: found by its private profile path.
        if let pid = Self.findPID(profile: profileDir.path) { kill(pid, SIGTERM) }
        try? await Task.sleep(for: .milliseconds(400))
        if let pid = Self.findPID(profile: profileDir.path) { kill(pid, SIGKILL) }
        server?.stop()
        try? FileManager.default.removeItem(at: profileDir)
    }

    var profileRemoved: Bool { !FileManager.default.fileExists(atPath: profileDir.path) }
}
