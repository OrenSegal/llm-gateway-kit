import Foundation
import Testing
@testable import LLMGatewayKit

private struct TableProvider: LLMProvider {
    let identifier: String
    let model: String
    var table = PricingTable.builtin
    var usage = LLMUsage(inputTokens: 1_000, outputTokens: 400, reasoningTokens: 100, cacheReadTokens: 2_000)
    var delay: TimeInterval = 0

    func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double {
        table.cost(model: model, tokens: TokenCounts(input: inputTokens, output: outputTokens))
    }

    func cost(of usage: LLMUsage) -> Double { table.cost(model: model, tokens: TokenCounts(usage)) }

    func send(_ request: LLMRequest) async throws -> LLMResponse {
        if delay > 0 { try await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000)) }
        return LLMResponse(text: "ok", usage: usage, modelID: model + "-20261101")
    }
}

@Suite("Pricing and cost attribution")
struct CostAccountingTests {
    @Test("LLMUsage reasoning moves inside TokenCounts output and is noted as thinking")
    func usageConversion() {
        let tokens = TokenCounts(LLMUsage(inputTokens: 10, outputTokens: 20, reasoningTokens: 5, cacheReadTokens: 7, cacheWriteTokens: 3))
        #expect(tokens == TokenCounts(input: 10, output: 25, cacheRead: 7, cacheWrite5m: 3, thinking: 5))
        #expect(tokens.total == 45, "thinking must not be counted twice")
    }

    @Test("the built-in table prices a dated model id by its longest prefix")
    func prefixLookup() {
        let table = PricingTable.builtin
        #expect(table.price(for: "claude-sonnet-5-5-20261101") == ModelPrice(input: 2, output: 10, cacheRead: 0.10))
        #expect(table.price(for: "claude-opus-5-5") == ModelPrice(input: 4, output: 20, cacheRead: 0.20))
        #expect(table.price(for: "claude-mythos-5-1") == ModelPrice(input: 10, output: 50))
        // 1M input at $2 + 1M output at $10.
        #expect(abs(table.cost(model: "claude-sonnet-5-5", tokens: TokenCounts(input: 1_000_000, output: 1_000_000)) - 12) < 1e-9)
    }

    @Test("init(contentsOf:) throws on a bad file instead of falling back to stale prices")
    func strictLoad() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bad-pricing-\(UUID()).json")
        try Data("{not json".utf8).write(to: url)
        #expect(throws: (any Error).self) { _ = try PricingTable(contentsOf: url) }
        #expect(PricingTable.load(from: url) == .builtin)
    }

    @Test("a cache-read token is priced at the cache rate through cost(of:)")
    func cacheReadPriced() {
        let p = TableProvider(identifier: "a", model: "claude-sonnet-5-5")
        // 1000 in * $2 + 500 billed out * $10 + 2000 cache reads * $0.10, per 1M.
        let dollarsPerMillion: Double = 1_000 * 2.0 + 500 * 10.0 + 2_000 * 0.10
        let expected = dollarsPerMillion / 1_000_000
        #expect(abs(p.cost(of: p.usage) - expected) < 1e-12)
    }

    @Test("the audit log attributes each paid call to its feature and model")
    func attribution() async throws {
        let logger = CostAuditLogger()
        let gateway = LLMGateway(
            cascade: TieredCascade(tiers: [CascadeTier(provider: TableProvider(identifier: "anthropic", model: "claude-haiku-5-5"))]),
            budget: BudgetEnforcer(identifiedDailyCapUSD: 10, anonymousDailyCapUSD: 1, store: InMemoryBudgetStore()),
            auditLogger: logger
        )
        _ = try await gateway.complete(LLMRequest(prompt: "a", taskType: "search"))
        _ = try await gateway.complete(LLMRequest(prompt: "b", taskType: "search"))
        _ = try await gateway.complete(LLMRequest(prompt: "c", taskType: "summarize"))
        let byFeature = await logger.costByFeature()
        let unit = TableProvider(identifier: "x", model: "claude-haiku-5-5").cost(of: TableProvider(identifier: "x", model: "claude-haiku-5-5").usage)
        #expect(abs((byFeature["search"] ?? 0) - 2 * unit) < 1e-12)
        #expect(abs((byFeature["summarize"] ?? 0) - unit) < 1e-12)
        #expect(await logger.costByModel().keys.sorted() == ["claude-haiku-5-5-20261101"])
        let entry = try #require(await logger.drainPending().first)
        #expect(entry.provider == "anthropic")
        #expect(entry.inputTokens == 1_000)
        #expect(entry.outputTokens == 500)
    }

    @Test("concurrent calls cannot pass a per-feature cap that fits only some of them")
    func featureCapUnderConcurrency() async throws {
        // Each call reserves the estimate (prompt/4 input, 256 output) at haiku prices.
        let provider = TableProvider(identifier: "p", model: "claude-haiku-5-5", usage: LLMUsage(inputTokens: 0, outputTokens: 256), delay: 0.02)
        let estimate = provider.estimatedCostUSD(inputTokens: 0, outputTokens: 256)
        let gateway = LLMGateway(
            cascade: TieredCascade(tiers: [CascadeTier(provider: provider)]),
            budget: BudgetEnforcer(identifiedDailyCapUSD: 10, anonymousDailyCapUSD: 1, store: InMemoryBudgetStore()),
            featureDailyCapsUSD: ["vision": estimate * 3.5]
        )
        let results = await withTaskGroup(of: Bool.self) { group in
            for _ in 0..<10 {
                group.addTask { (try? await gateway.complete(LLMRequest(prompt: "", taskType: "vision"))) != nil }
            }
            return await group.reduce(into: [Bool]()) { $0.append($1) }
        }
        #expect(results.filter { $0 }.count == 3)
        // Other features are not limited by the vision cap.
        _ = try await gateway.complete(LLMRequest(prompt: "", taskType: "chat"))
    }

    @Test("a feature cap refusal names the feature")
    func featureCapError() async {
        let gateway = LLMGateway(
            cascade: TieredCascade(tiers: [CascadeTier(provider: TableProvider(identifier: "p", model: "claude-opus-5-5"))]),
            budget: BudgetEnforcer(identifiedDailyCapUSD: 10, anonymousDailyCapUSD: 1, store: InMemoryBudgetStore()),
            featureDailyCapsUSD: ["vision": 0]
        )
        await #expect(throws: LLMGatewayError.gateDenied(reason: "featureBudgetExceeded:vision")) {
            _ = try await gateway.complete(LLMRequest(prompt: "x", taskType: "vision"))
        }
    }

    @Test("with hedging on, the hold covers the two most expensive tiers")
    func hedgedHold() async throws {
        let cheap = TableProvider(identifier: "cheap", model: "claude-haiku-5-5")
        let pricey = TableProvider(identifier: "pricey", model: "claude-opus-5-5")
        let single = pricey.estimatedCostUSD(inputTokens: 0, outputTokens: 256)
        let both = single + cheap.estimatedCostUSD(inputTokens: 0, outputTokens: 256)
        // A cap between the single-tier and two-tier hold refuses a hedged call.
        let budget = BudgetEnforcer(identifiedDailyCapUSD: (single + both) / 2, anonymousDailyCapUSD: 0, store: InMemoryBudgetStore())
        let hedged = LLMGateway(cascade: TieredCascade(tiers: [CascadeTier(provider: cheap), CascadeTier(provider: pricey)], hedgeAfter: 1), budget: budget)
        await #expect(throws: LLMGatewayError.gateDenied(reason: "dailyBudgetExceeded")) {
            _ = try await hedged.complete(LLMRequest(prompt: ""))
        }
        let plain = LLMGateway(cascade: TieredCascade(tiers: [CascadeTier(provider: cheap), CascadeTier(provider: pricey)]), budget: budget)
        _ = try await plain.complete(LLMRequest(prompt: ""))
    }

    @Test("requests with different system prompts do not share cached answers")
    func systemPromptInCacheScope() async throws {
        struct OneVector: EmbeddingProvider {
            let modelIdentifier = "one"
            func embed(_ text: String) async -> [Float] { [1, 0] }
        }
        let logger = CostAuditLogger()
        let gateway = LLMGateway(
            cascade: TieredCascade(tiers: [CascadeTier(provider: TableProvider(identifier: "p", model: "claude-haiku-5-5"))]),
            budget: BudgetEnforcer(identifiedDailyCapUSD: 10, anonymousDailyCapUSD: 1, store: InMemoryBudgetStore()),
            semanticCache: SemanticCache(embeddingProvider: OneVector()),
            auditLogger: logger
        )
        _ = try await gateway.complete(LLMRequest(prompt: "q", system: "Answer in French."))
        _ = try await gateway.complete(LLMRequest(prompt: "q", system: "Answer in German."))
        _ = try await gateway.complete(LLMRequest(prompt: "q", system: "Answer in German."))
        let sources = await logger.drainPending().map(\.source)
        #expect(sources == [.provider, .provider, .semanticCache])
    }
}
