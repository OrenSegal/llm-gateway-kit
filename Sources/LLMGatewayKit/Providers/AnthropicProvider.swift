import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Calls the Anthropic Messages API (`POST /v1/messages`) over `HTTPTransport`.
///
/// ```swift
/// let haiku = AnthropicProvider(model: "claude-haiku-5-5", apiKey: key)
/// ```
///
/// In an app, do not ship a vendor key: set `baseURL` to your own proxy that
/// adds the key, and leave `apiKey` nil. Prices come from `pricing`.
public struct AnthropicProvider: StreamingLLMProvider {
    public static let apiVersion = "2026-10-21"

    public let model: String
    public let identifier: String
    public let pricing: PricingTable
    public let defaultMaxOutputTokens: Int
    private let apiKey: String?
    private let baseURL: URL
    private let extraHeaders: [String: String]
    private let transport: any HTTPTransport
    private let timeout: TimeInterval

    /// - Parameters:
    ///   - model: A model id, for example `claude-haiku-5-5`.
    ///   - apiKey: Sent as `x-api-key`. `nil` when `baseURL` is a proxy that adds it.
    ///   - identifier: Name in breakers, logs and cache scopes. Defaults to `anthropic:<model>`.
    ///   - baseURL: The API root; the provider appends `v1/messages`.
    ///   - defaultMaxOutputTokens: `max_tokens` when the request sets none.
    ///   - timeout: The URL request timeout in seconds.
    public init(
        model: String,
        apiKey: String? = nil,
        identifier: String? = nil,
        baseURL: URL = URL(string: "https://api.anthropic.com/")!,
        pricing: PricingTable = .builtin,
        defaultMaxOutputTokens: Int = 1_024,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 60,
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.model = model
        self.apiKey = apiKey
        self.identifier = identifier ?? "anthropic:\(model)"
        self.baseURL = baseURL
        self.pricing = pricing
        self.defaultMaxOutputTokens = defaultMaxOutputTokens
        self.extraHeaders = extraHeaders
        self.timeout = timeout
        self.transport = transport
    }

    public func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double {
        pricing.cost(model: model, tokens: TokenCounts(input: inputTokens, output: outputTokens))
    }

    public func cost(of usage: LLMUsage) -> Double {
        pricing.cost(model: model, tokens: TokenCounts(usage))
    }

    public func send(_ request: LLMRequest) async throws -> LLMResponse {
        let urlRequest = try makeRequest(request, stream: false)
        let (data, http): (Data, HTTPURLResponse)
        do {
            (data, http) = try await transport.data(for: urlRequest)
        } catch {
            throw ProviderError.from(error, provider: identifier)
        }
        guard (200..<300).contains(http.statusCode) else { throw httpError(http, body: data) }
        let body: MessageResponse
        do {
            body = try JSONDecoder().decode(MessageResponse.self, from: data)
        } catch {
            throw ProviderError.invalidResponse("\(identifier): \(error)")
        }
        if body.stop_reason == "refusal" {
            throw ProviderError.refused(provider: identifier, reason: body.stop_details?.category ?? "refusal")
        }
        let text = body.content.filter { $0.type == "text" }.compactMap(\.text).joined()
        return LLMResponse(text: text, usage: body.usage.llmUsage, modelID: body.model ?? model)
    }

    public func stream(_ request: LLMRequest) -> AsyncThrowingStream<LLMStreamEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let urlRequest = try makeRequest(request, stream: true)
                    let (http, lines): (HTTPURLResponse, AsyncThrowingStream<String, Error>)
                    do {
                        (http, lines) = try await transport.lines(for: urlRequest)
                    } catch {
                        throw ProviderError.from(error, provider: identifier)
                    }
                    guard (200..<300).contains(http.statusCode) else {
                        var body = ""
                        for try await line in lines { body += line + "\n" }
                        throw httpError(http, body: Data(body.utf8))
                    }
                    var text = ""
                    var usage = Usage()
                    var modelID = model
                    for try await line in lines {
                        guard let payload = SSE.payload(line) else { continue }
                        let event = try JSONDecoder().decode(StreamEvent.self, from: Data(payload.utf8))
                        switch event.type {
                        case "message_start":
                            if let message = event.message {
                                usage.merge(message.usage)
                                modelID = message.model ?? modelID
                            }
                        case "content_block_delta":
                            if event.delta?.type == "text_delta", let piece = event.delta?.text {
                                text += piece
                                continuation.yield(.text(piece))
                            }
                        case "message_delta":
                            if let more = event.usage { usage.merge(more) }
                            if event.delta?.stop_reason == "refusal" {
                                throw ProviderError.refused(provider: identifier, reason: "refusal")
                            }
                        case "error":
                            throw ProviderError.http(
                                provider: identifier, status: event.error?.type == "overloaded_error" ? 529 : 500,
                                type: event.error?.type, message: event.error?.message ?? "stream error", retryAfter: nil
                            )
                        default:
                            break
                        }
                    }
                    continuation.yield(.finished(LLMResponse(text: text, usage: usage.llmUsage, modelID: modelID)))
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    // MARK: - Wire format

    func makeRequest(_ request: LLMRequest, stream: Bool) throws -> URLRequest {
        var content: [[String: Any]] = []
        if let image = request.image {
            content.append([
                "type": "image",
                "source": ["type": "base64", "media_type": request.imageMediaType, "data": image.base64EncodedString()],
            ])
        }
        content.append(["type": "text", "text": request.prompt])
        var body: [String: Any] = [
            "model": model,
            "max_tokens": request.maxOutputTokens ?? defaultMaxOutputTokens,
            "messages": [["role": "user", "content": content]],
        ]
        if let system = request.system { body["system"] = system }
        if stream { body["stream"] = true }

        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("v1/messages"), timeoutInterval: timeout)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        urlRequest.setValue(Self.apiVersion, forHTTPHeaderField: "anthropic-version")
        if let apiKey { urlRequest.setValue(apiKey, forHTTPHeaderField: "x-api-key") }
        for (name, value) in extraHeaders { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if apiKey == nil, extraHeaders.isEmpty, baseURL.host == "api.anthropic.com" {
            throw ProviderError.missingAPIKey(provider: identifier)
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return urlRequest
    }

    private func httpError(_ http: HTTPURLResponse, body: Data) -> ProviderError {
        let decoded = try? JSONDecoder().decode(ErrorEnvelope.self, from: body)
        let fallback = String(decoding: body.prefix(300), as: UTF8.self)
        return .http(
            provider: identifier, status: http.statusCode, type: decoded?.error.type,
            message: decoded?.error.message ?? fallback, retryAfter: http.retryAfterSeconds()
        )
    }

    private struct MessageResponse: Decodable {
        struct Block: Decodable { let type: String; let text: String? }
        struct StopDetails: Decodable { let category: String? }
        let model: String?
        let content: [Block]
        let stop_reason: String?
        let stop_details: StopDetails?
        let usage: Usage
    }

    private struct Usage: Decodable {
        var input_tokens: Int?
        var output_tokens: Int?
        var cache_read_input_tokens: Int?
        var cache_creation_input_tokens: Int?

        init() {}

        mutating func merge(_ other: Usage) {
            input_tokens = other.input_tokens ?? input_tokens
            output_tokens = other.output_tokens ?? output_tokens
            cache_read_input_tokens = other.cache_read_input_tokens ?? cache_read_input_tokens
            cache_creation_input_tokens = other.cache_creation_input_tokens ?? cache_creation_input_tokens
        }

        /// Anthropic's `output_tokens` already includes thinking, so `reasoningTokens` stays 0.
        var llmUsage: LLMUsage {
            LLMUsage(
                inputTokens: input_tokens ?? 0, outputTokens: output_tokens ?? 0,
                cacheReadTokens: cache_read_input_tokens ?? 0, cacheWriteTokens: cache_creation_input_tokens ?? 0
            )
        }
    }

    private struct StreamEvent: Decodable {
        struct Message: Decodable { let model: String?; let usage: Usage }
        struct Delta: Decodable { let type: String?; let text: String?; let stop_reason: String? }
        struct APIError: Decodable { let type: String?; let message: String? }
        let type: String
        let message: Message?
        let delta: Delta?
        let usage: Usage?
        let error: APIError?
    }

    private struct ErrorEnvelope: Decodable {
        struct Body: Decodable { let type: String?; let message: String? }
        let error: Body
    }
}
