import Foundation

/// OpenAI, Groq, xAI, Gemini, NVIDIA, Ollama, LM Studio and anything else that speaks `/chat/completions` with tools.
public final class OpenAICompatibleProvider: ModelProvider, Sendable {
    public let name: String
    public let modelID: String
    public let providerID: ProviderID
    public let capabilities: ProviderCapabilities
    private let apiKey: String?
    private let baseURL: URL?
    private let endpoint: URL
    private let addressProblem: String?
    private let session: URLSession
    private let ownsSession: Bool
    package let attemptBudget = Guarded<ModelAttemptBudget?>(nil)

    private struct State {
        /// This host once refused `tool_choice: "required"`: it is not sent again.
        var autoToolChoice = false
        var lastWarm: Date?
    }
    private let state = Guarded(State())

    /// `providerID` nil: guessed from the address. An address that is not https (outside this Mac) or not an address at all
    /// is never contacted: the key would go to the wrong place.
    public init(apiKey: String?, model: String, baseURL: String, name: String? = nil, providerID: ProviderID? = nil, session: URLSession? = nil) {
        let id = providerID ?? ProviderCatalog.detect(baseURL: baseURL) ?? .custom
        self.providerID = id
        self.apiKey = apiKey
        self.modelID = model
        self.name = name ?? ProviderCatalog.preset(id).title
        var caps = ProviderCatalog.capabilities(for: id, model: model)
        if id == .custom, ["gpt-oss-120b", "openai/gpt-oss-120b"].contains(model.lowercased()) {
            caps.supportsVision = false
            caps.slicesPrompt = true
            caps.stripsReasoningTags = true
            if URL(string: baseURL)?.host?.lowercased() == "api.cerebras.ai" {
                caps.supportsReasoningEffort = true
                caps.supportsCompletionBudget = true
            }
        }
        self.capabilities = caps
        switch ProviderCatalog.validate(baseURL: baseURL) {
        case .ok(let url):
            self.baseURL = url
            self.endpoint = url.appendingPathComponent("chat/completions")
            self.addressProblem = nil
        case .insecure:
            self.baseURL = nil
            self.endpoint = URL(fileURLWithPath: "/")
            self.addressProblem = "адрес без https: ключ ушёл бы открытым текстом. Допустим http только для этого Mac"
        case .invalid:
            self.baseURL = nil
            self.endpoint = URL(fileURLWithPath: "/")
            self.addressProblem = "адрес модели записан неправильно"
        }
        if let session { self.session = session; ownsSession = false } else {
            let c = URLSessionConfiguration.ephemeral
            c.timeoutIntervalForRequest = 120
            c.urlCache = nil
            self.session = URLSession(configuration: c)
            ownsSession = true
        }
    }

    deinit { if ownsSession { session.invalidateAndCancel() } }

    private var forcesAuto: Bool { state.withLock { $0.autoToolChoice } }
    private func rememberAuto() { state.withLock { $0.autoToolChoice = true } }

    private func makeRequest(_ request: ModelRequest, forceAuto: Bool) throws -> URLRequest {
        var req = URLRequest(url: endpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "content-type")
        req.setValue("text/event-stream", forHTTPHeaderField: "accept")
        if let key = apiKey, !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "authorization") }
        req.httpBody = try JSONEncoder().encode(OpenAIWire.body(request, model: modelID, capabilities: capabilities, forceAuto: forceAuto))
        return req
    }

    public func stream(_ request: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> {
        let key = apiKey
        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    if let problem = self.addressProblem { throw ModelError.transport(problem) }
                    var forceAuto = self.forcesAuto
                    for attempt in 0..<2 {
                        try Task.checkCancellation()
                        let req = try self.makeRequest(request, forceAuto: forceAuto)
                        try self.attemptBudget.withLock { $0 }?.reserve(retry: attempt > 0)
                        try Task.checkCancellation()
                        let (bytes, response) = try await self.session.bytes(for: req)
                        guard let http = response as? HTTPURLResponse else { throw ModelError.transport("нет HTTP-ответа") }
                        if http.statusCode != 200 {
                            var body = ""
                            for try await line in bytes.lines { try Task.checkCancellation(); body += line; if body.count > 600 { break } }
                            // The host refuses «required» (or the model could not write a call): ask once more with «auto».
                            if attempt == 0, !forceAuto, request.speed == .fast,
                               OpenAIWire.isToolChoiceRejection(status: http.statusCode, body: body) {
                                forceAuto = true
                                self.rememberAuto()
                                continue
                            }
                            throw ModelError.http(status: http.statusCode, message: Secrets.redact(AnthropicProvider.errorText(body), secrets: [key ?? ""]))
                        }
                        let decoder = OpenAIStreamDecoder(stripsReasoningTags: self.capabilities.stripsReasoningTags, streamsReply: true)
                        for try await line in bytes.lines {
                            try Task.checkCancellation()
                            guard line.hasPrefix("data:") else { continue }
                            for e in try decoder.feed(line.dropFirst(5).trimmingCharacters(in: .whitespaces)) { continuation.yield(e) }
                        }
                        if !decoder.finished { for e in try decoder.feed("[DONE]") { continuation.yield(e) } }
                        continuation.finish()
                        return
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish(throwing: CancellationError())
                } catch let e as ModelError {
                    continuation.finish(throwing: e)
                } catch let e as URLError where e.code == .cancelled {
                    continuation.finish(throwing: CancellationError())
                } catch {
                    continuation.finish(throwing: ModelError.transport(Secrets.redact(error.localizedDescription, secrets: [key ?? ""])))
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Opens the TLS connection while the user is still speaking. `GET /models` is answered by every host
    /// (a HEAD on `/chat/completions` gets 404/405 from most), and the connection is kept in the session's pool.
    public func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async {
        guard let baseURL else { return }
        let skip: Bool = state.withLock { s in
            if let t = s.lastWarm, Date().timeIntervalSince(t) < 240 { return true }
            s.lastWarm = Date()
            return false
        }
        if skip { return }
        var req = URLRequest(url: baseURL.appendingPathComponent("models"))
        req.httpMethod = "GET"
        req.timeoutInterval = 4
        if let key = apiKey, !key.isEmpty { req.setValue("Bearer \(key)", forHTTPHeaderField: "authorization") }
        do {
            try attemptBudget.withLock { $0 }?.reserve(warmup: true)
            try Task.checkCancellation()
            _ = try await session.data(for: req)
        } catch { return }
    }
}
