import Foundation
import LLMGatewayKit

/// The synthetic incident trace that the README's headline number comes from.
/// Every parameter is here, so anyone can read what the benchmark assumes.
/// Replace it with your own recorded trace (`TraceRecorder`) to measure your traffic.
public enum IncidentScenario {
    public static let primary = "anthropic:claude-haiku-5-5"
    public static let backup = "openai:gpt-5.4-mini"

    /// One provider-health period, in minutes from the start.
    struct Period {
        let from: Double, to: Double
        let latencyFactor: Double
        let errorRate: Double
        let errorStatuses: [Int]
        let retryAfter: ClosedRange<Double>?
        let hangRate: Double
    }

    struct Profile {
        let medianSeconds: Double
        let sigma: Double
        let baseErrorRate: Double
        let periods: [Period]
    }

    /// Primary: a fast, cheap model with three incidents. Backup: slower and
    /// pricier, mostly healthy, with one short blip inside the primary's brownout.
    static let profiles: [String: Profile] = [
        primary: Profile(medianSeconds: 0.8, sigma: 0.45, baseErrorRate: 0.015, periods: [
            // Full outage: every call fails fast with 529 overloaded.
            Period(from: 5, to: 9, latencyFactor: 0.3, errorRate: 1.0, errorStatuses: [529], retryAfter: nil, hangRate: 0),
            // Rate limiting: 60% of calls get 429 with a Retry-After of 1 to 8 s.
            Period(from: 14, to: 17, latencyFactor: 0.15, errorRate: 0.6, errorStatuses: [429], retryAfter: 1...8, hangRate: 0),
            // Brownout: 4x latency, and 15% of calls hang until the client times out.
            Period(from: 21, to: 26, latencyFactor: 4, errorRate: 0.05, errorStatuses: [500, 503], retryAfter: nil, hangRate: 0.15),
        ]),
        backup: Profile(medianSeconds: 1.1, sigma: 0.4, baseErrorRate: 0.008, periods: [
            Period(from: 22, to: 23, latencyFactor: 1.5, errorRate: 0.3, errorStatuses: [503], retryAfter: nil, hangRate: 0),
        ]),
    ]

    /// A call that hangs reports this latency; any client timeout cuts it short.
    static let hangSeconds = 60.0

    /// Generates the trace: one sample per provider every `stepMs`.
    public static func trace(minutes: Double = 30, stepMs: Int = 250, seed: UInt64 = 2026) -> Trace {
        var rng = SeededRandom(seed: seed)
        var all: [TraceSample] = []
        let end = Int(minutes * 60_000)
        for name in [primary, backup] {
            let profile = profiles[name]!
            var t = 0
            while t <= end {
                let minute = Double(t) / 60_000
                let period = profile.periods.first { minute >= $0.from && minute < $0.to }
                let latencySeconds = profile.medianSeconds * exp(profile.sigma * rng.normal()) * (period?.latencyFactor ?? 1)
                var status = 200
                var latency = latencySeconds
                var retryAfter: Double?
                let roll = rng.unit()
                if let period, roll < period.hangRate {
                    status = 0
                    latency = hangSeconds
                } else if let period, roll < period.hangRate + period.errorRate {
                    status = period.errorStatuses[Int(rng.unit() * Double(period.errorStatuses.count))]
                    if let range = period.retryAfter { retryAfter = (range.lowerBound + rng.unit() * (range.upperBound - range.lowerBound)).rounded() }
                } else if rng.unit() < profile.baseErrorRate {
                    status = rng.unit() < 0.5 ? 500 : 529
                    latency = latencySeconds * 0.5
                }
                all.append(TraceSample(timeMs: t, provider: name, latencyMs: Int(latency * 1_000), status: status, retryAfterSeconds: retryAfter))
                t += stepMs
            }
        }
        return Trace(all)
    }

    /// Poisson arrivals at `perSecond`, in seconds from the start.
    public static func arrivals(minutes: Double = 30, perSecond: Double = 1, seed: UInt64 = 7) -> [Double] {
        var rng = SeededRandom(seed: seed)
        var t = 0.0, out: [Double] = []
        while true {
            t += rng.exponential(mean: 1 / perSecond)
            if t >= minutes * 60 { return out }
            out.append(t)
        }
    }
}
