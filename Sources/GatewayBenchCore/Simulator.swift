import Foundation
import LLMGatewayKit

/// One gateway setup to measure.
public struct BenchConfig: Sendable {
    public struct Tier: Sendable {
        public var provider: String
        public var retry: RetryPolicy
        public init(provider: String, retry: RetryPolicy = .none) {
            self.provider = provider
            self.retry = retry
        }
    }

    public var name: String
    public var tiers: [Tier]
    /// Per tier attempt, retries included, as in `TieredCascade.attemptTimeout`.
    public var attemptTimeout: TimeInterval
    public var hedgeAfter: TimeInterval?
    /// `nil` disables breakers (a breaker that never opens).
    public var breakerThreshold: Int?
    public var breakerRecovery: TimeInterval

    public init(name: String, tiers: [Tier], attemptTimeout: TimeInterval, hedgeAfter: TimeInterval? = nil,
                breakerThreshold: Int? = 5, breakerRecovery: TimeInterval = 30) {
        self.name = name
        self.tiers = tiers
        self.attemptTimeout = attemptTimeout
        self.hedgeAfter = hedgeAfter
        self.breakerThreshold = breakerThreshold
        self.breakerRecovery = breakerRecovery
    }
}

/// What happened to one request.
public struct RequestOutcome: Sendable, Equatable {
    public var arrival: Double
    public var finished: Double
    public var answeredBy: String?
    /// Provider calls, retries and hedges included.
    public var calls: Int
    public var latency: Double { finished - arrival }
    public var succeeded: Bool { answeredBy != nil }
}

/// Replays a trace through a model of `TieredCascade` in virtual time.
///
/// The model uses the library's own `CircuitBreakerCore` (the breaker's state
/// machine) and `RetryPolicy`, with a seeded random source for jitter. The
/// control flow (tier order, attempt timeout, hedge race, retries inside an
/// attempt) mirrors `TieredCascade.send`; `BenchEquivalenceTests` runs the same
/// scripted scenarios through both and checks they agree.
///
/// Prices: a call that returned 200 is charged its tokens at `pricing`.
/// `recordedCostUSD` is what the gateway records. `worstCaseCostUSD` also
/// charges every call that was cancelled mid-flight (a hedge that lost), in
/// case the vendor bills it.
public final class Simulator {
    public struct Result: Sendable {
        public var config: String
        public var outcomes: [RequestOutcome]
        public var recordedCostUSD: Double
        public var worstCaseCostUSD: Double
    }

    private struct Event: Comparable {
        let time: Double
        let seq: Int
        let action: () -> Void
        static func < (a: Event, b: Event) -> Bool { (a.time, a.seq) < (b.time, b.seq) }
        static func == (a: Event, b: Event) -> Bool { a.seq == b.seq }
    }

    private let config: BenchConfig
    private var cursor: TraceCursor
    private let pricing: PricingTable
    private let tokens: TokenCounts
    private var rng: SeededRandom
    private var breakers: [CircuitBreakerCore]
    private var heap: [Event] = []
    private var seq = 0
    private(set) var now = 0.0
    private var recorded = 0.0
    private var worstCase = 0.0
    private var failure: Error?

    public init(config: BenchConfig, trace: Trace, pricing: PricingTable = .builtin,
                tokens: TokenCounts = TokenCounts(input: 600, output: 250), seed: UInt64 = 1) {
        self.config = config
        self.cursor = TraceCursor(trace)
        self.pricing = pricing
        self.tokens = tokens
        self.rng = SeededRandom(seed: seed)
        self.breakers = config.tiers.map { _ in
            CircuitBreakerCore(failureThreshold: config.breakerThreshold ?? .max, recoveryInterval: config.breakerRecovery)
        }
    }

    /// Runs every arrival (seconds from the trace start) to completion.
    public func run(arrivals: [Double]) throws -> Result {
        var outcomes = [RequestOutcome?](repeating: nil, count: arrivals.count)
        for (i, t) in arrivals.enumerated() {
            schedule(at: t) { [unowned self] in
                self.startRequest(arrival: t) { outcomes[i] = $0 }
            }
        }
        while let event = popMin() {
            now = event.time
            event.action()
            if let failure { throw failure }
        }
        return Result(config: config.name, outcomes: outcomes.map { $0! }, recordedCostUSD: recorded, worstCaseCostUSD: worstCase)
    }

    // MARK: - Request

    private func startRequest(arrival: Double, done: @escaping (RequestOutcome) -> Void) {
        var calls = 0
        let finish: (String?) -> Void = { [unowned self] winner in
            done(RequestOutcome(arrival: arrival, finished: self.now, answeredBy: winner, calls: calls))
        }
        func step(_ index: Int) {
            guard index < config.tiers.count else { return finish(nil) }
            if let hedgeAfter = config.hedgeAfter, index + 1 < config.tiers.count {
                race(index, hedgeAfter, countCall: { calls += 1 }) { winner, next in
                    if let winner { finish(winner) } else { step(next) }
                }
            } else {
                _ = runTier(index, countCall: { calls += 1 }) { accepted in
                    if accepted { finish(self.config.tiers[index].provider) } else { step(index + 1) }
                }
            }
        }
        step(0)
    }

    /// Mirrors `TieredCascade.race`: start tier `index`; if it has not answered
    /// after `delay`, start tier `index + 1` too. Calls back with the winner, or
    /// with the next tier index to try.
    private func race(_ index: Int, _ delay: Double, countCall: @escaping () -> Void,
                      done: @escaping (_ winner: String?, _ next: Int) -> Void) {
        var decided = false
        var finished = false
        var primaryDone = false, hedgeDone = false, hedgeStarted = false
        var hedgeLeg: TierRun?
        var primaryLeg: TierRun?
        let hedgeTimer = Cancel()

        let complete: (String?, Int) -> Void = { winner, next in
            guard !finished else { return }
            finished = true
            done(winner, next)
        }

        primaryLeg = runTier(index, countCall: countCall) { [unowned self] accepted in
            primaryDone = true
            if accepted {
                hedgeTimer.cancelled = true
                hedgeLeg?.cancel()
                return complete(self.config.tiers[index].provider, 0)
            }
            if !decided {
                decided = true
                hedgeTimer.cancelled = true
                return complete(nil, index + 1)
            }
            if hedgeDone { complete(nil, index + 2) }
        }
        guard !finished else { return }
        schedule(at: now + delay) { [unowned self] in
            guard !hedgeTimer.cancelled, !decided else { return }
            decided = true
            hedgeStarted = true
            hedgeLeg = self.runTier(index + 1, countCall: countCall) { accepted in
                hedgeDone = true
                if accepted {
                    primaryLeg?.cancel()
                    return complete(self.config.tiers[index + 1].provider, 0)
                }
                if primaryDone { complete(nil, index + 2) }
            }
        }
        _ = hedgeStarted
    }

    private final class Cancel { var cancelled = false }

    /// A running tier attempt that can be cancelled (a hedge that lost).
    private final class TierRun {
        var cancelled = false
        var finished = false
        var onCancel: () -> Void = {}
        func cancel() {
            guard !cancelled, !finished else { return }
            cancelled = true
            onCancel()
        }
    }

    /// One tier attempt: breaker permit, then provider calls with retries
    /// until success, a non-retryable error, or the attempt timeout.
    @discardableResult
    private func runTier(_ index: Int, countCall: @escaping () -> Void, done: @escaping (Bool) -> Void) -> TierRun {
        let run = TierRun()
        let tier = config.tiers[index]
        guard let permit = breakers[index].acquire(now: date(now)) else {
            run.finished = true
            done(false)
            return run
        }
        let deadline = now + config.attemptTimeout
        var inFlightUntil: Double?
        let finish: (Bool) -> Void = { accepted in
            run.finished = true
            done(accepted)
        }
        run.onCancel = { [unowned self] in
            if inFlightUntil != nil { self.worstCase += self.callCost(tier.provider) }
            self.breakers[index].releaseProbe(permit)
        }
        // The attempt timeout cuts every path short.
        schedule(at: deadline) { [unowned self] in
            guard !run.cancelled, !run.finished else { return }
            // TieredCascade cancels the call in flight; the vendor may still bill it.
            if inFlightUntil != nil { self.worstCase += self.callCost(tier.provider) }
            self.breakers[index].recordFailure(now: self.date(self.now))
            finish(false)
        }

        var attempt = 0
        func call() {
            guard !run.cancelled, !run.finished else { return }
            let sample: TraceSample
            do {
                sample = try cursor.sample(provider: tier.provider, atMs: Int(now * 1_000))
            } catch {
                failure = error
                return
            }
            countCall()
            let end = now + Double(sample.latencyMs) / 1_000
            inFlightUntil = end
            schedule(at: end) { [unowned self] in
                guard !run.cancelled, !run.finished else { return }
                inFlightUntil = nil
                if sample.status == 200 {
                    let cost = self.callCost(tier.provider)
                    self.recorded += cost
                    self.worstCase += cost
                    self.breakers[index].recordSuccess()
                    return finish(true)
                }
                let error: Error = sample.status == 0
                    ? ProviderError.transport(provider: tier.provider, code: -1001, message: "timed out")
                    : ProviderError.http(provider: tier.provider, status: sample.status, type: nil, message: "", retryAfter: sample.retryAfterSeconds)
                var policy = tier.retry
                policy.random = { [unowned self] in self.rng.unit() }
                if let wait = policy.delay(afterAttempt: attempt, error: error) {
                    // A wait that runs past the deadline ends at the timeout
                    // event, as the real retry sleep is cut off there.
                    attempt += 1
                    if self.now + wait < deadline { self.schedule(at: self.now + wait) { call() } }
                } else {
                    self.breakers[index].recordFailure(now: self.date(self.now))
                    finish(false)
                }
            }
        }
        call()
        return run
    }

    // MARK: - Plumbing

    private func callCost(_ provider: String) -> Double {
        let model = provider.split(separator: ":").last.map(String.init) ?? provider
        return pricing.cost(model: model, tokens: tokens)
    }

    private func date(_ t: Double) -> Date { Date(timeIntervalSince1970: t) }

    private func schedule(at time: Double, _ action: @escaping () -> Void) {
        seq += 1
        heap.append(Event(time: time, seq: seq, action: action))
        var i = heap.count - 1
        while i > 0 {
            let parent = (i - 1) / 2
            guard heap[i] < heap[parent] else { break }
            heap.swapAt(i, parent)
            i = parent
        }
    }

    private func popMin() -> Event? {
        guard !heap.isEmpty else { return nil }
        heap.swapAt(0, heap.count - 1)
        let min = heap.removeLast()
        var i = 0
        while true {
            let l = 2 * i + 1, r = l + 1
            var smallest = i
            if l < heap.count, heap[l] < heap[smallest] { smallest = l }
            if r < heap.count, heap[r] < heap[smallest] { smallest = r }
            if smallest == i { break }
            heap.swapAt(i, smallest)
            i = smallest
        }
        return min
    }
}
