import Foundation
import Testing
@testable import SkyDriveCore

/// A server that answers from a script and remembers what it was asked. Replies can arrive in tiny pieces
/// (down to one byte), which splits Cyrillic letters in the middle.
final class ScriptedHTTP: URLProtocol, @unchecked Sendable {
    struct Reply { var status: Int; var body: String; var chunk: Int = 0 }
    struct Seen { var url: String; var method: String; var headers: [String: String]; var body: String }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var queue: [Reply] = []
    nonisolated(unsafe) private static var log: [Seen] = []

    static func reset(_ replies: [Reply]) { lock.withLock { queue = replies; log = [] } }
    static var seen: [Seen] { lock.withLock { log } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        var data = request.httpBody ?? Data()
        if let s = request.httpBodyStream {
            s.open(); var buf = [UInt8](repeating: 0, count: 4096)
            while s.hasBytesAvailable { let n = s.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
            s.close()
        }
        var headers: [String: String] = [:]
        for (k, v) in request.allHTTPHeaderFields ?? [:] { headers[k.lowercased()] = v }
        let reply: Reply = Self.lock.withLock {
            Self.log.append(Seen(url: request.url?.absoluteString ?? "", method: request.httpMethod ?? "GET", headers: headers, body: String(decoding: data, as: UTF8.self)))
            return Self.queue.isEmpty ? Reply(status: 500, body: "no reply left") : Self.queue.removeFirst()
        }
        guard let url = request.url, let resp = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: ["content-type": "text/event-stream"]) else { return }
        client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
        let bytes = Data(reply.body.utf8)
        if reply.chunk > 0 {
            var i = 0
            while i < bytes.count { client?.urlProtocol(self, didLoad: bytes.subdata(in: i..<min(i + reply.chunk, bytes.count))); i += reply.chunk }
        } else {
            client?.urlProtocol(self, didLoad: bytes)
        }
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

private func session() -> URLSession {
    let c = URLSessionConfiguration.ephemeral
    c.protocolClasses = [ScriptedHTTP.self]
    return URLSession(configuration: c)
}

private func sse(_ events: [String]) -> String { events.map { "data: \($0)\n\n" }.joined() + "data: [DONE]\n\n" }

private let replyStream = sse([
    #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"reply","arguments":"{\"text\":\"Привет, мир\"}"}}]}}]}"#,
    #"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#,
])

private func ask(_ p: any ModelProvider, speed: ModelSpeed = .fast) async throws -> [ModelEvent] {
    var out: [ModelEvent] = []
    for try await e in p.stream(ModelRequest(system: "S", tools: ModelTools.all, messages: [.user("привет")], speed: speed)) { out.append(e) }
    return out
}

private func replyText(_ events: [ModelEvent]) -> String? {
    for case .toolCall(let c) in events where c.name == "reply" { return c.input.object?["text"]?.string }
    return nil
}

@Suite("Providers: the real HTTP path, replayed", .serialized)
struct ProviderWireReplayTests {
    @Test("Cyrillic cut in the middle of a letter still arrives whole")
    func splitUTF8() async throws {
        ScriptedHTTP.reset([.init(status: 200, body: replyStream, chunk: 1)])
        let p = OpenAICompatibleProvider(apiKey: "k", model: "m", baseURL: "https://llm.example.com/v1", session: session())
        #expect(replyText(try await ask(p)) == "Привет, мир")
    }

    @Test("a host that refuses «required» is asked again with «auto», and remembered")
    func toolChoiceRetry() async throws {
        ScriptedHTTP.reset([
            .init(status: 400, body: #"{"error":{"message":"tool_choice required is not supported for this model","code":"tool_use_failed"}}"#),
            .init(status: 200, body: replyStream),
            .init(status: 200, body: replyStream),
        ])
        let p = OpenAICompatibleProvider(apiKey: "k", model: "m", baseURL: "https://llm.example.com/v1", providerID: .custom, session: session())
        #expect(replyText(try await ask(p)) == "Привет, мир")
        #expect(replyText(try await ask(p)) == "Привет, мир")
        let seen = ScriptedHTTP.seen
        #expect(seen.count == 3)
        #expect(seen[0].body.contains(#""tool_choice":"required""#))
        #expect(seen[1].body.contains(#""tool_choice":"auto""#))
        #expect(seen[2].body.contains(#""tool_choice":"auto""#))     // the third request does not try «required» again
    }

    @Test("a limit on the first service is answered by the second through real requests")
    func rateLimitFallback() async throws {
        ScriptedHTTP.reset([
            .init(status: 429, body: #"{"error":{"message":"Rate limit reached for gsk_abcdefghijklmnopqrstuvwxyz0123"}}"#),
            .init(status: 200, body: replyStream),
        ])
        let a = OpenAICompatibleProvider(apiKey: "gsk_abcdefghijklmnopqrstuvwxyz0123", model: "m", baseURL: "https://api.groq.com/openai/v1", session: session())
        let b = OpenAICompatibleProvider(apiKey: "AIzaSyABCDEFGHIJKLMNOPQRSTUVWXYZ0123456", model: "gemini-3.8-flash",
                                         baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", session: session())
        let events = try await ask(FallbackProvider(primary: a, secondary: b))
        #expect(replyText(events) == "Привет, мир")
        let seen = ScriptedHTTP.seen
        #expect(seen.count == 2)
        #expect(seen[0].url == "https://api.groq.com/openai/v1/chat/completions")
        #expect(seen[1].url == "https://generativelanguage.googleapis.com/v1beta/openai/chat/completions")
        // each key goes only to its own host
        #expect(seen[0].headers["authorization"] == "Bearer gsk_abcdefghijklmnopqrstuvwxyz0123")
        #expect(seen[1].headers["authorization"] == "Bearer AIzaSyABCDEFGHIJKLMNOPQRSTUVWXYZ0123456")
        #expect(!seen[1].body.contains("additionalProperties"))     // Gemini's validator rejects it
    }

    @Test("plain http to a cloud address is never sent: the key would travel in the open")
    func noPlainHTTP() async {
        ScriptedHTTP.reset([.init(status: 200, body: replyStream)])
        let p = OpenAICompatibleProvider(apiKey: "sk-secret-secret-secret-1234", model: "m", baseURL: "http://api.example.com/v1", session: session())
        do { _ = try await ask(p); Issue.record("it was sent") }
        catch let e as ModelError { #expect({ if case .transport = e { return true } else { return false } }()) }
        catch { Issue.record("wrong error") }
        #expect(ScriptedHTTP.seen.isEmpty)
    }

    @Test("Astra — неверный адрес модели не разрешает отправить данные другому сервису")
    func invalidAstraEndpoint() async {
        let http = session()
        defer { http.invalidateAndCancel() }
        ScriptedHTTP.reset(Array(repeating: .init(status: 400, body: "{}"), count: 8))
        for input in ["не адрес", "ftp://provider.invalid", "http://127.example.invalid/v1"] {
            let p = AnthropicProvider(apiKey: "fixture", baseURL: input, session: http)
            await p.warmUp(system: "S", tools: [], speed: .fast)
            do {
                _ = try await ask(p)
                Issue.record("Недопустимый адрес должен остановить запрос")
            } catch ModelError.transport { }
            catch { Issue.record("Ожидался локальный отказ") }
        }
        #expect(ScriptedHTTP.seen.isEmpty)
        #expect(!ProviderCatalog.isLocalHost("127.0.0.1.example.invalid"))
        #expect(!ProviderCatalog.isLocalHost("127.255.0.256"))
        #expect(ProviderCatalog.isLocalHost("127.0.1.1"))
    }

    @Test("Astra — перенаправление не меняет сервис, протокол, порт или метод")
    func redirectsAstraProvider() throws {
        func request(_ address: String, method: String = "POST") throws -> URLRequest {
            var r = URLRequest(url: try #require(URL(string: address)))
            r.httpMethod = method
            return r
        }
        let a = try request("https://api.example.invalid/v1/messages")
        let b = try request("https://API.example.invalid:443/v1/messages/")
        #expect(ProviderSession.sameOrigin(a, b))
        #expect(!ProviderSession.sameOrigin(nil, b))
        let get = try request("https://api.example.invalid/v1/messages", method: "GET")
        #expect(!ProviderSession.sameOrigin(a, get))
        for target in ["https://api.example.invalid:444/v1", "https://other.invalid/v1",
                       "http://api.example.invalid/v1", "https://other@api.example.invalid/v1"] {
            let proposed = try request(target)
            #expect(!ProviderSession.sameOrigin(a, proposed))
        }
        let local = try request("http://127.0.0.1:11434/v1")
        let different = try request("http://127.0.0.1:1234/v1")
        #expect(!ProviderSession.sameOrigin(local, different))
        #expect(!ProviderSession.sameOrigin(local, a))
    }

    @Test("Astra — Phase5 запрещает даже перенаправление в пределах сервиса")
    func redirectsAstraBudget() throws {
        let base = try #require(URL(string: "https://api.example.invalid/v1/models"))
        let response = try #require(HTTPURLResponse(url: base, statusCode: 307, httpVersion: nil, headerFields: nil))
        let same = URLRequest(url: base.appendingPathComponent("list"))
        let other = URLRequest(url: try #require(URL(string: "https://other.invalid/models")))
        for allowed in [false, true] {
            let config = URLSessionConfiguration.ephemeral
            config.protocolClasses = [ScriptedHTTP.self]
            let s = ProviderSession.make(config, allowSameOrigin: allowed)
            defer { s.invalidateAndCancel() }
            let handler = try #require(s.delegate as? ProviderSession.Redirects)
            let task = s.dataTask(with: base)  // suspended, no traffic
            let results = Guarded<[Bool]>([])
            for proposed in [same, other] {
                handler.urlSession(s, task: task, willPerformHTTPRedirection: response, newRequest: proposed) { accepted in
                    results.withLock { $0.append(accepted != nil) }
                }
            }
            #expect(results.withLock { $0 } == [allowed, false])
            #expect(task.state == .suspended)
        }
    }

    @Test("an address that is not an address is never replaced by OpenAI's")
    func brokenAddress() async {
        ScriptedHTTP.reset([.init(status: 200, body: replyStream)])
        let p = OpenAICompatibleProvider(apiKey: "sk-secret-secret-secret-1234", model: "m", baseURL: "это не адрес", session: session())
        _ = try? await ask(p)
        #expect(ScriptedHTTP.seen.isEmpty)
    }

    @Test("an error from the host never echoes the key")
    func errorHidesKey() async {
        ScriptedHTTP.reset([.init(status: 401, body: #"{"error":{"message":"Incorrect API key provided: xai-abcdefghijklmnopqrstuvwxyz0123"}}"#)])
        let p = OpenAICompatibleProvider(apiKey: "xai-abcdefghijklmnopqrstuvwxyz0123", model: "m", baseURL: "https://api.x.ai/v1", session: session())
        do { _ = try await ask(p); Issue.record("no error") }
        catch {
            let text = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            #expect(text.contains("401") && !text.contains("abcdefghijklmnop"))
        }
    }

    @Test("warm-up is a GET on /models, and not repeated within minutes")
    func warmUp() async {
        ScriptedHTTP.reset([.init(status: 200, body: "{}"), .init(status: 200, body: "{}")])
        let p = OpenAICompatibleProvider(apiKey: "k", model: "m", baseURL: "https://api.openai.com/v1", session: session())
        await p.warmUp(system: "S", tools: [], speed: .fast)
        await p.warmUp(system: "S", tools: [], speed: .fast)
        let seen = ScriptedHTTP.seen
        #expect(seen.count == 1 && seen[0].method == "GET" && seen[0].url == "https://api.openai.com/v1/models")
    }

    @Test("the check button: models are read, latency is shown, a wrong key is named")
    func probe() async {
        ScriptedHTTP.reset([
            .init(status: 200, body: #"{"data":[{"id":"models/gemini-3.8-flash"},{"id":"models/gemini-3.8-pro"}]}"#),
            .init(status: 401, body: #"{"error":{"message":"API key not valid"}}"#),
            .init(status: 429, body: "{}"),
        ])
        let ok = await ProviderProbe.check(provider: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", apiKey: "AIzaSyABCDEFGHIJKLMNOPQRSTUVWXYZ0123456", session: session())
        #expect(ok.verdict == .ok && ok.models == ["gemini-3.8-flash", "gemini-3.8-pro"] && ok.message.hasPrefix("Подключено"))
        let bad = await ProviderProbe.check(provider: .gemini, baseURL: "https://generativelanguage.googleapis.com/v1beta/openai", apiKey: "AIzaSyBAD", session: session())
        #expect(bad.verdict == .badKey && !bad.isConnected)
        let limited = await ProviderProbe.check(provider: .groq, baseURL: "https://api.groq.com/openai/v1", apiKey: "gsk_abcdefghijklmnopqrstuvwxyz0123", session: session())
        #expect(limited.verdict == .limited && limited.isConnected)
        // a service that needs a key is not even asked without one
        let none = await ProviderProbe.check(provider: .groq, baseURL: "https://api.groq.com/openai/v1", apiKey: nil, session: session())
        #expect(none.verdict == .badKey)
        #expect(ScriptedHTTP.seen.count == 3)
        #expect(ScriptedHTTP.seen[0].url == "https://generativelanguage.googleapis.com/v1beta/openai/models")
    }

    @Test("a key lives in the slot of its service and host, nowhere else")
    func slots() {
        let a = ModelSlot(providerID: .groq, model: "m", baseURL: "https://api.groq.com/openai/v1")
        let b = ModelSlot(providerID: .custom, model: "m", baseURL: "https://api.groq.com.evil.example/v1")
        #expect(a.keyAccount != b.keyAccount)
        #expect(ModelSlot(providerID: .local, model: "m", baseURL: "http://localhost:11434/v1").keyIsOptional)
        #expect(!ModelSlot(providerID: .openAI, model: "m", baseURL: "https://api.openai.com/v1").keyIsOptional)
        var s = ModelSettings()
        s.kind = .openAICompatible
        s.baseURL = "http://localhost:11434/v1"
        #expect(s.keyIsOptional && s.providerID == .openAI)
    }

    @Test("a benchmark reserves every HTTP attempt even for a failed retry, warmup or fallback")
    func boundedTransport() async throws {
        let denied = ScriptedHTTP.Reply(status: 400, body: #"{"error":{"message":"tool_choice required is not supported for this model"}}"#)
        let limit = try #require(ModelAttemptBudget(calls: 8, cents: 7, reserveCents: 2))
        ScriptedHTTP.reset([.init(status: 200, body: "{}"), denied, .init(status: 429, body: "{}"),
                            .init(status: 200, body: replyStream)])
        let a = OpenAICompatibleProvider(apiKey: "fixture", model: "m", baseURL: "https://a.invalid/v1",
                                         providerID: .custom, session: session())
        let b = AnthropicProvider(apiKey: "fixture", session: session())
        a.attemptBudget.withLock { $0 = limit }
        b.attemptBudget.withLock { $0 = limit }
        await a.warmUp(system: "S", tools: [], speed: .fast)
        let provider = FallbackProvider(primary: a, secondary: b)
        let result = try? await ask(provider)
        await b.warmUp(system: "S", tools: [], speed: .fast)
        #expect(result == nil)
        #expect(limit.exhausted && limit.counts.reservedCents == 6)
        #expect(limit.counts.attempts == 3 && limit.counts.retries == 1 && limit.counts.warmups == 1)
        #expect(ScriptedHTTP.seen.count == 3)
    }

    @Test("Astra — шум и короткие фрагменты до настоящего транспорта не доходят")
    func countAstraNoiseAtTransport() async throws {
        let cap = try #require(ModelAttemptBudget(calls: 8, cents: 8, reserveCents: 1))
        let http = session()
        defer { http.invalidateAndCancel() }
        ScriptedHTTP.reset([
            .init(status: 200, body: "{}"),
            .init(status: 400, body: #"{"error":{"message":"tool_choice required is not supported for this model"}}"#),
            .init(status: 429, body: "{}"), .init(status: 200, body: replyStream)
        ])
        let first = OpenAICompatibleProvider(apiKey: "fixture", model: "m", baseURL: "https://a.invalid/v1",
                                             providerID: .custom, session: http)
        let second = OpenAICompatibleProvider(apiKey: "fixture", model: "m", baseURL: "https://b.invalid/v1",
                                              providerID: .custom, session: http)
        first.attemptBudget.withLock { $0 = cap }
        second.attemptBudget.withLock { $0 = cap }
        let pair = FallbackProvider(primary: first, secondary: second)
        let switches = Guarded(0)
        pair.onSwitch = { _, _ in switches.withLock { $0 += 1 } }
        try await AstraAudioTests.rejectedInput(using: pair)
        #expect(ScriptedHTTP.seen.map(\.method) == ["GET"])
        #expect(cap.counts.attempts == 1 && cap.counts.warmups == 1 && cap.counts.retries == 0)
        #expect(switches.withLock { $0 } == 0)

        // Positive control. The very next request consumes the armed retry and fallback.
        #expect(replyText(try await ask(pair)) == "Привет, мир")
        #expect(ScriptedHTTP.seen.map(\.method) == ["GET", "POST", "POST", "POST"])
        #expect(ScriptedHTTP.seen.last?.url == "https://b.invalid/v1/chat/completions")
        #expect(cap.counts.attempts == 4 && cap.counts.retries == 1 && switches.withLock { $0 } == 1)
    }

    @Test("a shared ceiling is atomic under concurrent streams")
    func atomicLimit() async throws {
        #expect(ModelAttemptBudget(calls: 0, cents: 10, reserveCents: 1) == nil)
        #expect(ModelAttemptBudget(calls: 5, cents: 10, reserveCents: 0) == nil)
        let limit = try #require(ModelAttemptBudget(calls: 7, cents: 100, reserveCents: 3))
        let count = await withTaskGroup(of: Bool.self, returning: Int.self) { group in
            for _ in 0..<64 { group.addTask { (try? limit.reserve()) != nil } }
            var accepted = 0
            for await ok in group where ok { accepted += 1 }
            return accepted
        }
        #expect(count == 7 && limit.exhausted && limit.counts.reservedCents == 21)
    }

    @Test("a 400 about thinking is answered by one retry without it, and the next request does not try again")
    func anthropicRetry() async throws {
        let ok = [
            #"{"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"t1","name":"reply","input":{}}}"#,
            #"{"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":"{\"text\":\"ok\"}"}}"#,
            #"{"type":"content_block_stop","index":0}"#,
            #"{"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":3}}"#,
            #"{"type":"message_stop"}"#,
        ].map { "data: \($0)\n\n" }.joined()
        ScriptedHTTP.reset([
            .init(status: 400, body: #"{"type":"error","error":{"type":"invalid_request_error","message":"thinking: disabled is not supported for this model"}}"#),
            .init(status: 200, body: ok),
            .init(status: 200, body: ok),
        ])
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [ScriptedHTTP.self]
        let p = AnthropicProvider(apiKey: "sk-ant-test-0000000000000000", model: "claude-opus-5-5", session: URLSession(configuration: c))
        for _ in 0..<2 {
            var names: [String] = []
            for try await e in p.stream(ModelRequest(system: "S", tools: ModelTools.all, messages: [.user("привет")], speed: .fast)) {
                if case .toolCall(let call) = e { names.append(call.name) }
            }
            #expect(names == ["reply"])
        }
        let seen = ScriptedHTTP.seen
        #expect(seen.count == 3)
        #expect(seen[0].body.contains("\"thinking\"") && !seen[1].body.contains("\"thinking\"") && !seen[2].body.contains("\"thinking\""))
    }
}
