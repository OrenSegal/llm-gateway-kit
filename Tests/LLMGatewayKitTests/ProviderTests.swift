import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
import Testing
@testable import LLMGatewayKit

/// Fixtures follow the documented response shapes of each API. They are
/// written by hand, not captured from a live call: no test uses a real key.
enum Fixture {
    static let anthropicMessage = """
    {"id":"msg_01","type":"message","role":"assistant","model":"claude-haiku-5-5",
     "content":[{"type":"thinking","thinking":""},{"type":"text","text":"Paris"},{"type":"text","text":"."}],
     "stop_reason":"end_turn","stop_details":null,
     "usage":{"input_tokens":12,"output_tokens":6,"cache_read_input_tokens":100,"cache_creation_input_tokens":20}}
    """
    static let anthropicRefusal = """
    {"id":"msg_02","type":"message","role":"assistant","model":"claude-haiku-5-5","content":[],
     "stop_reason":"refusal","stop_details":{"type":"refusal","category":"cyber","explanation":"x"},
     "usage":{"input_tokens":12,"output_tokens":0}}
    """
    static let anthropicOverloaded = """
    {"type":"error","error":{"type":"overloaded_error","message":"Overloaded"}}
    """
    static let anthropicStream = """
    event: message_start
    data: {"type":"message_start","message":{"id":"msg_03","type":"message","model":"claude-haiku-5-5","content":[],"usage":{"input_tokens":9,"output_tokens":1}}}

    event: content_block_start
    data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"Hel"}}

    event: content_block_delta
    data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"lo"}}

    event: content_block_stop
    data: {"type":"content_block_stop","index":0}

    event: message_delta
    data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":12}}

    event: message_stop
    data: {"type":"message_stop"}

    """
    static let openAICompletion = """
    {"id":"chatcmpl-1","object":"chat.completion","model":"gpt-5.4-mini-2026-03-01",
     "choices":[{"index":0,"message":{"role":"assistant","content":"Paris.","refusal":null},"finish_reason":"stop"}],
     "usage":{"prompt_tokens":50,"completion_tokens":30,"prompt_tokens_details":{"cached_tokens":20},"completion_tokens_details":{"reasoning_tokens":10}}}
    """
    static let openAIStream = """
    data: {"id":"c","object":"chat.completion.chunk","model":"gpt-5.4-mini","choices":[{"index":0,"delta":{"role":"assistant","content":""}}]}

    data: {"id":"c","object":"chat.completion.chunk","model":"gpt-5.4-mini","choices":[{"index":0,"delta":{"content":"Hi"}}]}

    data: {"id":"c","object":"chat.completion.chunk","model":"gpt-5.4-mini","choices":[{"index":0,"delta":{"content":" there"},"finish_reason":"stop"}]}

    data: {"id":"c","object":"chat.completion.chunk","model":"gpt-5.4-mini","choices":[],"usage":{"prompt_tokens":7,"completion_tokens":2}}

    data: [DONE]

    """
    static let openAIRateLimited = """
    {"error":{"message":"Rate limit reached","type":"requests","code":"rate_limit_exceeded"}}
    """
}

/// Replies with scripted responses in order and records each request.
final class ScriptedTransport: HTTPTransport, @unchecked Sendable {
    struct Reply { var status: Int; var body: String; var headers: [String: String] = [:]; var error: Error? = nil }
    private let lock = NSLock()
    private var replies: [Reply]
    private(set) var requests: [URLRequest] = []

    init(_ replies: [Reply]) { self.replies = replies }

    private func next(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
        lock.lock(); defer { lock.unlock() }
        requests.append(request)
        let reply = replies.isEmpty ? Reply(status: 500, body: "no more replies") : replies.removeFirst()
        if let error = reply.error { throw error }
        let http = HTTPURLResponse(url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        return (Data(reply.body.utf8), http)
    }

    var requestCount: Int { lock.lock(); defer { lock.unlock() }; return requests.count }

    func body(_ index: Int) -> [String: Any] {
        lock.lock(); defer { lock.unlock() }
        return (try? JSONSerialization.jsonObject(with: requests[index].httpBody ?? Data())) as? [String: Any] ?? [:]
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) { try next(request) }

    func lines(for request: URLRequest) async throws -> (HTTPURLResponse, AsyncThrowingStream<String, Error>) {
        let (data, http) = try next(request)
        return (http, URLSessionTransport.replay(data))
    }
}

/// Records sleeps instead of waiting.
final class RecordingClock: GatewayClock, @unchecked Sendable {
    private let lock = NSLock()
    private var _sleeps: [TimeInterval] = []
    var sleeps: [TimeInterval] { lock.lock(); defer { lock.unlock() }; return _sleeps }
    func now() -> Date { Date() }
    func sleep(seconds: TimeInterval) async throws {
        lock.lock(); _sleeps.append(seconds); lock.unlock()
        try Task.checkCancellation()
    }
}

@Suite("Anthropic provider")
struct AnthropicProviderTests {
    @Test("sends the documented request shape and maps text, usage and cost")
    func roundTrip() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.anthropicMessage)])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", apiKey: "test-key", transport: transport)
        let response = try await provider.send(LLMRequest(prompt: "Capital of France?", maxOutputTokens: 64, system: "Be brief."))

        #expect(response.text == "Paris.")
        #expect(response.modelID == "claude-haiku-5-5")
        #expect(response.usage == LLMUsage(inputTokens: 12, outputTokens: 6, cacheReadTokens: 100, cacheWriteTokens: 20))

        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "test-key")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") == "2026-10-21")
        let body = transport.body(0)
        #expect(body["model"] as? String == "claude-haiku-5-5")
        #expect(body["max_tokens"] as? Int == 64)
        #expect(body["system"] as? String == "Be brief.")
        #expect(body["temperature"] == nil, "API version 2026-10-21 rejects sampling parameters")

        // Haiku 5.5: $0.10 in, $0.50 out, cache read 0.1x input, 5m write 1.25x input, per 1M.
        let inputPart: Double = 12 * 0.10 + 6 * 0.50
        let cachePart: Double = 100 * 0.01 + 20 * 0.125
        let perMillion = inputPart + cachePart
        #expect(abs(provider.cost(of: response.usage) - perMillion / 1_000_000) < 1e-12)
    }

    @Test("an image is sent as a base64 block before the text")
    func imageBlock() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.anthropicMessage)])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", apiKey: "k", transport: transport)
        _ = try await provider.send(LLMRequest(prompt: "What is this?", image: Data([1, 2, 3]), imageMediaType: "image/png"))
        let messages = try #require(transport.body(0)["messages"] as? [[String: Any]])
        let content = try #require(messages.first?["content"] as? [[String: Any]])
        #expect(content.first?["type"] as? String == "image")
        let source = try #require(content.first?["source"] as? [String: Any])
        #expect(source["media_type"] as? String == "image/png")
        #expect(source["data"] as? String == Data([1, 2, 3]).base64EncodedString())
        #expect(content.last?["type"] as? String == "text")
    }

    @Test("a refusal throws refused with its category, and is not retryable")
    func refusal() async {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.anthropicRefusal)])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", apiKey: "k", transport: transport)
        await #expect(throws: ProviderError.refused(provider: "anthropic:claude-haiku-5-5", reason: "cyber")) {
            _ = try await provider.send(LLMRequest(prompt: "x"))
        }
        #expect(!ProviderError.refused(provider: "p", reason: "cyber").isRetryable)
    }

    @Test("a 529 maps to a retryable error with the vendor's type and the Retry-After wait")
    func overloaded() async {
        let transport = ScriptedTransport([.init(status: 529, body: Fixture.anthropicOverloaded, headers: ["retry-after": "3"])])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", apiKey: "k", transport: transport)
        do {
            _ = try await provider.send(LLMRequest(prompt: "x"))
            Issue.record("expected an error")
        } catch let error as ProviderError {
            #expect(error == .http(provider: "anthropic:claude-haiku-5-5", status: 529, type: "overloaded_error", message: "Overloaded", retryAfter: 3))
            #expect(error.isRetryable)
            #expect(error.localizedDescription.contains("overloaded"))
        } catch {
            Issue.record("unexpected \(error)")
        }
    }

    @Test("no key against the vendor host fails before any request, with advice")
    func missingKey() async {
        let transport = ScriptedTransport([])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", transport: transport)
        await #expect(throws: ProviderError.missingAPIKey(provider: "anthropic:claude-haiku-5-5")) {
            _ = try await provider.send(LLMRequest(prompt: "x"))
        }
        #expect(transport.requestCount == 0)
    }

    @Test("a proxy base URL needs no key and gets the request")
    func proxyNoKey() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.anthropicMessage)])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", baseURL: URL(string: "https://llm.example.com/anthropic/")!, transport: transport)
        _ = try await provider.send(LLMRequest(prompt: "x"))
        #expect(transport.requests.first?.url?.absoluteString == "https://llm.example.com/anthropic/v1/messages")
        #expect(transport.requests.first?.value(forHTTPHeaderField: "x-api-key") == nil)
    }

    @Test("streaming yields text deltas in order, then the full response with usage")
    func streaming() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.anthropicStream)])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", apiKey: "k", transport: transport)
        var events: [LLMStreamEvent] = []
        for try await event in provider.stream(LLMRequest(prompt: "hi")) { events.append(event) }
        #expect(events == [
            .text("Hel"), .text("lo"),
            .finished(LLMResponse(text: "Hello", usage: LLMUsage(inputTokens: 9, outputTokens: 12), modelID: "claude-haiku-5-5")),
        ])
        #expect(transport.body(0)["stream"] as? Bool == true)
    }
}

@Suite("OpenAI-compatible provider")
struct OpenAICompatibleProviderTests {
    @Test("maps cached and reasoning tokens out of OpenAI's inclusive counts")
    func roundTrip() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.openAICompletion)])
        let provider = OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: "sk-test", transport: transport)
        let response = try await provider.send(LLMRequest(prompt: "Capital?", system: "Be brief."))
        #expect(response.text == "Paris.")
        #expect(response.modelID == "gpt-5.4-mini-2026-03-01")
        #expect(response.usage == LLMUsage(inputTokens: 30, outputTokens: 20, reasoningTokens: 10, cacheReadTokens: 20))
        let request = try #require(transport.requests.first)
        #expect(request.url?.absoluteString == "https://api.openai.com/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "authorization") == "Bearer sk-test")
        let messages = try #require(transport.body(0)["messages"] as? [[String: Any]])
        #expect(messages.first?["role"] as? String == "system")
    }

    @Test("a local server (Ollama) needs no key")
    func localServer() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.openAICompletion)])
        let provider = OpenAICompatibleProvider(model: "llama3.2", baseURL: URL(string: "http://localhost:11434/v1/")!, transport: transport)
        _ = try await provider.send(LLMRequest(prompt: "x"))
        #expect(transport.requests.first?.url?.absoluteString == "http://localhost:11434/v1/chat/completions")
    }

    @Test("streaming yields deltas and takes usage from the final chunk")
    func streaming() async throws {
        let transport = ScriptedTransport([.init(status: 200, body: Fixture.openAIStream)])
        let provider = OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: "k", transport: transport)
        var events: [LLMStreamEvent] = []
        for try await event in provider.stream(LLMRequest(prompt: "hi")) { events.append(event) }
        #expect(events == [
            .text("Hi"), .text(" there"),
            .finished(LLMResponse(text: "Hi there", usage: LLMUsage(inputTokens: 7, outputTokens: 2), modelID: "gpt-5.4-mini")),
        ])
        let options = transport.body(0)["stream_options"] as? [String: Any]
        #expect(options?["include_usage"] as? Bool == true)
    }

    @Test("a 429 carries retry-after-ms as seconds")
    func rateLimited() async {
        let transport = ScriptedTransport([.init(status: 429, body: Fixture.openAIRateLimited, headers: ["retry-after-ms": "1500"])])
        let provider = OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: "k", transport: transport)
        await #expect(throws: ProviderError.http(provider: "openai:gpt-5.4-mini", status: 429, type: "requests", message: "Rate limit reached", retryAfter: 1.5)) {
            _ = try await provider.send(LLMRequest(prompt: "x"))
        }
    }
}

@Suite("Retries")
struct RetryTests {
    @Test("retries a 529 and a dropped connection, then succeeds; waits use full jitter")
    func retriesThenSucceeds() async throws {
        let transport = ScriptedTransport([
            .init(status: 529, body: Fixture.anthropicOverloaded),
            .init(status: 0, body: "", error: URLError(.networkConnectionLost)),
            .init(status: 200, body: Fixture.anthropicMessage),
        ])
        let clock = RecordingClock()
        let policy = RetryPolicy(maxAttempts: 3, baseDelay: 1, maxDelay: 10, random: { 0.5 })
        let provider = AnthropicProvider(model: "claude-haiku-5-5", apiKey: "k", transport: transport).retrying(policy, clock: clock)
        let response = try await provider.send(LLMRequest(prompt: "x"))
        #expect(response.text == "Paris.")
        #expect(transport.requestCount == 3)
        // Attempt 0 ceiling 1 s, attempt 1 ceiling 2 s, each times the 0.5 draw.
        #expect(clock.sleeps == [0.5, 1.0])
    }

    @Test("honors Retry-After, and gives up at once when it is longer than maxRetryAfter")
    func retryAfter() async throws {
        let short = ScriptedTransport([
            .init(status: 429, body: Fixture.openAIRateLimited, headers: ["retry-after": "2"]),
            .init(status: 200, body: Fixture.openAICompletion),
        ])
        let clock = RecordingClock()
        let policy = RetryPolicy(maxAttempts: 3, maxRetryAfter: 5)
        _ = try await OpenAICompatibleProvider(model: "m", apiKey: "k", transport: short).retrying(policy, clock: clock).send(LLMRequest(prompt: "x"))
        #expect(clock.sleeps == [2])

        let long = ScriptedTransport([.init(status: 429, body: Fixture.openAIRateLimited, headers: ["retry-after": "60"])])
        await #expect(throws: ProviderError.self) {
            _ = try await OpenAICompatibleProvider(model: "m", apiKey: "k", transport: long).retrying(policy, clock: clock).send(LLMRequest(prompt: "x"))
        }
        #expect(long.requestCount == 1, "a long Retry-After should hand off to the next tier, not wait")
    }

    @Test("does not retry a 400 or a refusal")
    func noRetryOnClientError() async {
        let transport = ScriptedTransport([.init(status: 400, body: #"{"error":{"type":"invalid_request_error","message":"bad"}}"#)])
        let provider = AnthropicProvider(model: "claude-haiku-5-5", apiKey: "k", transport: transport).retrying(clock: RecordingClock())
        await #expect(throws: ProviderError.self) { _ = try await provider.send(LLMRequest(prompt: "x")) }
        #expect(transport.requestCount == 1)
    }

    @Test("an HTTP-date Retry-After is read as seconds from now")
    func httpDateRetryAfter() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let later = now.addingTimeInterval(7)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "GMT")
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        let http = HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 429, httpVersion: nil, headerFields: ["Retry-After": formatter.string(from: later)])!
        #expect(http.retryAfterSeconds(now: now) == 7)
    }
}

@Suite("Trace recording")
struct TraceRecordingTests {
    @Test("RecordingProvider writes status and latency, never prompt text, as replayable CSV")
    func recordsCSV() async throws {
        let recorder = TraceRecorder()
        let transport = ScriptedTransport([
            .init(status: 200, body: Fixture.anthropicMessage),
            .init(status: 529, body: Fixture.anthropicOverloaded, headers: ["retry-after": "4"]),
        ])
        let provider = RecordingProvider(AnthropicProvider(model: "claude-haiku-5-5", apiKey: "k", transport: transport), recorder: recorder)
        _ = try await provider.send(LLMRequest(prompt: "secret prompt"))
        _ = try? await provider.send(LLMRequest(prompt: "secret prompt"))
        let csv = await recorder.csv()
        #expect(!csv.contains("secret"))
        let lines = csv.split(separator: "\n")
        #expect(lines.first == Substring(TraceSample.csvHeader))
        let samples = lines.dropFirst().compactMap(TraceSample.init(csvLine:))
        #expect(samples.map(\.status) == [200, 529])
        #expect(samples.last?.retryAfterSeconds == 4)
    }
}
