import Foundation

/// One provider call as the fault-injection benchmark replays it.
public struct TraceSample: Sendable, Equatable, Codable {
    /// Milliseconds since the trace started.
    public var timeMs: Int
    public var provider: String
    public var latencyMs: Int
    /// HTTP status (200 for success), or 0 for a call that did not complete
    /// (timeout, no connection).
    public var status: Int
    public var retryAfterSeconds: Double?

    public init(timeMs: Int, provider: String, latencyMs: Int, status: Int, retryAfterSeconds: Double? = nil) {
        self.timeMs = timeMs
        self.provider = provider
        self.latencyMs = latencyMs
        self.status = status
        self.retryAfterSeconds = retryAfterSeconds
    }

    public static let csvHeader = "t_ms,provider,latency_ms,status,retry_after_s"

    public var csvLine: String {
        "\(timeMs),\(provider),\(latencyMs),\(status),\(retryAfterSeconds.map { String($0) } ?? "")"
    }

    public init?(csvLine line: Substring) {
        let f = line.split(separator: ",", omittingEmptySubsequences: false)
        guard f.count >= 4, let t = Int(f[0]), let latency = Int(f[2]), let status = Int(f[3]) else { return nil }
        self.init(timeMs: t, provider: String(f[1]), latencyMs: latency, status: status,
                  retryAfterSeconds: f.count > 4 ? Double(f[4]) : nil)
    }
}

/// Collects `TraceSample`s from `RecordingProvider`s, so you can replay your
/// own production latency and errors through `LLMGatewayBench`.
public actor TraceRecorder {
    private let start: Date
    private var samples: [TraceSample] = []
    private let maxSamples: Int

    public init(start: Date = Date(), maxSamples: Int = 100_000) {
        self.start = start
        self.maxSamples = maxSamples
    }

    public func record(provider: String, startedAt: Date, latency: TimeInterval, status: Int, retryAfter: TimeInterval?) {
        guard samples.count < maxSamples else { return }
        samples.append(TraceSample(
            timeMs: Int(startedAt.timeIntervalSince(start) * 1_000), provider: provider,
            latencyMs: Int(latency * 1_000), status: status, retryAfterSeconds: retryAfter
        ))
    }

    public var all: [TraceSample] { samples }

    /// The samples as CSV in the format `LLMGatewayBench --trace` reads.
    public func csv() -> String {
        ([TraceSample.csvHeader] + samples.map(\.csvLine)).joined(separator: "\n") + "\n"
    }
}

/// Wraps a provider and records the latency and outcome of every call. It
/// records only timing and status codes: no prompts, no answers.
public struct RecordingProvider: LLMProvider {
    public let base: any LLMProvider
    public let recorder: TraceRecorder

    public init(_ base: any LLMProvider, recorder: TraceRecorder) {
        self.base = base
        self.recorder = recorder
    }

    public var identifier: String { base.identifier }

    public func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double {
        base.estimatedCostUSD(inputTokens: inputTokens, outputTokens: outputTokens)
    }

    public func cost(of usage: LLMUsage) -> Double { base.cost(of: usage) }

    public func send(_ request: LLMRequest) async throws -> LLMResponse {
        let started = Date()
        do {
            let response = try await base.send(request)
            await recorder.record(provider: identifier, startedAt: started, latency: Date().timeIntervalSince(started), status: 200, retryAfter: nil)
            return response
        } catch {
            if !(error is CancellationError) {
                var status = 0
                if case .http(_, let code, _, _, _) = error as? ProviderError { status = code }
                await recorder.record(provider: identifier, startedAt: started, latency: Date().timeIntervalSince(started),
                                      status: status, retryAfter: (error as? ProviderError)?.retryAfter)
            }
            throw error
        }
    }
}
