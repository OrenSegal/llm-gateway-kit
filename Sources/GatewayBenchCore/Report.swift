import Foundation
import LLMGatewayKit

/// Summary numbers for one configuration.
public struct BenchSummary: Sendable, Codable, Equatable {
    public var config: String
    public var requests: Int
    public var successRate: Double
    public var p50: Double
    public var p95: Double
    public var p99: Double
    public var recordedCostUSD: Double
    public var worstCaseCostUSD: Double
    public var callsPerRequest: Double
    /// Share of all requests answered within `deadline` seconds.
    public var withinDeadline: Double
    public var deadline: Double
    /// Recorded cost per 1,000 answered requests.
    public var costPerThousandAnswers: Double

    public init(_ result: Simulator.Result, deadline: Double = 5) {
        let ok = result.outcomes.filter(\.succeeded)
        let latencies = ok.map(\.latency).sorted()
        func pct(_ p: Double) -> Double {
            guard !latencies.isEmpty else { return .nan }
            let rank = Int((p * Double(latencies.count)).rounded(.up)) - 1
            return latencies[min(max(rank, 0), latencies.count - 1)]
        }
        config = result.config
        requests = result.outcomes.count
        successRate = Double(ok.count) / Double(max(1, requests))
        p50 = pct(0.50)
        p95 = pct(0.95)
        p99 = pct(0.99)
        recordedCostUSD = result.recordedCostUSD
        worstCaseCostUSD = result.worstCaseCostUSD
        callsPerRequest = Double(result.outcomes.map(\.calls).reduce(0, +)) / Double(max(1, requests))
        self.deadline = deadline
        withinDeadline = Double(ok.filter { $0.latency <= deadline }.count) / Double(max(1, requests))
        costPerThousandAnswers = result.recordedCostUSD / Double(max(1, ok.count)) * 1_000
    }
}

public enum BenchReport {
    public static func table(_ rows: [BenchSummary]) -> String {
        let d = rows.first.map { f($0.deadline, 0) } ?? "5"
        var out = "| Config | Answered | Answered in ≤ \(d) s | p50 (s) | p95 (s) | p99 (s) | Calls/req | Cost recorded | Cost worst case | $ per 1k answers |\n"
        out += "|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|\n"
        for r in rows {
            out += "| \(r.config) | \(pct(r.successRate)) | \(pct(r.withinDeadline)) | \(f(r.p50, 2)) | \(f(r.p95, 2)) | \(f(r.p99, 2)) | \(f(r.callsPerRequest, 2)) | $\(f(r.recordedCostUSD, 4)) | $\(f(r.worstCaseCostUSD, 4)) | $\(f(r.costPerThousandAnswers, 3)) |\n"
        }
        out += "\nLatency percentiles are over answered requests only."
        return out
    }

    public static func pct(_ x: Double) -> String { String(format: "%.1f%%", x * 100) }
    public static func f(_ x: Double, _ digits: Int) -> String { String(format: "%.\(digits)f", x) }
}

/// The configurations the README compares. Each adds one mechanism.
public enum StandardConfigs {
    public static func all(primary: String = IncidentScenario.primary, backup: String = IncidentScenario.backup) -> [BenchConfig] {
        let retry = RetryPolicy(maxAttempts: 3, baseDelay: 0.5, maxDelay: 8, maxRetryAfter: 20)
        return [
            BenchConfig(name: "1. primary only", tiers: [.init(provider: primary)], attemptTimeout: 30, breakerThreshold: nil),
            BenchConfig(name: "2. primary + retries", tiers: [.init(provider: primary, retry: retry)], attemptTimeout: 30, breakerThreshold: nil),
            BenchConfig(name: "3. cascade, no breaker", tiers: [.init(provider: primary), .init(provider: backup)], attemptTimeout: 10, breakerThreshold: nil),
            BenchConfig(name: "4. cascade + breaker", tiers: [.init(provider: primary), .init(provider: backup)], attemptTimeout: 10),
            BenchConfig(name: "5. cascade + breaker + hedge", tiers: [.init(provider: primary), .init(provider: backup)], attemptTimeout: 10, hedgeAfter: 2),
        ]
    }
}
