import Foundation

/// One rung of a `TieredCascade`: a provider paired with its own circuit
/// breaker and an optional confidence floor. Each tier fails over to the
/// next independently — a low-confidence response from tier 1 escalates to
/// tier 2 even if tier 1 didn't throw, and an open breaker on tier 1 routes
/// straight to tier 2 without attempting a call that would just fail.
public struct CascadeTier: Sendable {
    public let provider: any LLMProvider
    public let breaker: CircuitBreaker
    /// If the response's `confidence` is present and below this floor, the
    /// cascade treats it as a quality escalation and tries the next tier
    /// even though the call itself succeeded. `nil` disables quality
    /// escalation for this tier (only failures/open-breaker escalate).
    public let confidenceFloor: Double?

    public init(provider: any LLMProvider, breaker: CircuitBreaker? = nil, confidenceFloor: Double? = nil) {
        self.provider = provider
        self.breaker = breaker ?? CircuitBreaker()
        self.confidenceFloor = confidenceFloor
    }
}

/// What happened on one tier during `TieredCascade.send`. Use it for logs and
/// metrics: `onEvent` receives every event in the order it happened.
public enum CascadeEvent: Sendable, Equatable {
    /// The tier's breaker refused the call.
    case skipped(provider: String)
    /// The call started. `hedged` is true when it started next to a slow tier.
    case started(provider: String, hedged: Bool)
    case succeeded(provider: String)
    case lowConfidence(provider: String)
    /// The call threw, or ran past `attemptTimeout`.
    case failed(provider: String, error: String)
    /// The call was cancelled: the caller gave up, or a hedged call lost the race.
    case cancelled(provider: String)
}

/// One priced provider call, as `TieredCascade.send(onCharge:)` reports it.
public struct ProviderCharge: Sendable, Equatable {
    public let provider: String
    public let modelID: String
    public let usage: LLMUsage
    public let costUSD: Double
}

/// Runs a request down an ordered list of provider tiers — e.g. a cheap/fast
/// primary model with a stronger/pricier backup — escalating to the next
/// tier on failure, an open circuit breaker, or (optionally) low confidence.
///
/// Two optional latency controls:
/// - `attemptTimeout` fails a call that runs too long, so a stalled provider
///   counts against its breaker instead of holding the request.
/// - `hedgeAfter` starts the next tier when the current one has not answered
///   after that delay, and keeps the first acceptable answer. The other call is
///   cancelled. A hedge can make you pay for two calls; see `onSpend`.
public struct TieredCascade: Sendable {
    public let tiers: [CascadeTier]
    public let attemptTimeout: TimeInterval?
    public let hedgeAfter: TimeInterval?
    public let fallbackToLowConfidence: Bool
    private let clock: any GatewayClock

    /// - Parameters:
    ///   - tiers: Ordered cheapest/fastest first. Must be non-empty.
    ///   - attemptTimeout: Seconds before one provider call counts as failed. `nil` waits forever.
    ///   - hedgeAfter: Seconds to wait for a tier before also starting the next tier. `nil` disables hedging.
    ///   - fallbackToLowConfidence: When no tier gives an acceptable answer but
    ///     some tier gave a low-confidence one, return the last such answer
    ///     instead of throwing. You paid for it. Off by default, because a
    ///     confidence floor usually exists to keep such answers away from users.
    ///   - clock: Time source for the timeout and the hedge delay.
    public init(
        tiers: [CascadeTier],
        attemptTimeout: TimeInterval? = nil,
        hedgeAfter: TimeInterval? = nil,
        fallbackToLowConfidence: Bool = false,
        clock: any GatewayClock = SystemClock()
    ) {
        precondition(!tiers.isEmpty, "TieredCascade requires at least one tier")
        self.tiers = tiers
        self.attemptTimeout = attemptTimeout
        self.hedgeAfter = hedgeAfter
        self.fallbackToLowConfidence = fallbackToLowConfidence
        self.clock = clock
    }

    /// Attempts each tier in order. Returns the first response that either
    /// has no confidence signal or clears its tier's confidence floor.
    /// If no tier returns an acceptable response, throws the last error seen:
    /// the provider's own error, `LLMGatewayError.attemptTimedOut`, or
    /// `LLMGatewayError.circuitOpen` for a tier that was skipped. Throws
    /// `LLMGatewayError.allProvidersFailed` only when no tier threw or was
    /// skipped, i.e. every tier answered below its floor (unless
    /// `fallbackToLowConfidence` is on).
    ///
    /// If the calling task is cancelled, `CancellationError` is thrown: no
    /// breaker failure is recorded, a half-open probe is given back, and no
    /// further tier is tried.
    ///
    /// - Parameters:
    ///   - onSpend: Called with the cost of each provider call that returned a
    ///     response, priced by the provider that made it, including
    ///     low-confidence responses and a hedged call that finished after the
    ///     winner. A call that threw or was cancelled reports nothing, because
    ///     there is no usage to price; a vendor can still bill a cancelled call.
    ///   - onEvent: Called for each `CascadeEvent`.
    ///   - onCharge: Called next to `onSpend`, with the provider, model id and usage behind the cost.
    public func send(
        _ request: LLMRequest,
        onSpend: @escaping @Sendable (Double) async -> Void = { _ in },
        onEvent: @escaping @Sendable (CascadeEvent) async -> Void = { _ in },
        onCharge: @escaping @Sendable (ProviderCharge) async -> Void = { _ in }
    ) async throws -> LLMResponse {
        var lastError: Error?
        var fallback: LLMResponse?
        var index = 0

        func absorb(_ result: LegResult) throws -> LLMResponse? {
            switch result {
            case .accepted(let response): return response
            case .lowConfidence(let response): fallback = response
            case .failed(let error), .skipped(let error): lastError = error
            case .cancelled: throw CancellationError()
            case .notStarted: break
            }
            return nil
        }

        while index < tiers.count {
            try Task.checkCancellation()
            if let hedgeAfter, index + 1 < tiers.count {
                let (first, second) = await race(index, hedge: index + 1, after: hedgeAfter, request, onSpend, onEvent, onCharge)
                // An accepted leg wins even if the other leg was cancelled for losing.
                for case .accepted(let response) in [first, second] { return response }
                for result in [first, second] { _ = try absorb(result) }
                // A hedge that never started leaves the next tier untried.
                index += second == .notStarted ? 1 : 2
            } else {
                if let response = try absorb(await attempt(index, hedged: false, request, onSpend, onEvent, onCharge)) {
                    return response
                }
                index += 1
            }
        }
        if fallbackToLowConfidence, let fallback { return fallback }
        if let lastError { throw lastError }
        throw LLMGatewayError.allProvidersFailed
    }

    // MARK: - Legs

    enum LegResult: Equatable {
        case accepted(LLMResponse)
        case lowConfidence(LLMResponse)
        case failed(Error)
        case skipped(Error)
        case cancelled
        case notStarted

        static func == (a: LegResult, b: LegResult) -> Bool {
            switch (a, b) {
            case (.accepted(let x), .accepted(let y)), (.lowConfidence(let x), .lowConfidence(let y)): return x == y
            case (.failed, .failed), (.skipped, .skipped), (.cancelled, .cancelled), (.notStarted, .notStarted): return true
            default: return false
            }
        }

        var isAccepted: Bool { if case .accepted = self { return true } else { return false } }
    }

    private func attempt(
        _ index: Int, hedged: Bool, _ request: LLMRequest,
        _ onSpend: @Sendable (Double) async -> Void, _ onEvent: @Sendable (CascadeEvent) async -> Void,
        _ onCharge: @Sendable (ProviderCharge) async -> Void
    ) async -> LegResult {
        let tier = tiers[index]
        let id = tier.provider.identifier
        guard let permit = await tier.breaker.acquire() else {
            await onEvent(.skipped(provider: id))
            return .skipped(LLMGatewayError.circuitOpen(provider: id))
        }
        await onEvent(.started(provider: id, hedged: hedged))
        do {
            let response = try await callWithTimeout(tier.provider, request)
            let cost = tier.provider.cost(of: response.usage)
            await onSpend(cost)
            await onCharge(ProviderCharge(provider: id, modelID: response.modelID, usage: response.usage, costUSD: cost))
            await tier.breaker.recordSuccess()
            if let floor = tier.confidenceFloor, let confidence = response.confidence, confidence < floor {
                // Quality escalation: the provider didn't error, so this is
                // not a breaker failure.
                await onEvent(.lowConfidence(provider: id))
                return .lowConfidence(response)
            }
            await onEvent(.succeeded(provider: id))
            return .accepted(response)
        } catch {
            // The caller gave up (or this hedge lost); the provider didn't
            // fail. Don't count it against the breaker, and free the probe.
            if Task.isCancelled || error is CancellationError {
                await tier.breaker.releaseProbe(permit)
                await onEvent(.cancelled(provider: id))
                return .cancelled
            }
            await tier.breaker.recordFailure()
            await onEvent(.failed(provider: id, error: String(describing: error)))
            return .failed(error)
        }
    }

    private func callWithTimeout(_ provider: any LLMProvider, _ request: LLMRequest) async throws -> LLMResponse {
        guard let attemptTimeout else { return try await provider.send(request) }
        let clock = self.clock
        return try await withThrowingTaskGroup(of: LLMResponse?.self) { group in
            group.addTask { try await provider.send(request) }
            group.addTask {
                try await clock.sleep(seconds: attemptTimeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            guard let response = first else {
                throw LLMGatewayError.attemptTimedOut(provider: provider.identifier, seconds: attemptTimeout)
            }
            return response
        }
    }

    /// Runs tier `index` and, if it has not answered after `delay`, tier
    /// `hedge` next to it. Returns as soon as one leg is accepted, or when both
    /// legs are done. A leg that loses the race is cancelled.
    private func race(
        _ index: Int, hedge: Int, after delay: TimeInterval, _ request: LLMRequest,
        _ onSpend: @escaping @Sendable (Double) async -> Void, _ onEvent: @escaping @Sendable (CascadeEvent) async -> Void,
        _ onCharge: @escaping @Sendable (ProviderCharge) async -> Void
    ) async -> (LegResult, LegResult) {
        let gate = HedgeGate()
        let clock = self.clock
        return await withTaskGroup(of: (Int, LegResult).self) { group in
            group.addTask { (0, await attempt(index, hedged: false, request, onSpend, onEvent, onCharge)) }
            group.addTask {
                do { try await clock.sleep(seconds: delay) } catch { return (1, .notStarted) }
                guard await gate.start() else { return (1, .notStarted) }
                return (1, await attempt(hedge, hedged: true, request, onSpend, onEvent, onCharge))
            }
            var results: [LegResult] = [.notStarted, .notStarted]
            while let (leg, result) = await group.next() {
                results[leg] = result
                if result.isAccepted {
                    group.cancelAll()
                    // Drain so the loser's breaker and events settle before we return.
                    while let (other, otherResult) = await group.next() { results[other] = otherResult }
                    break
                }
                if leg == 0, await gate.stop() {
                    // The primary is done before the hedge started: run the
                    // next tier in sequence instead of after the delay.
                    group.cancelAll()
                }
            }
            return (results[0], results[1])
        }
    }
}

/// Decides, once, whether the hedge leg starts or is called off.
private actor HedgeGate {
    private var decided = false
    func start() -> Bool { defer { decided = true }; return !decided }
    func stop() -> Bool { defer { decided = true }; return !decided }
}
