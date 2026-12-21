import Foundation

public struct ProviderProbeResult: Sendable, Equatable {
    public enum Verdict: Sendable, Equatable { case ok, badKey, limited, unreachable, notFound, other }
    public var verdict: Verdict
    public var latencyMs: Int
    /// Ids of the models the key can use, as the service lists them (empty when it does not list any).
    public var models: [String]
    /// A sentence for the person: «Подключено · 142 мс», «Ключ не подходит».
    public var message: String
    public var isConnected: Bool { verdict == .ok || verdict == .limited }

    public init(verdict: Verdict, latencyMs: Int, models: [String], message: String) {
        self.verdict = verdict
        self.latencyMs = latencyMs
        self.models = models
        self.message = message
    }
}

/// The «Проверить» button: one light request that says whether the key works, how fast the service answers
/// and which models it offers.
public enum ProviderProbe {
    public static func check(provider: ProviderID, baseURL: String, apiKey: String?, session: URLSession? = nil) async -> ProviderProbeResult {
        func fail(_ v: ProviderProbeResult.Verdict, _ text: String) -> ProviderProbeResult { ProviderProbeResult(verdict: v, latencyMs: 0, models: [], message: text) }
        guard case .ok(let base) = ProviderCatalog.validate(baseURL: baseURL) else {
            return fail(.other, "Адрес записан неправильно или без https")
        }
        let preset = ProviderCatalog.preset(provider)
        if preset.needsKey, (apiKey ?? "").isEmpty { return fail(.badKey, "Сначала вставьте ключ") }
        var url = base.appendingPathComponent(provider == .anthropic ? "v1/models" : "models")
        if provider == .anthropic, var c = URLComponents(url: url, resolvingAgainstBaseURL: false) {
            c.queryItems = [URLQueryItem(name: "limit", value: "100")]
            url = c.url ?? url
        }
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.timeoutInterval = 12
        if let key = apiKey, !key.isEmpty {
            if provider == .anthropic {
                req.setValue(key, forHTTPHeaderField: "x-api-key")
                req.setValue(AnthropicWire.version, forHTTPHeaderField: "anthropic-version")
            } else {
                req.setValue("Bearer \(key)", forHTTPHeaderField: "authorization")
            }
        }
        let own: URLSession
        let ownsSession: Bool
        if let session { own = session; ownsSession = false } else {
            let c = URLSessionConfiguration.ephemeral
            c.urlCache = nil
            own = URLSession(configuration: c)
            ownsSession = true
        }
        defer { if ownsSession { own.finishTasksAndInvalidate() } }
        let started = Date()
        do {
            let (data, response) = try await own.data(for: req)
            let ms = Int(Date().timeIntervalSince(started) * 1000)
            guard let http = response as? HTTPURLResponse else { return fail(.unreachable, "Нет ответа от сервера") }
            switch http.statusCode {
            case 200..<300:
                let models = parseModels(data)
                let mark = models.isEmpty ? "" : " · моделей: \(models.count)"
                return ProviderProbeResult(verdict: .ok, latencyMs: ms, models: models, message: "Подключено · \(ms) мс\(mark)")
            case 401, 403:
                return ProviderProbeResult(verdict: .badKey, latencyMs: ms, models: [], message: "Ключ не подходит этому сервису")
            case 429:
                return ProviderProbeResult(verdict: .limited, latencyMs: ms, models: [], message: "Сервис отвечает, но ограничил запросы: ключ пока проверить нельзя")
            case 404:
                return ProviderProbeResult(verdict: .notFound, latencyMs: ms, models: [], message: "Сервер ответил, но такого адреса у него нет. Проверьте адрес")
            default:
                let text = Secrets.redact(AnthropicProvider.errorText(String(decoding: data.prefix(400), as: UTF8.self)), secrets: [apiKey ?? ""])
                return ProviderProbeResult(verdict: .other, latencyMs: ms, models: [], message: "Сервер ответил \(http.statusCode): \(text)")
            }
        } catch let e as URLError where e.code == .cancelled {
            return fail(.other, "Проверка отменена")
        } catch {
            return fail(.unreachable, "Нет связи с сервером. Проверьте интернет и адрес")
        }
    }

    /// `{"data":[{"id":"…"}]}` (OpenAI, Groq, xAI, NVIDIA, Anthropic), `{"data":[{"id":"models/…"}]}` (Gemini), `{"models":[{"name":…}]}` (Ollama).
    static func parseModels(_ data: Data) -> [String] {
        guard let o = (try? JSONDecoder().decode(JSONValue.self, from: data))?.object else { return [] }
        var ids: [String] = []
        if case .array(let items)? = o["data"] {
            ids = items.compactMap { $0.object?["id"]?.string }
        } else if case .array(let items)? = o["models"] {
            ids = items.compactMap { $0.object?["name"]?.string ?? $0.object?["id"]?.string }
        }
        return Array(Set(ids.map(ProviderCatalog.cleanModelID))).sorted()
    }
}
