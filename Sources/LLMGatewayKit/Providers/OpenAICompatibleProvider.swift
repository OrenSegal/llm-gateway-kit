import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Calls an OpenAI-style Chat Completions endpoint (`POST {baseURL}/chat/completions`).
/// The same shape is served by OpenAI, OpenRouter, and local servers such as
/// Ollama, LM Studio and vLLM, so one adapter covers all of them.
///
/// ```swift
/// let mini = OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: key)
/// let local = OpenAICompatibleProvider(model: "llama3.2", baseURL: URL(string: "http://localhost:11434/v1/")!)
/// ```
public struct OpenAICompatibleProvider: StreamingLLMProvider {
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
    ///   - apiKey: Sent as `Authorization: Bearer`. `nil` for local servers or a proxy that adds it.
    ///   - identifier: Name in breakers, logs and cache scopes. Defaults to `openai:<model>`.
    ///   - baseURL: The API root that holds `chat/completions`.
    ///   - pricing: Price table. A model it does not list gets the table's
    ///     fallback price; pass a table with your model, or a zero price for a local model.
    public init(
        model: String,
        apiKey: String? = nil,
        identifier: String? = nil,
        baseURL: URL = URL(string: "https://api.openai.com/v1/")!,
        pricing: PricingTable = .builtin,
        defaultMaxOutputTokens: Int = 1_024,
        extraHeaders: [String: String] = [:],
        timeout: TimeInterval = 60,
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.model = model
        self.apiKey = apiKey
        self.identifier = identifier ?? "openai:\(model)"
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
        let body: Completion
        do {
            body = try JSONDecoder().decode(Completion.self, from: data)
        } catch {
            throw ProviderError.invalidResponse("\(identifier): \(error)")
        }
        guard let choice = body.choices.first else { throw ProviderError.invalidResponse("\(identifier): no choices") }
        if choice.finish_reason == "content_filter" || choice.message?.refusal != nil {
            throw ProviderError.refused(provider: identifier, reason: choice.message?.refusal ?? "content_filter")
        }
        return LLMResponse(text: choice.message?.content ?? "", usage: body.usage?.llmUsage ?? LLMUsage(inputTokens: 0, outputTokens: 0), modelID: body.model ?? model)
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
                    var usage = LLMUsage(inputTokens: 0, outputTokens: 0)
                    var modelID = model
                    for try await line in lines {
                        guard let payload = SSE.payload(line), payload != "[DONE]" else { continue }
                        let chunk = try JSONDecoder().decode(Completion.self, from: Data(payload.utf8))
                        modelID = chunk.model ?? modelID
                        if let more = chunk.usage { usage = more.llmUsage }
                        if let choice = chunk.choices.first {
                            if choice.finish_reason == "content_filter" {
                                throw ProviderError.refused(provider: identifier, reason: "content_filter")
                            }
                            if let piece = choice.delta?.content, !piece.isEmpty {
                                text += piece
                                continuation.yield(.text(piece))
                            }
                        }
                    }
                    continuation.yield(.finished(LLMResponse(text: text, usage: usage, modelID: modelID)))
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
        var messages: [[String: Any]] = []
        if let system = request.system { messages.append(["role": "system", "content": system]) }
        if let image = request.image {
            messages.append(["role": "user", "content": [
                ["type": "text", "text": request.prompt],
                ["type": "image_url", "image_url": ["url": "data:\(request.imageMediaType);base64,\(image.base64EncodedString())"]],
            ]])
        } else {
            messages.append(["role": "user", "content": request.prompt])
        }
        var body: [String: Any] = [
            "model": model,
            "messages": messages,
            "max_completion_tokens": request.maxOutputTokens ?? defaultMaxOutputTokens,
        ]
        if stream {
            body["stream"] = true
            body["stream_options"] = ["include_usage": true]
        }
        var urlRequest = URLRequest(url: baseURL.appendingPathComponent("chat/completions"), timeoutInterval: timeout)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "content-type")
        if let apiKey { urlRequest.setValue("Bearer \(apiKey)", forHTTPHeaderField: "authorization") }
        for (name, value) in extraHeaders { urlRequest.setValue(value, forHTTPHeaderField: name) }
        if apiKey == nil, extraHeaders.isEmpty, baseURL.host == "api.openai.com" {
            throw ProviderError.missingAPIKey(provider: identifier)
        }
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return urlRequest
    }

    private func httpError(_ http: HTTPURLResponse, body: Data) -> ProviderError {
        let decoded = try? JSONDecoder().decode(ErrorEnvelope.self, from: body)
        let fallback = String(decoding: body.prefix(300), as: UTF8.self)
        return .http(
            provider: identifier, status: http.statusCode, type: decoded?.error.type ?? decoded?.error.code,
            message: decoded?.error.message ?? fallback, retryAfter: http.retryAfterSeconds()
        )
    }

    private struct Completion: Decodable {
        struct Message: Decodable { let content: String?; let refusal: String? }
        struct Choice: Decodable { let message: Message?; let delta: Message?; let finish_reason: String? }
        let model: String?
        let choices: [Choice]
        let usage: Usage?
    }

    private struct Usage: Decodable {
        struct PromptDetails: Decodable { let cached_tokens: Int? }
        struct CompletionDetails: Decodable { let reasoning_tokens: Int? }
        let prompt_tokens: Int?
        let completion_tokens: Int?
        let prompt_tokens_details: PromptDetails?
        let completion_tokens_details: CompletionDetails?

        /// OpenAI counts cached tokens inside `prompt_tokens` and reasoning inside
        /// `completion_tokens`; `LLMUsage` keeps each part separate.
        var llmUsage: LLMUsage {
            let cached = prompt_tokens_details?.cached_tokens ?? 0
            let reasoning = completion_tokens_details?.reasoning_tokens ?? 0
            return LLMUsage(
                inputTokens: max(0, (prompt_tokens ?? 0) - cached),
                outputTokens: max(0, (completion_tokens ?? 0) - reasoning),
                reasoningTokens: reasoning,
                cacheReadTokens: cached
            )
        }
    }

    private struct ErrorEnvelope: Decodable {
        struct Body: Decodable { let type: String?; let code: String?; let message: String? }
        let error: Body
    }
}
