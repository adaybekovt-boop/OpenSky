import Foundation
import Testing
@testable import SkyDriveCore

// MARK: - catalog

@Suite("Providers: catalog")
struct ProviderCatalogTests {
    @Test("a pasted key finds its service by prefix")
    func keyDetection() {
        #expect(ProviderCatalog.detect(key: "sk-ant-api03-abcdefghijkl") == .anthropic)
        #expect(ProviderCatalog.detect(key: "sk-proj-abcdefghijklmnop") == .openAI)
        #expect(ProviderCatalog.detect(key: "sk-abcdefghijklmnopqrst") == .openAI)
        #expect(ProviderCatalog.detect(key: "  gsk_abcdefghijklmnopqrstuvwx  ") == .groq)
        #expect(ProviderCatalog.detect(key: "nvapi-abcdefghijklmnopqrst") == .nvidia)
        #expect(ProviderCatalog.detect(key: "xai-abcdefghijklmnopqrst") == .xai)
        #expect(ProviderCatalog.detect(key: "AIzaSyABCDEFGHIJKLMNOPQRSTUVWXYZ012345") == .gemini)
        #expect(ProviderCatalog.detect(key: "что-то своё") == nil)
    }

    @Test("an address finds its preset; this Mac is local")
    func addressDetection() {
        #expect(ProviderCatalog.detect(baseURL: "https://api.groq.com/openai/v1") == .groq)
        #expect(ProviderCatalog.detect(baseURL: "https://generativelanguage.googleapis.com/v1beta/openai/") == .gemini)
        #expect(ProviderCatalog.detect(baseURL: "https://integrate.api.nvidia.com/v1") == .nvidia)
        #expect(ProviderCatalog.detect(baseURL: "http://localhost:11434/v1") == .local)
        #expect(ProviderCatalog.detect(baseURL: "https://example.org/v1") == nil)
    }

    @Test("cloud addresses need https; http is for this Mac only")
    func addressValidation() {
        #expect(ProviderCatalog.validate(baseURL: "https://api.openai.com/v1") != .invalid)
        #expect(ProviderCatalog.validate(baseURL: "http://127.0.0.1:1234/v1") != .insecure)
        #expect(ProviderCatalog.validate(baseURL: "http://api.openai.com/v1") == .insecure)
        #expect(ProviderCatalog.validate(baseURL: "api.openai.com") == .invalid)
        #expect(ProviderCatalog.validate(baseURL: "ftp://x.example/v1") == .invalid)
        #expect(ProviderCatalog.validate(baseURL: "") == .invalid)
    }

    @Test("this Mac is loopback only: a name on the local network is another computer")
    func thisMacOnly() {
        #expect(ProviderCatalog.validate(baseURL: "http://localhost:11434/v1") != .insecure)
        #expect(ProviderCatalog.validate(baseURL: "http://127.0.0.1:1234/v1") != .insecure)
        #expect(ProviderCatalog.validate(baseURL: "http://127.0.1.1:1234/v1") != .insecure)
        #expect(ProviderCatalog.validate(baseURL: "http://mini.local:11434/v1") == .insecure)
        #expect(ProviderCatalog.validate(baseURL: "https://mini.local:11434/v1") != .insecure)      // https is fine anywhere
        #expect(ProviderCatalog.validate(baseURL: "http://192.168.1.20:11434/v1") == .insecure)
    }

    @Test("a key is bound to its service and host")
    func keyAccounts() {
        let a = ProviderCatalog.keyAccount(provider: .groq, baseURL: "https://api.groq.com/openai/v1")
        let b = ProviderCatalog.keyAccount(provider: .custom, baseURL: "https://evil.example/v1")
        let c = ProviderCatalog.keyAccount(provider: .custom, baseURL: "https://other.example/v1")
        #expect(a == "provider.groq.api.groq.com")
        #expect(a != b && b != c)
        // the same host in a different case or path is the same slot
        #expect(ProviderCatalog.keyAccount(provider: .groq, baseURL: "https://API.groq.com/x") == a)
    }

    @Test("the newest fast and smart model is picked from a live list; noise is ignored")
    func modelPicking() {
        let gemini = ["models/gemini-3.6-flash", "models/gemini-3.8-flash", "models/gemini-3.8-flash-lite", "models/gemini-3.8-pro", "models/text-embedding-004", "models/gemini-3.8-flash-tts"]
        let g = ProviderCatalog.pickModels(for: .gemini, available: gemini)
        #expect(g.fast == "gemini-3.8-flash" && g.smart == "gemini-3.8-pro")
        let oa = ProviderCatalog.pickModels(for: .openAI, available: ["gpt-4o", "gpt-5", "gpt-5-mini", "gpt-5-nano", "text-embedding-3-large", "whisper-1"])
        #expect(oa.fast == "gpt-5-mini" && oa.smart == "gpt-5")
        // nothing matches: the preset's own defaults stay
        let none = ProviderCatalog.pickModels(for: .groq, available: ["something-else"])
        #expect(none.fast == ProviderCatalog.preset(.groq).fastModel)
        let groq = ProviderCatalog.pickModels(for: .groq, available: ["llama-3.3-70b-versatile", "meta-llama/llama-4-scout-17b-16e-instruct", "openai/gpt-oss-120b", "whisper-large-v3"])
        #expect(groq.fast == "llama-3.3-70b-versatile" && groq.smart == "openai/gpt-oss-120b")
        // Without Llama 3.3 the next pick is Scout, and gpt-oss-20b (no parallel tool calls) only as the last resort.
        #expect(ProviderCatalog.pickModels(for: .groq, available: ["meta-llama/llama-4-scout-17b-16e-instruct", "openai/gpt-oss-20b"]).fast.contains("llama-4-scout"))
    }

    @Test("capabilities follow the service and the model")
    func capabilities() {
        #expect(ProviderCatalog.capabilities(for: .groq, model: "openai/gpt-oss-20b").supportsVision == false)
        #expect(ProviderCatalog.capabilities(for: .groq, model: "meta-llama/llama-4-scout-17b-16e-instruct").supportsVision)
        #expect(ProviderCatalog.capabilities(for: .groq, model: "x").supportsToolChoiceRequired == false)
        #expect(ProviderCatalog.capabilities(for: .gemini, model: "gemini-3.8-flash").allowsAdditionalProperties == false)
        #expect(ProviderCatalog.capabilities(for: .openAI, model: "gpt-5-mini").supportsReasoningEffort)
        #expect(ProviderCatalog.capabilities(for: .openAI, model: "gpt-4o").supportsReasoningEffort == false)
        #expect(ProviderCatalog.capabilities(for: .nvidia, model: "x").slicesPrompt)
        #expect(ProviderCatalog.capabilities(for: .anthropic, model: "claude-haiku-5-5").slicesPrompt == false)
    }

    @Test("every preset has an address that passes the https rule")
    func presetsAreSane() {
        for p in ProviderCatalog.presets where p.id != .custom {
            #expect(ProviderCatalog.validate(baseURL: p.baseURL) != .invalid && ProviderCatalog.validate(baseURL: p.baseURL) != .insecure)
        }
        #expect(Set(ProviderCatalog.presets.map(\.id)) == Set(ProviderID.allCases))
    }
}

// MARK: - secrets

@Suite("Secrets: every key shape is masked")
struct SecretsTests {
    @Test("keys of all services, a bearer header and a JWT")
    func keys() {
        let samples = [
            "gsk_abcdefghijklmnopqrstuvwxyz0123",
            "nvapi-abcdefghijklmnopqrstuvwxyz-_01",
            "xai-abcdefghijklmnopqrstuvwxyz0123",
            "AIzaSyABCDEFGHIJKLMNOPQRSTUVWXYZ0123456",
            "sk-proj-abcdefghijklmnopqrstuvwxyz",
            "sk-ant-api03-abcdefghijklmnop",
            "Bearer abcdefghijklmnop12345",
            "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.dBjftJeZ4CVPmB92K27uhbUJU1p1r",
        ]
        for s in samples {
            let out = Secrets.redact("ошибка 401 для \(s) на сервере")
            #expect(!out.contains(String(s.dropFirst(8))), "leaked: \(s)")
            #expect(out.contains("«ключ»"))
        }
    }

    @Test("a card number is masked only when its checksum is right")
    func cards() {
        #expect(Secrets.redact("карта 4111 1111 1111 1111 списана") == "карта «карта» списана")
        #expect(Secrets.redact("4111-1111-1111-1111").contains("«карта»"))
        // an order number of the same length is not a card
        #expect(Secrets.redact("заказ 1234567890123") == "заказ 1234567890123")
        #expect(Secrets.luhnValid("4111111111111111"))
        #expect(!Secrets.luhnValid("4111111111111112"))
    }

    @Test("one-time codes lose their digits, the word stays")
    func codes() {
        #expect(Secrets.redact("код: 482913") == "код: «код»")
        #expect(Secrets.redact("Your OTP 123456 expires") == "Your OTP «код» expires")
        #expect(Secrets.redact("в 2024 году") == "в 2024 году")
    }

    @Test("a stored secret is removed even in an unknown shape")
    func knownSecret() {
        #expect(!Secrets.redact("token=topsecret-value-123", secrets: ["topsecret-value-123"]).contains("topsecret"))
    }
}

// MARK: - wire format and decoder

private func tool(_ name: String, schema: JSONValue) -> ToolSpec { ToolSpec(name: name, description: "d", schema: schema) }
private let nestedSchema: JSONValue = .object([
    "type": .string("object"),
    "properties": .object(["args": .object(["type": .string("object"), "additionalProperties": .object(["type": .string("string")])])]),
    "additionalProperties": .bool(false),
])
private func request(speed: ModelSpeed = .fast, image: Bool = false) -> ModelRequest {
    var blocks: [ModelBlock] = [.text("привет")]
    if image { blocks.append(.image(mediaType: "image/jpeg", base64: "AAAA")) }
    return ModelRequest(system: "S", tools: [tool("t", schema: nestedSchema)], messages: [ModelMessage(role: .user, blocks: blocks)], speed: speed)
}
private func field(_ v: JSONValue, _ k: String) -> JSONValue? { v.object?[k] }

@Suite("OpenAI wire format")
struct OpenAIWireTests {
    @Test func scopedReasoningBudget() {
        let name = "gpt-oss-120b"
        let provider = OpenAICompatibleProvider(apiKey: nil, model: name, baseURL: "https://api.cerebras.ai/v1", providerID: .custom)
        let caps = provider.capabilities
        #expect(!caps.supportsVision && caps.slicesPrompt && caps.stripsReasoningTags)
        let req = request()
        let body = OpenAIWire.body(req, model: name, capabilities: caps)
        #expect(field(body, "reasoning_effort") == .string("low"))
        #expect(field(body, "max_completion_tokens") == .number(Double(req.maxTokens)))
        let custom = OpenAICompatibleProvider(apiKey: nil, model: name, baseURL: "https://example.org/v1", providerID: .custom)
        #expect(!custom.capabilities.supportsCompletionBudget)
        #expect(field(OpenAIWire.body(req, model: name, capabilities: custom.capabilities), "max_completion_tokens") == nil)
    }

    @Test("tool_choice follows the host: required only where it is accepted, and never after a refusal")
    func toolChoice() {
        #expect(field(OpenAIWire.body(request(), model: "m"), "tool_choice") == .string("required"))
        #expect(field(OpenAIWire.body(request(speed: .accurate), model: "m"), "tool_choice") == .string("auto"))
        var groq = ProviderCatalog.capabilities(for: .groq, model: "x")
        #expect(field(OpenAIWire.body(request(), model: "x", capabilities: groq), "tool_choice") == .string("auto"))
        groq.supportsToolChoiceRequired = true
        #expect(field(OpenAIWire.body(request(), model: "x", capabilities: groq, forceAuto: true), "tool_choice") == .string("auto"))
    }

    @Test("a text-only model gets no picture; a seeing one does")
    func vision() throws {
        let blind = ProviderCatalog.capabilities(for: .groq, model: "openai/gpt-oss-20b")
        let sees = ProviderCatalog.capabilities(for: .openAI, model: "gpt-5-mini")
        let a = String(decoding: try JSONEncoder().encode(OpenAIWire.body(request(image: true), model: "m", capabilities: blind)), as: UTF8.self)
        let b = String(decoding: try JSONEncoder().encode(OpenAIWire.body(request(image: true), model: "m", capabilities: sees)), as: UTF8.self)
        #expect(!a.contains("image_url") && b.contains("image_url"))
    }

    @Test("Gemini gets schemas without additionalProperties, everyone else keeps them")
    func schemas() throws {
        let gemini = ProviderCatalog.capabilities(for: .gemini, model: "gemini-3.8-flash")
        let a = String(decoding: try JSONEncoder().encode(OpenAIWire.body(request(), model: "m", capabilities: gemini)), as: UTF8.self)
        let b = String(decoding: try JSONEncoder().encode(OpenAIWire.body(request(), model: "m")), as: UTF8.self)
        #expect(!a.contains("additionalProperties") && b.contains("additionalProperties"))
    }

    @Test("reasoning effort and usage options only where they are understood")
    func options() {
        let o = OpenAIWire.body(request(), model: "gpt-5-mini", capabilities: ProviderCatalog.capabilities(for: .openAI, model: "gpt-5-mini"))
        #expect(field(o, "reasoning_effort") == .string("low") && field(o, "stream_options") != nil)
        let local = OpenAIWire.body(request(), model: "llama3.2", capabilities: ProviderCatalog.capabilities(for: .local, model: "llama3.2"))
        #expect(field(local, "reasoning_effort") == nil && field(local, "stream_options") == nil)
    }

    @Test("only a 400 about tools is retried with auto")
    func rejection() {
        #expect(OpenAIWire.isToolChoiceRejection(status: 400, body: #"{"error":{"message":"tool_choice required is not supported"}}"#))
        #expect(OpenAIWire.isToolChoiceRejection(status: 400, body: #"{"error":{"code":"tool_use_failed"}}"#))
        #expect(!OpenAIWire.isToolChoiceRejection(status: 401, body: "tool_choice"))
        #expect(!OpenAIWire.isToolChoiceRejection(status: 400, body: #"{"error":{"message":"model not found"}}"#))
    }
}

@Suite("OpenAI stream decoder")
struct OpenAIDecoderTests {
    private func calls(_ events: [ModelEvent]) -> [ToolCall] { events.compactMap { if case .toolCall(let c) = $0 { return c } else { return nil } } }

    @Test("a tool without parameters arrives as «null», «» or «{}»: all are an empty call, none vanishes")
    func emptyArguments() throws {
        for args in ["null", "", "{}", "  "] {
            let d = OpenAIStreamDecoder()
            let quoted = String(decoding: try JSONEncoder().encode(args), as: UTF8.self)
            var out = try d.feed(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"window_snapshot","arguments":"#.appending(quoted).appending("}}]}}]}"))
            out += try d.feed(#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#)
            out += try d.feed("[DONE]")
            let c = calls(out)
            #expect(c.count == 1 && c[0].name == "window_snapshot" && c[0].input == .object([:]), "args=\(args)")
        }
    }

    @Test("a cut-off or non-object argument list is an error, not a silent drop")
    func brokenArguments() throws {
        for args in [#"{\"app\":\"No"#, #"[1,2]"#, #"\"text\""#] {
            let d = OpenAIStreamDecoder()
            _ = try d.feed(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"c1","function":{"name":"open_app","arguments":""#.appending(args.replacingOccurrences(of: "\"", with: "\\\"").replacingOccurrences(of: "\\\\\"", with: "\\\"")).appending(#""}}]}}]}"#))
            #expect(throws: ModelError.self) { _ = try d.feed("[DONE]") }
        }
    }

    @Test("reasoning tags are cut when the host needs it, wherever the chunks break")
    func thinkTags() throws {
        let d = OpenAIStreamDecoder(stripsReasoningTags: true)
        var text = ""
        for chunk in ["<thi", "nk>надо открыть", " заметки</th", "ink>\nГотово", ", открываю"] {
            let payload = #"{"choices":[{"delta":{"content":"#.appending(String(decoding: try JSONEncoder().encode(chunk), as: UTF8.self)).appending("}}]}")
            for e in try d.feed(payload) { if case .textDelta(let t) = e { text += t } }
        }
        for e in try d.feed("[DONE]") { if case .textDelta(let t) = e { text += t } }
        #expect(text == "Готово, открываю")
        var f = ThinkTagFilter()
        #expect(f.feed("a < b и c > d") + f.finish() == "a < b и c > d")
    }

    @Test("a host that sends no call id still gives every call its own: turns of one task never share one")
    func uniqueFallbackIds() throws {
        var ids = Set<String>()
        for _ in 0..<3 {
            let d = OpenAIStreamDecoder()
            var out = try d.feed(#"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"name":"reply","arguments":"{\"text\":\"x\"}"}}]}}]}"#)
            out += try d.feed(#"{"choices":[{"delta":{},"finish_reason":"tool_calls"}]}"#)
            for case .toolCall(let c) in out { ids.insert(c.id) }
        }
        #expect(ids.count == 3)
    }

    @Test("cached prompt tokens are read from the usage block")
    func usage() throws {
        let d = OpenAIStreamDecoder()
        _ = try d.feed(#"{"choices":[],"usage":{"prompt_tokens":900,"completion_tokens":12,"prompt_tokens_details":{"cached_tokens":800}}}"#)
        let out = try d.feed("[DONE]")
        guard case .finished(_, let u)? = out.last else { Issue.record("no finish"); return }
        #expect(u.inputTokens == 900 && u.outputTokens == 12 && u.cacheReadTokens == 800)
    }
}

// MARK: - fallback between two services

private struct FakeProvider: ModelProvider {
    var name: String
    var modelID = "m"
    var sees: Bool
    var turns: StubProvider
    var capabilities: ProviderCapabilities { var c = ProviderCapabilities(); c.supportsVision = sees; return c }
    func stream(_ r: ModelRequest) -> AsyncThrowingStream<ModelEvent, Error> { turns.stream(r) }
    func warmUp(system: String, tools: [ToolSpec], speed: ModelSpeed) async {}
}

private func texts(_ s: AsyncThrowingStream<ModelEvent, Error>) async throws -> String {
    var out = ""
    for try await e in s { if case .textDelta(let t) = e { out += t } }
    return out
}

@Suite("Two services as one")
struct FallbackTests {
    @Test("a limit on the first service is answered by the second, with no error for the person")
    func limit() async throws {
        let a = FakeProvider(name: "A", sees: true, turns: StubProvider(turns: [.init(events: [], failure: .http(status: 429, message: "rate"))]))
        let b = FakeProvider(name: "B", sees: true, turns: StubProvider(turns: [.init(events: [.textDelta("из B"), .finished(.endTurn, ModelUsage())])]))
        let f = FallbackProvider(primary: a, secondary: b)
        #expect(try await texts(f.stream(request())) == "из B")
    }

    @Test("once the first service has begun to answer, its failure is not hidden")
    func midStream() async {
        let a = FakeProvider(name: "A", sees: true, turns: StubProvider(turns: [.init(events: [.textDelta("полу")], failure: .transport("обрыв"))]))
        let b = FakeProvider(name: "B", sees: true, turns: StubProvider(turns: [.init(events: [.textDelta("B"), .finished(.endTurn, ModelUsage())])]))
        let f = FallbackProvider(primary: a, secondary: b)
        await #expect(throws: ModelError.self) { _ = try await texts(f.stream(request())) }
    }

    @Test("a screenshot goes straight to the service that can see")
    func picture() async throws {
        let blind = FakeProvider(name: "Blind", sees: false, turns: StubProvider(turns: [.init(events: [.textDelta("слепой"), .finished(.endTurn, ModelUsage())])]))
        let eyes = FakeProvider(name: "Eyes", sees: true, turns: StubProvider(turns: [.init(events: [.textDelta("зрячий"), .finished(.endTurn, ModelUsage())])]))
        let f = FallbackProvider(primary: blind, secondary: eyes)
        #expect(try await texts(f.stream(request(image: true))) == "зрячий")
        #expect(try await texts(f.stream(request())) == "слепой")
    }

    @Test("the pair sees if either service does, so the screenshot tool stays offered")
    func pairVision() {
        let blind = FakeProvider(name: "Blind", sees: false, turns: StubProvider(turns: []))
        let eyes = FakeProvider(name: "Eyes", sees: true, turns: StubProvider(turns: []))
        #expect(FallbackProvider(primary: blind, secondary: eyes).capabilities.supportsVision)
        #expect(FallbackProvider(primary: eyes, secondary: blind).capabilities.supportsVision)
        #expect(!FallbackProvider(primary: blind, secondary: blind).capabilities.supportsVision)
    }

    @Test("a screenshot is never handed to a service that cannot see, even after the one that can has failed")
    func pictureNeverGoesBlind() async {
        let blind = FakeProvider(name: "Blind", sees: false, turns: StubProvider(turns: [.init(events: [.textDelta("слепой"), .finished(.endTurn, ModelUsage())])]))
        let eyes = FakeProvider(name: "Eyes", sees: true, turns: StubProvider(turns: [.init(events: [], failure: .http(status: 503, message: "down"))]))
        let f = FallbackProvider(primary: blind, secondary: eyes)
        do { _ = try await texts(f.stream(request(image: true))); Issue.record("the blind service answered about a picture") }
        catch let e as ModelError { #expect(e == .http(status: 503, message: "down")) }
        catch { Issue.record("wrong error") }
    }

    @Test("both services down: the second one's error reaches the person")
    func bothDown() async {
        let a = FakeProvider(name: "A", sees: true, turns: StubProvider(turns: [.init(events: [], failure: .http(status: 500, message: "a"))]))
        let b = FakeProvider(name: "B", sees: true, turns: StubProvider(turns: [.init(events: [], failure: .http(status: 503, message: "b"))]))
        let f = FallbackProvider(primary: a, secondary: b)
        do { _ = try await texts(f.stream(request())); Issue.record("no error") }
        catch let e as ModelError { #expect(e == .http(status: 503, message: "b")) }
        catch { Issue.record("wrong error") }
    }
}
