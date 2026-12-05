import Foundation

/// Where a served response came from — useful for measuring how much of
/// your traffic is actually being deflected by caching vs. hitting a paid
/// provider, which is the number that proves out the cost-reduction claim.
public enum LLMResponseSource: String, Sendable, Codable, Equatable {
    case semanticCache
    case visionCache
    case provider
}

/// Lightweight in-memory spend ledger. Fire-and-forget: logging a call never
/// blocks or fails the request path. Drain periodically (e.g. on a timer, or
/// on app background) and ship entries wherever you want durable analytics —
/// this type deliberately doesn't own any network/storage backend so it has
/// zero dependencies.
public actor CostAuditLogger {
    public struct Entry: Sendable, Codable, Equatable {
        public let id: String
        public let source: LLMResponseSource
        public let costUSD: Double
        public let timestamp: Date
        /// The request's `taskType`: the feature that spent the money.
        public let feature: String?
        /// The provider and model that answered. `nil` for cache hits.
        public let provider: String?
        public let modelID: String?
        public let inputTokens: Int
        public let outputTokens: Int

        public init(
            id: String = UUID().uuidString, source: LLMResponseSource, costUSD: Double, timestamp: Date = Date(),
            feature: String? = nil, provider: String? = nil, modelID: String? = nil, inputTokens: Int = 0, outputTokens: Int = 0
        ) {
            self.id = id
            self.source = source
            self.costUSD = costUSD
            self.timestamp = timestamp
            self.feature = feature
            self.provider = provider
            self.modelID = modelID
            self.inputTokens = inputTokens
            self.outputTokens = outputTokens
        }
    }

    private var pending: [Entry] = []
    private let maxEntries: Int

    public init(maxEntries: Int = 500) {
        self.maxEntries = maxEntries
    }

    public func log(source: LLMResponseSource, costUSD: Double) {
        log(Entry(source: source, costUSD: costUSD))
    }

    public func log(_ entry: Entry) {
        pending.append(entry)
        if pending.count > maxEntries {
            pending.removeFirst()
        }
    }

    /// Spend per feature (`LLMRequest.taskType`) since the buffer was last
    /// drained. Entries with no feature are grouped under "unattributed".
    public func costByFeature() -> [String: Double] {
        pending.reduce(into: [:]) { $0[$1.feature ?? "unattributed", default: 0] += $1.costUSD }
    }

    /// Spend per model id since the buffer was last drained.
    public func costByModel() -> [String: Double] {
        pending.reduce(into: [:]) { totals, entry in
            guard let model = entry.modelID else { return }
            totals[model, default: 0] += entry.costUSD
        }
    }

    /// Drains and returns all pending entries, clearing the buffer.
    public func drainPending() -> [Entry] {
        let entries = pending
        pending = []
        return entries
    }

    /// Convenience rollup: fraction of entries that came from a cache
    /// rather than a paid provider call, since the buffer was last drained.
    /// Each paid call is its own entry, so an escalated request counts more than once.
    public func cacheHitRate() -> Double {
        guard !pending.isEmpty else { return 0 }
        let hits = pending.filter { $0.source != .provider }.count
        return Double(hits) / Double(pending.count)
    }
}
