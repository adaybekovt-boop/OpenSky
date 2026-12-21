import Foundation
import SkyDriveCore

extension Phase5Bench {
    struct Invalid: Error {
        let message: String
        init(_ message: String) { self.message = message }
    }

    struct Options {
        var samples: [Sample]
        var output: URL
        var speeds: [ModelSpeed]
        var maxTurns: Int
        var bypass: Bool
        var live: Live?

        init(_ args: [String]) throws {
            let flags = ["--live", "--offline", "--bypass-router"]
            let values = ["--speed", "--limit", "--tests", "--checks", "--held-out", "--label", "--out-dir",
                          "--max-turns", "--max-calls", "--max-cents", "--reserve-cents", "--provider", "--model", "--secondary"]
            var input = args.makeIterator()
            var params: [String: String] = [:]
            while let flag = input.next() {
                guard params[flag] == nil else { throw Invalid("Повтор параметра.") }
                if flags.contains(flag) { params[flag] = "yes"; continue }
                guard values.contains(flag), let value = input.next(), !value.isEmpty, !value.hasPrefix("--") else {
                    throw Invalid("Неизвестный параметр или нет значения.")
                }
                params[flag] = value
            }
            func positive(_ name: String, _ fallback: Int? = nil) throws -> Int {
                guard let n = params[name].flatMap(Int.init) ?? (params[name] == nil ? fallback : nil), n > 0 else {
                    throw Invalid("Нужно положительное целое значение \(name).")
                }
                return n
            }
            let label = params["--label"] ?? "run"
            guard label.wholeMatch(of: /[\p{L}\d_-]{1,64}/) != nil else { throw Invalid("Проверьте имя отчёта.") }
            output = URL(fileURLWithPath: params["--out-dir"] ?? "bench_results/astra", isDirectory: true)
                .appendingPathComponent("phase5_\(label)")
            switch params["--speed"] ?? "both" {
            case "both": speeds = [.fast, .accurate]
            case "fast": speeds = [.fast]
            case "accurate": speeds = [.accurate]
            default: throw Invalid("Режимы --speed fast, accurate, both.")
            }
            bypass = params["--bypass-router"] != nil
            maxTurns = try positive("--max-turns", 2)
            guard maxTurns <= 10 else { throw Invalid("Допустимо до десяти ходов.") }
            let path = params["--tests"] ?? "docs/phase5_unknown_100.txt"
            let canonical = URL(fileURLWithPath: path).standardizedFileURL == URL(fileURLWithPath: "docs/phase5_unknown_100.txt").standardizedFileURL
            let checks = params["--checks"] ?? (canonical ? "bench_results/astra/phase5_args.tsv" : nil)
            let all = try Sample.read(path, heldOut: params["--held-out"], checks: checks)
            samples = Array(all.prefix(try positive("--limit", all.count)))
            if params["--live"] != nil {
                guard params["--offline"] == nil,
                      let primary = params["--provider"], let model = params["--model"],
                      let budget = try ModelAttemptBudget(calls: positive("--max-calls"), cents: positive("--max-cents"),
                                                          reserveCents: positive("--reserve-cents")) else {
                    throw Invalid("Для --live нужны явные провайдер, модель, предел запросов и бюджета с резервом на попытку.")
                }
                live = try Live(provider: primary, model: model, secondary: params["--secondary"], budget: budget)
            } else if bypass || params.keys.contains(where: { ["--provider", "--model", "--secondary", "--max-calls",
                                                                "--max-cents", "--reserve-cents"].contains($0) }) {
                throw Invalid("По умолчанию сеть отключена. Для сравнения модели нужны --live, тестовый ключ и лимиты.")
            }
        }
    }

    /// Do not follow a redirect with credentials, or start a second uncounted request.
    final class NoRedirect: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest) async -> URLRequest? { nil }
    }

    struct Live {
        let session: URLSession
        let provider: any ModelProvider
        let description: String
        let budget: ModelAttemptBudget
        let switches: Guarded<Int>

        init(provider: String, model: String, secondary: String?, budget: ModelAttemptBudget) throws {
            let config = URLSessionConfiguration.ephemeral
            config.httpCookieStorage = nil
            config.urlCredentialStorage = nil
            config.urlCache = nil
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 90
            let session = URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
            self.session = session
            self.budget = budget
            let switches = Guarded(0)
            self.switches = switches
            func make(_ raw: String, _ model: String, _ variable: String) throws -> any ModelProvider {
                guard let id = ProviderID(rawValue: raw.lowercased()), id != .custom, id != .local,
                      model.wholeMatch(of: /[a-zA-Z0-9_\-.:\/]{1,128}/) != nil else {
                    throw Invalid("Для теста нужен известный облачный провайдер и явная модель.")
                }
                guard let key = ProcessInfo.processInfo.environment[variable]?.trimmingCharacters(in: .whitespacesAndNewlines),
                      !key.isEmpty else { throw Invalid("Не задан отдельный тестовый ключ \(variable).") }
                let base = ProviderCatalog.preset(id).baseURL
                if id == .anthropic {
                    let p = AnthropicProvider(apiKey: key, model: model, baseURL: base, session: session)
                    p.attemptBudget.withLock { $0 = budget }
                    return p
                }
                let p = OpenAICompatibleProvider(apiKey: key, model: model, baseURL: base, providerID: id, session: session)
                p.attemptBudget.withLock { $0 = budget }
                return p
            }
            let first = try make(provider, model, "SKYDRIVE_PHASE5_TEST_KEY")
            if let secondary, secondary != "none" {
                let pair = secondary.split(separator: ":", maxSplits: 1).map(String.init)
                guard pair.count == 2 else { throw Invalid("Укажите --secondary ID:MODEL или none.") }
                let second = try make(pair[0], pair[1], "SKYDRIVE_PHASE5_SECONDARY_TEST_KEY")
                let fallback = FallbackProvider(primary: first, secondary: second)
                fallback.onSwitch = { _, _ in switches.withLock { $0 += 1 } }
                self.provider = fallback
                description = "\(provider) \(model) → \(secondary)"
            } else {
                self.provider = first
                description = "\(provider) \(model)"
            }
        }
    }
}
