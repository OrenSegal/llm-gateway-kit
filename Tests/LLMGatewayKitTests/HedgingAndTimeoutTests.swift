import Foundation
import Testing
@testable import LLMGatewayKit

/// Answers after `delay` seconds, or throws `error` after it.
private struct DelayedProvider: LLMProvider {
    let identifier: String
    var delay: TimeInterval
    var error: Error?
    var confidence: Double?
    var price = 0.01
    let calls = Calls()

    func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double { price }

    func send(_ request: LLMRequest) async throws -> LLMResponse {
        await calls.add()
        try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
        if let error { throw error }
        return LLMResponse(text: identifier, usage: LLMUsage(inputTokens: 1, outputTokens: 1), confidence: confidence, modelID: identifier)
    }
}

private actor Calls {
    private(set) var count = 0
    func add() { count += 1 }
}

private actor Recorder {
    private(set) var events: [CascadeEvent] = []
    private(set) var spend: [Double] = []
    func add(_ e: CascadeEvent) { events.append(e) }
    func add(_ s: Double) { spend.append(s) }
}

@Suite("Hedging, timeouts and fallthrough")
struct HedgingAndTimeoutTests {
    @Test("a slow primary is hedged: the backup answers and the primary is cancelled without a breaker failure")
    func hedgeWins() async throws {
        let primaryBreaker = CircuitBreaker(failureThreshold: 1, recoveryInterval: 60)
        let primary = DelayedProvider(identifier: "primary", delay: 2)
        let backup = DelayedProvider(identifier: "backup", delay: 0.01, price: 0.05)
        let cascade = TieredCascade(
            tiers: [CascadeTier(provider: primary, breaker: primaryBreaker), CascadeTier(provider: backup)],
            hedgeAfter: 0.05
        )
        let recorder = Recorder()
        let start = Date()
        let response = try await cascade.send(LLMRequest(prompt: "hi"), onSpend: { await recorder.add($0) }, onEvent: { await recorder.add($0) })
        #expect(response.modelID == "backup")
        #expect(Date().timeIntervalSince(start) < 1, "the hedge must not wait for the slow primary")
        #expect(await primaryBreaker.state == .closed)
        #expect(await recorder.spend == [0.05], "the cancelled primary returned no usage, so only the backup is priced")
        let events = await recorder.events
        #expect(events.contains(.started(provider: "backup", hedged: true)))
        #expect(events.contains(.cancelled(provider: "primary")))
    }

    @Test("a fast primary never starts the hedge")
    func fastPrimaryNoHedge() async throws {
        let backup = DelayedProvider(identifier: "backup", delay: 0)
        let cascade = TieredCascade(
            tiers: [CascadeTier(provider: DelayedProvider(identifier: "primary", delay: 0.005)), CascadeTier(provider: backup)],
            hedgeAfter: 0.2
        )
        let response = try await cascade.send(LLMRequest(prompt: "hi"))
        #expect(response.modelID == "primary")
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(await backup.calls.count == 0)
    }

    @Test("a primary that fails before the hedge delay sends the backup at once, once")
    func fastFailureFallsThroughOnce() async throws {
        let backup = DelayedProvider(identifier: "backup", delay: 0)
        let cascade = TieredCascade(
            tiers: [
                CascadeTier(provider: DelayedProvider(identifier: "primary", delay: 0, error: URLError(.badServerResponse))),
                CascadeTier(provider: backup),
            ],
            hedgeAfter: 5
        )
        let start = Date()
        let response = try await cascade.send(LLMRequest(prompt: "hi"))
        #expect(response.modelID == "backup")
        #expect(Date().timeIntervalSince(start) < 1, "must not wait out the hedge delay")
        #expect(await backup.calls.count == 1)
    }

    @Test("an attempt that runs past attemptTimeout is a breaker failure and escalates")
    func timeoutEscalates() async throws {
        let breaker = CircuitBreaker(failureThreshold: 1, recoveryInterval: 60)
        let cascade = TieredCascade(
            tiers: [
                CascadeTier(provider: DelayedProvider(identifier: "primary", delay: 2), breaker: breaker),
                CascadeTier(provider: DelayedProvider(identifier: "backup", delay: 0)),
            ],
            attemptTimeout: 0.05
        )
        let response = try await cascade.send(LLMRequest(prompt: "hi"))
        #expect(response.modelID == "backup")
        #expect(await breaker.state == .open)
    }

    @Test("a lone tier that times out throws attemptTimedOut")
    func timeoutThrows() async {
        let cascade = TieredCascade(tiers: [CascadeTier(provider: DelayedProvider(identifier: "only", delay: 2))], attemptTimeout: 0.05)
        await #expect(throws: LLMGatewayError.attemptTimedOut(provider: "only", seconds: 0.05)) {
            _ = try await cascade.send(LLMRequest(prompt: "hi"))
        }
    }

    @Test("by default a paid low-confidence answer is dropped when the next tier fails")
    func lowConfidenceThenFailureThrows() async {
        let cascade = TieredCascade(tiers: [
            CascadeTier(provider: DelayedProvider(identifier: "primary", delay: 0, confidence: 0.3), confidenceFloor: 0.8),
            CascadeTier(provider: DelayedProvider(identifier: "backup", delay: 0, error: URLError(.timedOut))),
        ])
        await #expect(throws: URLError.self) { _ = try await cascade.send(LLMRequest(prompt: "hi")) }
    }

    @Test("fallbackToLowConfidence returns the paid low-confidence answer when the next tier fails")
    func lowConfidenceFallback() async throws {
        let cascade = TieredCascade(
            tiers: [
                CascadeTier(provider: DelayedProvider(identifier: "primary", delay: 0, confidence: 0.3), confidenceFloor: 0.8),
                CascadeTier(provider: DelayedProvider(identifier: "backup", delay: 0, error: URLError(.timedOut))),
            ],
            fallbackToLowConfidence: true
        )
        let response = try await cascade.send(LLMRequest(prompt: "hi"))
        #expect(response.modelID == "primary")
        #expect(response.confidence == 0.3)
    }
}

@Suite("Circuit breaker probe release")
struct ProbeReleaseTests {
    @Test("a cancelled half-open probe is given back at once, so the next caller can probe")
    func cancelledProbeIsReleased() async throws {
        let breaker = CircuitBreaker(failureThreshold: 1, recoveryInterval: 0.05)
        await breaker.recordFailure()
        try await Task.sleep(nanoseconds: 80_000_000)
        let cascade = TieredCascade(tiers: [CascadeTier(provider: DelayedProvider(identifier: "slow", delay: 5), breaker: breaker)])
        let call = Task { try await cascade.send(LLMRequest(prompt: "hi")) }
        try await Task.sleep(nanoseconds: 30_000_000)
        #expect(await breaker.state == .halfOpen)
        call.cancel()
        await #expect(throws: CancellationError.self) { _ = try await call.value }
        #expect(await breaker.state == .open)
        #expect(await breaker.canAttempt(), "the probe must be free again without another recovery interval")
    }

    @Test("releasing a permit that is not the current probe changes nothing")
    func staleReleaseIsIgnored() {
        var core = CircuitBreakerCore(failureThreshold: 1, recoveryInterval: 10)
        let t0 = Date(timeIntervalSince1970: 0)
        let closedPermit = core.acquire(now: t0)!
        #expect(!closedPermit.isProbe)
        core.recordFailure(now: t0)
        let probe = core.acquire(now: t0.addingTimeInterval(10))!
        #expect(probe.isProbe)
        core.releaseProbe(closedPermit)
        #expect(core.state == .halfOpen, "a caller that was not the probe must not free it")
        core.releaseProbe(probe)
        #expect(core.state == .open)
    }
}
