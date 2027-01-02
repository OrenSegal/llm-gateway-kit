import Foundation
import Testing
@testable import LLMGatewayKit

/// Answers as a model whose id differs from the provider's `identifier`.
private struct AliasedProvider: LLMProvider {
    let identifier = "anthropic"
    func estimatedCostUSD(inputTokens: Int, outputTokens: Int) -> Double { 0.01 }
    func send(_ request: LLMRequest) async throws -> LLMResponse {
        LLMResponse(text: "ok", usage: LLMUsage(inputTokens: 1_000, outputTokens: 400, reasoningTokens: 100), modelID: "claude-sonnet-5-5-20261101")
    }
}

@Suite("Pricing")
struct PricingTests {
    @Test("LLMUsage reasoning moves inside TokenCounts output and is noted as thinking")
    func usageConversion() {
        let tokens = TokenCounts(LLMUsage(inputTokens: 10, outputTokens: 20, reasoningTokens: 5))
        #expect(tokens == TokenCounts(input: 10, output: 25, thinking: 5))
        #expect(tokens.total == 35, "thinking must not be counted twice")
    }

    @Test("the gateway prices a response by its model id when given a table")
    func gatewayPricesByModelID() async throws {
        let table = PricingTable(models: ["claude-sonnet-5-5": ModelPrice(input: 2, output: 10)], fallback: ModelPrice(input: 100, output: 100))
        let budget = BudgetEnforcer(identifiedDailyCapUSD: 5.0, anonymousDailyCapUSD: 0.1, store: InMemoryBudgetStore())
        let gateway = LLMGateway(
            cascade: TieredCascade(tiers: [CascadeTier(provider: AliasedProvider())]),
            budget: budget,
            pricing: table
        )

        _ = try await gateway.complete(LLMRequest(prompt: "hello"))

        // Prefix match on the dated id: 1,000 input at $2/M plus 500 output (400 + 100 reasoning) at $10/M.
        let expected = (1_000 * 2.0 + 500 * 10.0) / 1_000_000
        #expect(abs(await budget.dailyUsageUSD(isAnonymous: false) - expected) < 1e-12)
        #expect(await gateway.auditLog.drainPending().map(\.costUSD) == [await budget.dailyUsageUSD(isAnonymous: false)])
    }

    private let table = PricingTable.builtin
    private let million = TokenCounts(input: 1_000_000, output: 1_000_000, cacheRead: 1_000_000)

    // Prices read 2026-12-31 from platform.claude.com/docs/en/about-claude/pricing.
    // Dollars for 1M input + 1M output + 1M cache-read tokens.
    private static let claudePricesPerMillion: [(String, Double)] = [
        ("claude-opus-5-6", 24.20),
        ("claude-sonnet-5-6", 12.10),
        ("claude-opus-5-5", 24.20),
        ("claude-opus-5", 30.50),
        ("claude-sonnet-5", 12.20),
        ("claude-fable-5-2", 48.20),
        ("claude-fable-5-1", 60.25),
        ("claude-mythos-5-1", 60.25),
        ("claude-mythos-5", 61.00),
        ("claude-opus-4-8", 30.50),
        ("claude-opus-4-1", 91.50),
        ("claude-sonnet-4-6", 18.30),
        ("claude-haiku-4-5", 6.10),
    ]

    @Test("Claude prices match the official page", arguments: claudePricesPerMillion)
    func claudePrices(model: String, dollars: Double) {
        #expect(abs(table.cost(model: model, tokens: million) - dollars) < 1e-9)
    }

    @Test("Haiku 5.5 costs five times more only when the prompt is over 100,000 tokens")
    func haikuLongPrompt() {
        let base = (100_000 * 0.10 + 1_000 * 0.50) / 1_000_000
        #expect(abs(table.cost(model: "claude-haiku-5-5", tokens: TokenCounts(input: 100_000, output: 1_000)) - base) < 1e-12)

        let over = (100_001 * 0.50 + 1_000 * 2.50) / 1_000_000
        #expect(abs(table.cost(model: "claude-haiku-5-5", tokens: TokenCounts(input: 100_001, output: 1_000)) - over) < 1e-12)

        // Cache reads and writes count toward the prompt length.
        let cached = TokenCounts(input: 1, cacheRead: 60_000, cacheWrite5m: 40_000)
        let cachedCost = (1 * 0.50 + 60_000 * 0.05 + 40_000 * 0.625) / 1_000_000
        #expect(abs(table.cost(model: "claude-haiku-5-5", tokens: cached) - cachedCost) < 1e-12)
    }

    @Test("long-prompt prices are per request, so summed counts must not be priced as one")
    func longPromptIsPerRequest() {
        let one = TokenCounts(input: 60_000)
        let each = table.cost(model: "claude-haiku-5-5", tokens: one) * 2
        #expect(abs(table.cost(model: "claude-haiku-5-5", tokens: one + one) - each * 5) < 1e-12)
    }

    @Test("OpenAI long context is 2x input and 1.5x output above 272,000 tokens")
    func openAILongContext() {
        let tokens = TokenCounts(input: 272_001, output: 1_000)
        let expected = (272_001 * 10.0 + 1_000 * 45.0) / 1_000_000
        #expect(abs(table.cost(model: "gpt-5.6-sol", tokens: tokens) - expected) < 1e-12)
    }

    // Ids from the supported-models list of the prompt caching page, 2026-12-31.
    // `claude-mythos-preview` is left out: the pricing page has no row for it.
    @Test("every current Claude model id has its own price", arguments: [
        "claude-fable-5-2", "claude-mythos-5-2", "claude-fable-5-1", "claude-mythos-5-1",
        "claude-fable-5", "claude-mythos-5", "claude-opus-5-6", "claude-opus-5-5", "claude-opus-5",
        "claude-sonnet-5-6", "claude-sonnet-5-5", "claude-sonnet-5", "claude-haiku-5-5",
        "claude-haiku-4-5-20251001", "claude-opus-4-8", "claude-opus-4-7", "claude-opus-4-6",
        "claude-sonnet-4-6", "claude-opus-4-5-20251101",
    ])
    func currentModelsAreKnown(model: String) {
        #expect(table.knownPrice(for: model) != nil)
    }

    @Test("a newer version or variant never takes an older model's price")
    func noSilentFallbackToOlderModel() {
        // Needs no edit when a model ships: the next version of every row must be unknown.
        for key in table.models.keys {
            for next in ["\(key)-9", "\(key).9", "\(key)-pro", "\(key)-9-20270101"] where table.models[next] == nil {
                #expect(table.knownPrice(for: next) == nil, "\(next) took the price of \(key)")
            }
        }
        #expect(table.price(for: "claude-opus-5-7") == table.fallback)
        // A version number plus a short date is not a snapshot date.
        #expect(table.knownPrice(for: "claude-opus-4-10-202611") == nil)
    }

    @Test("a snapshot date after a known id keeps that id's price")
    func datedIdsResolve() {
        #expect(table.knownPrice(for: "claude-opus-4-5@20251101") == table.models["claude-opus-4-5"])
        #expect(table.knownPrice(for: "claude-opus-4-1-20250805") == table.models["claude-opus-4-1"])
        #expect(table.knownPrice(for: "gpt-5.5-2026-04-23") == table.models["gpt-5.5"])
    }

    @Test("a table saved before long-prompt prices still loads")
    func loadFromFile() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pricing-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: url) }
        let old = #"{"models":{"m":{"input":1,"output":2}},"fallback":{"input":3,"output":4},"cacheReadMultiplier":0.1,"cacheWrite5mMultiplier":1.25,"cacheWrite1hMultiplier":2}"#
        try Data(old.utf8).write(to: url)
        #expect(PricingTable.load(from: url).models["m"] == ModelPrice(input: 1, output: 2))
    }
}
