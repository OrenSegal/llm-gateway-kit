import Foundation

/// When and how long to wait before a retry. Exponential backoff with full
/// jitter: the wait for retry `n` is a random value in
/// `0...min(maxDelay, baseDelay * 2^n)`. A server's `Retry-After` replaces the
/// backoff; one longer than `maxRetryAfter` stops the retries, so a
/// `TieredCascade` can move to the next tier instead of waiting.
public struct RetryPolicy: Sendable {
    /// Total attempts, the first one included. 1 means no retries.
    public var maxAttempts: Int
    public var baseDelay: TimeInterval
    public var maxDelay: TimeInterval
    public var maxRetryAfter: TimeInterval
    /// Decides whether an error is worth a retry.
    public var isRetryable: @Sendable (Error) -> Bool
    /// A value in `0..<1`. Inject a seeded source to make waits reproducible.
    public var random: @Sendable () -> Double

    public init(
        maxAttempts: Int = 3,
        baseDelay: TimeInterval = 0.5,
        maxDelay: TimeInterval = 8,
        maxRetryAfter: TimeInterval = 20,
        isRetryable: @escaping @Sendable (Error) -> Bool = RetryPolicy.defaultIsRetryable,
        random: @escaping @Sendable () -> Double = { Double.random(in: 0..<1) }
    ) {
        self.maxAttempts = max(1, maxAttempts)
        self.baseDelay = baseDelay
        self.maxDelay = maxDelay
        self.maxRetryAfter = maxRetryAfter
        self.isRetryable = isRetryable
        self.random = random
    }

    public static let none = RetryPolicy(maxAttempts: 1)

    /// `ProviderError.isRetryable`, and `URLError` transport failures.
    public static let defaultIsRetryable: @Sendable (Error) -> Bool = { error in
        if let error = error as? ProviderError { return error.isRetryable }
        if error is URLError { return true }
        return false
    }

    /// The wait before attempt `attempt + 1`, after attempt `attempt` (0-based)
    /// failed with `error`. `nil` means stop.
    public func delay(afterAttempt attempt: Int, error: Error) -> TimeInterval? {
        guard attempt + 1 < maxAttempts, isRetryable(error) else { return nil }
        if let retryAfter = (error as? ProviderError)?.retryAfter {
            return retryAfter <= maxRetryAfter ? retryAfter : nil
        }
        let ceiling = min(maxDelay, baseDelay * pow(2, Double(attempt)))
        return ceiling * random()
    }
}

/// Wraps a provider with retries. It keeps the wrapped provider's identifier
/// and prices, so breakers and budgets see one provider.
public struct RetryingProvider: LLMProvider {
    public let base: any LLMProvider
    public let policy: RetryPolicy
    private let clock: any GatewayClock

    public init(_ base: any LLMProvider, policy: RetryPolicy = RetryPolicy(), clock: any GatewayClock = SystemClock()) {
        self.base = base
        self.policy = policy
        self.clock = clock
    }

    public var identifier: String { base.identifier }

    public func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double {
        base.estimatedCostUSD(inputTokens: inputTokens, outputTokens: outputTokens)
    }

    public func cost(of usage: LLMUsage) -> Double { base.cost(of: usage) }

    public func send(_ request: LLMRequest) async throws -> LLMResponse {
        var attempt = 0
        while true {
            do {
                return try await base.send(request)
            } catch {
                if Task.isCancelled || error is CancellationError { throw error }
                guard let wait = policy.delay(afterAttempt: attempt, error: error) else { throw error }
                try await clock.sleep(seconds: wait)
                attempt += 1
            }
        }
    }
}

extension LLMProvider {
    /// This provider with retries: `AnthropicProvider(...).retrying()`.
    public func retrying(_ policy: RetryPolicy = RetryPolicy(), clock: any GatewayClock = SystemClock()) -> RetryingProvider {
        RetryingProvider(self, policy: policy, clock: clock)
    }
}
