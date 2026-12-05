import Foundation
@_exported import LLMPricing

/// Token usage for a single LLM call. Providers report whatever they have.
/// A field left at zero is priced as zero, so a partial usage payload
/// under-counts the call's cost; fill in every field your vendor reports.
public struct LLMUsage: Sendable, Equatable {
    public let inputTokens: Int
    public let outputTokens: Int
    /// "Thinking"/reasoning tokens some providers bill at the output rate.
    /// Callers that don't have this concept can leave it at zero.
    public let reasoningTokens: Int
    /// Prompt tokens served from the vendor's prompt cache. Not part of `inputTokens`.
    public let cacheReadTokens: Int
    /// Prompt tokens written to the vendor's prompt cache. Not part of `inputTokens`.
    public let cacheWriteTokens: Int

    public init(inputTokens: Int, outputTokens: Int, reasoningTokens: Int = 0, cacheReadTokens: Int = 0, cacheWriteTokens: Int = 0) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.reasoningTokens = reasoningTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
    }

    public var billedOutputTokens: Int { outputTokens + reasoningTokens }
}

extension TokenCounts {
    /// `LLMUsage` counts reasoning on top of `outputTokens`; `TokenCounts`
    /// counts thinking inside `output`. So reasoning joins `output` here and is
    /// also noted in `thinking`. Cache writes are priced as 5-minute writes.
    public init(_ usage: LLMUsage) {
        self.init(
            input: usage.inputTokens,
            output: usage.billedOutputTokens,
            cacheRead: usage.cacheReadTokens,
            cacheWrite5m: usage.cacheWriteTokens,
            thinking: usage.reasoningTokens
        )
    }
}

/// A single LLM request. `image` is optional so the same request type covers
/// both text and vision calls — a provider that only does text can ignore it.
public struct LLMRequest: Sendable, Equatable {
    public let prompt: String
    public let image: Data?
    public let taskType: String
    public let maxOutputTokens: Int?
    /// Instructions sent as the system prompt by the built-in providers.
    public let system: String?
    /// MIME type of `image`, for providers that need it.
    public let imageMediaType: String

    /// - Parameter taskType: The feature this call serves. It separates cached
    ///   answers, keys per-feature budget caps, and groups cost in `CostAuditLogger`.
    public init(
        prompt: String,
        image: Data? = nil,
        taskType: String = "default",
        maxOutputTokens: Int? = nil,
        system: String? = nil,
        imageMediaType: String = "image/jpeg"
    ) {
        self.prompt = prompt
        self.image = image
        self.taskType = taskType
        self.maxOutputTokens = maxOutputTokens
        self.system = system
        self.imageMediaType = imageMediaType
    }
}

/// What a provider call returns. `confidence` is optional — providers that
/// don't emit a calibrated confidence signal (most text completion APIs)
/// leave it `nil`; providers that do (e.g. structured vision extraction with
/// per-item confidence) populate it so the tiered cascade can use it as a
/// quality-escalation signal.
public struct LLMResponse: Sendable, Equatable {
    public let text: String
    public let usage: LLMUsage
    public let confidence: Double?
    public let modelID: String

    public init(text: String, usage: LLMUsage, confidence: Double? = nil, modelID: String) {
        self.text = text
        self.usage = usage
        self.confidence = confidence
        self.modelID = modelID
    }
}

/// The seam you implement once per LLM vendor (OpenAI, Anthropic,
/// Gemini, a self-hosted model, whatever). LLMGatewayKit never talks to a
/// vendor API directly — it only ever calls through this protocol, so the
/// caching/circuit-breaker/budget layers are provider-agnostic.
public protocol LLMProvider: Sendable {
    /// Stable identifier used in telemetry and circuit-breaker bookkeeping.
    var identifier: String { get }

    /// Approximate USD cost per the given token counts, at this provider's
    /// current pricing. Used for budget pre-flight checks (an *estimate*
    /// before the call) and for recording actual spend afterward.
    func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double

    func send(_ request: LLMRequest) async throws -> LLMResponse

    /// What a finished call cost. The default prices input and billed output
    /// with `estimatedCostUSD`. Providers that know cache prices override it.
    func cost(of usage: LLMUsage) -> Double
}

extension LLMProvider {
    public func cost(of usage: LLMUsage) -> Double {
        estimatedCostUSD(inputTokens: usage.inputTokens, outputTokens: usage.billedOutputTokens)
    }
}

public enum LLMGatewayError: Error, Sendable, Equatable {
    case circuitOpen(provider: String)
    case budgetExceeded(scope: String)
    case allProvidersFailed
    case gateDenied(reason: String)
    /// One provider call ran past `TieredCascade.attemptTimeout`.
    case attemptTimedOut(provider: String, seconds: TimeInterval)
}

extension LLMGatewayError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .circuitOpen(let provider):
            return "The circuit breaker for \"\(provider)\" is open after repeated failures, so the call was not sent. It allows one test call after its recovery interval."
        case .budgetExceeded(let scope):
            return "The daily budget for \"\(scope)\" is spent, so the call was not sent."
        case .allProvidersFailed:
            return "Every provider tier answered below its confidence floor. Lower a floor, add a tier, or set fallbackToLowConfidence."
        case .gateDenied(let reason):
            return "A pre-flight gate refused the call: \(reason)."
        case .attemptTimedOut(let provider, let seconds):
            return "\"\(provider)\" did not answer within \(seconds) s, so the call counted as a failure."
        }
    }
}
