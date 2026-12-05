import Foundation
import Testing
@testable import GatewayBenchCore
@testable import LLMGatewayKit

/// Replays scripted samples for each provider, in order, with real sleeps.
private actor SampleQueue {
    private var queues: [String: [TraceSample]]
    private(set) var calls = 0
    init(_ samples: [TraceSample]) { queues = Dictionary(grouping: samples, by: \.provider) }
    func next(_ provider: String) -> TraceSample {
        calls += 1
        return queues[provider]!.removeFirst()
    }
    func resetCalls() -> Int { defer { calls = 0 }; return calls }
}

private struct ReplayProvider: LLMProvider {
    let identifier: String
    let queue: SampleQueue
    func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double { 0 }
    func send(_ request: LLMRequest) async throws -> LLMResponse {
        let sample = await queue.next(identifier)
        try await Task.sleep(nanoseconds: UInt64(sample.latencyMs) * 1_000_000)
        guard sample.status == 200 else {
            throw ProviderError.http(provider: identifier, status: sample.status, type: nil, message: "", retryAfter: sample.retryAfterSeconds)
        }
        return LLMResponse(text: "ok", usage: LLMUsage(inputTokens: 1, outputTokens: 1), modelID: identifier)
    }
}

/// Runs `requests` sequential requests through the real TieredCascade and
/// through the Simulator, and returns (answeredBy, calls) per request for each.
private func compare(_ samples: [TraceSample], config: BenchConfig, requests: Int) async throws -> (real: [String?], sim: [String?], realCalls: [Int], simCalls: [Int]) {
    let queue = SampleQueue(samples)
    let tiers = config.tiers.map { tier -> CascadeTier in
        let base = ReplayProvider(identifier: tier.provider, queue: queue)
        let provider: any LLMProvider = tier.retry.maxAttempts > 1 ? base.retrying(tier.retry) : base
        return CascadeTier(provider: provider, breaker: CircuitBreaker(failureThreshold: config.breakerThreshold ?? .max, recoveryInterval: config.breakerRecovery))
    }
    let cascade = TieredCascade(tiers: tiers, attemptTimeout: config.attemptTimeout, hedgeAfter: config.hedgeAfter)
    var real: [String?] = [], realCalls: [Int] = []
    for _ in 0..<requests {
        let answer = try? await cascade.send(LLMRequest(prompt: "x"))
        real.append(answer?.modelID)
        // Let a cancelled loser finish unwinding before counting.
        try await Task.sleep(nanoseconds: 20_000_000)
        realCalls.append(await queue.resetCalls())
    }
    let arrivals = (0..<requests).map { Double($0) * 1_000 }
    let result = try Simulator(config: config, trace: Trace(samples)).run(arrivals: arrivals)
    return (real, result.outcomes.map(\.answeredBy), realCalls, result.outcomes.map(\.calls))
}

/// Every sample is stamped later than every arrival, so the cursor hands them
/// out strictly in order, the same order the real run pops them.
private func samples(_ provider: String, _ spec: [(ms: Int, status: Int)]) -> [TraceSample] {
    spec.map { TraceSample(timeMs: 1_000_000_000, provider: provider, latencyMs: $0.ms, status: $0.status) }
}

@Suite("Benchmark model agrees with TieredCascade")
struct BenchEquivalenceTests {
    let neverRecovers: TimeInterval = 1_000_000

    @Test("failover, and a breaker that opens and then skips the primary")
    func breakerFailover() async throws {
        let s = samples("a", Array(repeating: (5, 500), count: 3) + Array(repeating: (5, 200), count: 10))
            + samples("b", Array(repeating: (5, 200), count: 10))
        let config = BenchConfig(name: "t", tiers: [.init(provider: "a"), .init(provider: "b")], attemptTimeout: 1,
                                 breakerThreshold: 3, breakerRecovery: neverRecovers)
        let r = try await compare(s, config: config, requests: 6)
        #expect(r.real == r.sim)
        #expect(r.realCalls == r.simCalls)
        #expect(r.sim == Array(repeating: "b", count: 6))
        #expect(r.simCalls == [2, 2, 2, 1, 1, 1])
    }

    @Test("attempt timeout on a hung primary, then failover")
    func timeouts() async throws {
        let s = samples("a", [(5, 200), (2_000, 0), (5, 200), (2_000, 0)]) + samples("b", Array(repeating: (5, 200), count: 4))
        let config = BenchConfig(name: "t", tiers: [.init(provider: "a"), .init(provider: "b")], attemptTimeout: 0.1, breakerThreshold: nil)
        let r = try await compare(s, config: config, requests: 4)
        #expect(r.real == r.sim)
        #expect(r.sim == ["a", "b", "a", "b"])
    }

    @Test("hedging: a slow primary loses to the hedge; a fast one never starts it")
    func hedging() async throws {
        let s = samples("a", [(5, 200), (400, 200), (5, 200), (400, 200), (5, 500)])
            + samples("b", Array(repeating: (10, 200), count: 6))
        let config = BenchConfig(name: "t", tiers: [.init(provider: "a"), .init(provider: "b")], attemptTimeout: 1,
                                 hedgeAfter: 0.1, breakerThreshold: nil)
        let r = try await compare(s, config: config, requests: 5)
        #expect(r.real == r.sim)
        #expect(r.realCalls == r.simCalls)
        #expect(r.sim == ["a", "b", "a", "b", "b"])
        #expect(r.simCalls == [1, 2, 1, 2, 2])
    }

    @Test("retries inside one tier attempt")
    func retries() async throws {
        let s = samples("a", [(5, 529), (5, 529), (5, 200), (5, 529), (5, 529), (5, 529), (5, 400)])
            + samples("b", Array(repeating: (5, 200), count: 4))
        let retry = RetryPolicy(maxAttempts: 3, baseDelay: 0.005, maxDelay: 0.01)
        let config = BenchConfig(name: "t", tiers: [.init(provider: "a", retry: retry), .init(provider: "b")], attemptTimeout: 1, breakerThreshold: nil)
        let r = try await compare(s, config: config, requests: 3)
        #expect(r.real == r.sim)
        #expect(r.realCalls == r.simCalls)
        #expect(r.sim == ["a", "b", "b"])
        #expect(r.simCalls == [3, 4, 2], "a 400 is not retried")
    }

    @Test("a seeded mix of failures, hangs, hedges and an open breaker")
    func seededMix() async throws {
        var rng = SeededRandom(seed: 42)
        var a: [(Int, Int)] = [], b: [(Int, Int)] = []
        for _ in 0..<80 {
            let roll = rng.unit()
            a.append(roll < 0.25 ? (5, 503) : roll < 0.4 ? (2_000, 0) : roll < 0.6 ? (300, 200) : (10, 200))
            b.append(rng.unit() < 0.15 ? (10, 500) : (rng.unit() < 0.5 ? 10 : 60, 200))
        }
        let config = BenchConfig(name: "t", tiers: [.init(provider: "a"), .init(provider: "b")], attemptTimeout: 0.2,
                                 hedgeAfter: 0.1, breakerThreshold: 4, breakerRecovery: neverRecovers)
        let r = try await compare(samples("a", a) + samples("b", b), config: config, requests: 25)
        #expect(r.real == r.sim)
        #expect(r.realCalls == r.simCalls)
    }
}

@Suite("Benchmark")
struct BenchTests {
    @Test("the same seeds give the same numbers, and a CSV round trip changes nothing")
    func deterministic() throws {
        let trace = IncidentScenario.trace(minutes: 7, seed: 9)
        let arrivals = IncidentScenario.arrivals(minutes: 5, perSecond: 1, seed: 3)
        let config = StandardConfigs.all().last!
        let first = BenchSummary(try Simulator(config: config, trace: trace).run(arrivals: arrivals))
        let second = BenchSummary(try Simulator(config: config, trace: try Trace(csv: trace.csv)).run(arrivals: arrivals))
        #expect(first == second)
        #expect(first.requests == arrivals.count)
    }

    @Test("during a full primary outage the cascade answers and the single provider does not")
    func outageWindow() throws {
        // Minutes 5 to 9 of the scenario are a full outage of the primary.
        let trace = IncidentScenario.trace(minutes: 10, seed: 5)
        let arrivals = IncidentScenario.arrivals(minutes: 10, perSecond: 1, seed: 5).filter { $0 >= 6 * 60 && $0 < 8 * 60 }
        let configs = StandardConfigs.all()
        let single = BenchSummary(try Simulator(config: configs[0], trace: trace).run(arrivals: arrivals))
        let kit = BenchSummary(try Simulator(config: configs[4], trace: trace).run(arrivals: arrivals))
        #expect(single.successRate == 0)
        #expect(kit.successRate > 0.95)
    }

    @Test("a malformed trace row names its line")
    func badTrace() {
        #expect(throws: TraceError.self) { _ = try Trace(csv: "t_ms,provider,latency_ms,status\n0,a,5,200\nnot,a,row\n") }
    }
}
