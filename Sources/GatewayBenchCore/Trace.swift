import Foundation
import LLMGatewayKit

/// A reproducible pseudo-random source (SplitMix64). The same seed gives the
/// same trace, arrivals and jitter on every platform.
public struct SeededRandom: Sendable {
    private var state: UInt64

    public init(seed: UInt64) { state = seed }

    public mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    /// Uniform in `0..<1`.
    public mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }

    /// Standard normal (Box-Muller).
    public mutating func normal() -> Double {
        let u1 = max(unit(), 1e-12), u2 = unit()
        return (-2 * log(u1)).squareRoot() * cos(2 * .pi * u2)
    }

    /// Exponential with the given mean.
    public mutating func exponential(mean: Double) -> Double { -log(max(1 - unit(), 1e-12)) * mean }
}

/// Recorded provider calls, grouped by provider and sorted by time.
public struct Trace: Sendable {
    public private(set) var samples: [String: [TraceSample]]
    public var providers: [String] { samples.keys.sorted() }
    public var durationMs: Int { samples.values.compactMap { $0.last?.timeMs }.max() ?? 0 }

    public init(_ all: [TraceSample]) {
        var grouped: [String: [TraceSample]] = [:]
        for sample in all { grouped[sample.provider, default: []].append(sample) }
        samples = grouped.mapValues { $0.sorted { $0.timeMs < $1.timeMs } }
    }

    public init(csv: String) throws {
        let rows = csv.split(separator: "\n").dropFirst()
        var parsed: [TraceSample] = []
        for (n, row) in rows.enumerated() where !row.isEmpty {
            guard let sample = TraceSample(csvLine: row) else { throw TraceError.badRow(line: n + 2, text: String(row)) }
            parsed.append(sample)
        }
        self.init(parsed)
    }

    public var csv: String {
        let all = samples.values.flatMap { $0 }.sorted { ($0.timeMs, $0.provider) < ($1.timeMs, $1.provider) }
        return ([TraceSample.csvHeader] + all.map(\.csvLine)).joined(separator: "\n") + "\n"
    }
}

public enum TraceError: Error, CustomStringConvertible {
    case badRow(line: Int, text: String)
    case unknownProvider(String)
    case exhausted(String)

    public var description: String {
        switch self {
        case .badRow(let line, let text): return "trace line \(line) is not t_ms,provider,latency_ms,status[,retry_after_s]: \(text)"
        case .unknownProvider(let p): return "the trace has no samples for provider \(p)"
        case .exhausted(let p): return "the trace ran out of samples for provider \(p)"
        }
    }
}

/// Hands out trace samples in replay order. A call at time `t` gets the first
/// sample of its provider at or after `t` that no earlier call used, so a
/// retry at the same moment gets a fresh sample.
struct TraceCursor {
    let trace: Trace
    private var next: [String: Int] = [:]

    init(_ trace: Trace) { self.trace = trace }

    mutating func sample(provider: String, atMs t: Int) throws -> TraceSample {
        guard let list = trace.samples[provider] else { throw TraceError.unknownProvider(provider) }
        var i = next[provider, default: 0]
        // Binary search for the first sample at or after t, from the cursor on.
        var lo = i, hi = list.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if list[mid].timeMs < t { lo = mid + 1 } else { hi = mid }
        }
        i = max(i, lo)
        guard i < list.count else { throw TraceError.exhausted(provider) }
        next[provider] = i + 1
        return list[i]
    }
}
