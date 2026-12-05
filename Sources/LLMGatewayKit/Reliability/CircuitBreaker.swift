import Foundation

/// The synchronous state machine behind `CircuitBreaker`. Every decision takes
/// the current time as an argument, so the same logic runs under a real clock
/// in the actor and under virtual time in the fault-injection benchmark.
public struct CircuitBreakerCore: Sendable, Equatable {
    public enum State: Sendable, Equatable { case closed, open, halfOpen }

    public private(set) var state: State = .closed
    private var failureCount = 0
    private var lastFailureDate: Date?
    private var probeStartedAt: Date?
    public let failureThreshold: Int
    public let recoveryInterval: TimeInterval

    public init(failureThreshold: Int = 5, recoveryInterval: TimeInterval = 60) {
        self.failureThreshold = failureThreshold
        self.recoveryInterval = recoveryInterval
    }

    /// Outside `closed`, a `true` makes the caller the probe: it must report
    /// back with `recordSuccess`, `recordFailure` or `releaseProbe`.
    public mutating func canAttempt(now: Date) -> Bool {
        guard wouldAllowAttempt(now: now) else { return false }
        if state != .closed {
            state = .halfOpen
            probeStartedAt = now
        }
        return true
    }

    public func wouldAllowAttempt(now: Date) -> Bool {
        let waitingSince: Date?
        switch state {
        case .closed: return true
        case .open: waitingSince = lastFailureDate
        case .halfOpen: waitingSince = probeStartedAt
        }
        guard let waitingSince else { return false }
        return now.timeIntervalSince(waitingSince) >= recoveryInterval
    }

    public mutating func recordSuccess() {
        failureCount = 0
        lastFailureDate = nil
        probeStartedAt = nil
        state = .closed
    }

    public mutating func recordFailure(now: Date) {
        failureCount += 1
        lastFailureDate = now
        probeStartedAt = nil
        if failureCount >= failureThreshold {
            state = .open
        }
    }

    /// A grant from `acquire`. `isProbe` is true when the caller holds the
    /// single half-open probe.
    public struct Permit: Sendable, Equatable {
        public let isProbe: Bool
        public let issuedAt: Date
    }

    /// `canAttempt` that also says whether the caller is the probe, so a
    /// cancelled caller gives back only its own probe (`releaseProbe(_:)`).
    public mutating func acquire(now: Date) -> Permit? {
        let wasClosed = state == .closed
        guard canAttempt(now: now) else { return nil }
        return Permit(isProbe: !wasClosed, issuedAt: now)
    }

    /// The probe ended without a result (its task was cancelled). The circuit
    /// goes back to `open` with its old failure time, so the next caller can
    /// probe at once instead of waiting out a probe that will never report.
    /// Does nothing unless `permit` is the probe that is still outstanding.
    public mutating func releaseProbe(_ permit: Permit) {
        guard permit.isProbe, state == .halfOpen, probeStartedAt == permit.issuedAt else { return }
        probeStartedAt = nil
        state = .open
    }

    public mutating func reset() {
        self = CircuitBreakerCore(failureThreshold: failureThreshold, recoveryInterval: recoveryInterval)
    }
}

/// Classic circuit breaker for a single upstream (an LLM provider, or any
/// failure-prone dependency). Opens after `failureThreshold` consecutive
/// failures, then refuses further attempts until `recoveryInterval` has
/// elapsed, at which point it allows exactly one half-open probe at a time.
/// A probe that never records a result stops blocking after another
/// `recoveryInterval`, when the next caller becomes the probe. A probe whose
/// task is cancelled gives the probe back at once (`releaseProbe`).
///
/// `LLMGatewayKit` gives every provider in a `TieredCascade` its own
/// breaker, so one struggling provider "opens" independently and traffic
/// routes to the next tier without waiting on retries against a provider
/// that's already down.
public actor CircuitBreaker {
    public typealias State = CircuitBreakerCore.State

    private var core: CircuitBreakerCore
    private let clock: any GatewayClock

    public var state: State { core.state }

    public init(failureThreshold: Int = 5, recoveryInterval: TimeInterval = 60, clock: any GatewayClock = SystemClock()) {
        self.core = CircuitBreakerCore(failureThreshold: failureThreshold, recoveryInterval: recoveryInterval)
        self.clock = clock
    }

    /// Whether a call may currently be attempted against the guarded upstream.
    /// Transitions `open` → `halfOpen` as a side effect once the recovery
    /// interval has elapsed, so callers should treat this as the single
    /// source of truth immediately before every attempt (don't cache it).
    /// Outside `closed`, a `true` makes the caller the probe: it must make the
    /// call and report back with `recordSuccess`, `recordFailure` or `releaseProbe`.
    public func canAttempt() -> Bool { core.canAttempt(now: clock.now()) }

    /// Whether `canAttempt()` would currently return `true`, without taking the
    /// probe. For callers that only look and won't make the call themselves.
    public func wouldAllowAttempt() -> Bool { core.wouldAllowAttempt(now: clock.now()) }

    public func recordSuccess() { core.recordSuccess() }

    public func recordFailure() { core.recordFailure(now: clock.now()) }

    /// `canAttempt()` that also says whether the caller holds the probe.
    public func acquire() -> CircuitBreakerCore.Permit? { core.acquire(now: clock.now()) }

    /// Gives back a half-open probe that ended without a result.
    public func releaseProbe(_ permit: CircuitBreakerCore.Permit) { core.releaseProbe(permit) }

    public func reset() { core.reset() }

    /// Runs `operation` guarded by this breaker: refuses (throws
    /// `LLMGatewayError.circuitOpen`) when the circuit isn't attemptable,
    /// otherwise runs it and records success/failure. A cancelled operation
    /// records neither and gives back the probe. Convenience wrapper:
    /// `TieredCascade` uses the lower-level methods directly so it can fall
    /// through to the next tier instead of throwing.
    public func execute<T: Sendable>(
        providerID: String,
        _ operation: @Sendable () async throws -> T
    ) async throws -> T {
        guard let permit = acquire() else {
            throw LLMGatewayError.circuitOpen(provider: providerID)
        }
        do {
            let result = try await operation()
            recordSuccess()
            return result
        } catch {
            if Task.isCancelled || error is CancellationError {
                releaseProbe(permit)
            } else {
                recordFailure()
            }
            throw error
        }
    }
}
