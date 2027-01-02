import Foundation

/// Token counts of one model request.
public struct TokenCounts: Codable, Sendable, Equatable {
    public var input: Int
    public var output: Int
    public var cacheRead: Int
    public var cacheWrite5m: Int
    public var cacheWrite1h: Int
    /// The part of `output` that is thinking. Not added to `total` a second time.
    public var thinking: Int

    public init(input: Int = 0, output: Int = 0, cacheRead: Int = 0, cacheWrite5m: Int = 0, cacheWrite1h: Int = 0, thinking: Int = 0) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.cacheWrite5m = cacheWrite5m
        self.cacheWrite1h = cacheWrite1h
        self.thinking = thinking
    }

    /// The tokens that the model received: new input, cache reads and cache writes.
    public var context: Int { input + cacheRead + cacheWrite5m + cacheWrite1h }

    public static let zero = TokenCounts()

    public var total: Int { context + output }

    public static func + (a: TokenCounts, b: TokenCounts) -> TokenCounts {
        TokenCounts(
            input: a.input + b.input,
            output: a.output + b.output,
            cacheRead: a.cacheRead + b.cacheRead,
            cacheWrite5m: a.cacheWrite5m + b.cacheWrite5m,
            cacheWrite1h: a.cacheWrite1h + b.cacheWrite1h,
            thinking: a.thinking + b.thinking
        )
    }

    public static func += (a: inout TokenCounts, b: TokenCounts) { a = a + b }
}

/// Higher prices for a request whose prompt (`TokenCounts.context`) is over `over` tokens.
/// Cache reads and writes scale with `inputMultiplier`.
public struct LongPromptRate: Codable, Sendable, Equatable {
    public var over: Int
    public var inputMultiplier: Double
    public var outputMultiplier: Double

    public init(over: Int, inputMultiplier: Double, outputMultiplier: Double) {
        self.over = over
        self.inputMultiplier = inputMultiplier
        self.outputMultiplier = outputMultiplier
    }
}

/// US dollars for each million tokens.
public struct ModelPrice: Codable, Sendable, Equatable {
    public var input: Double
    public var output: Double
    /// When `nil`, the table multiplier applies to `input`.
    public var cacheRead: Double?
    /// When `nil`, the model has one price for every prompt length.
    public var longPrompt: LongPromptRate?

    public init(input: Double, output: Double, cacheRead: Double? = nil, longPrompt: LongPromptRate? = nil) {
        self.input = input
        self.output = output
        self.cacheRead = cacheRead
        self.longPrompt = longPrompt
    }
}

/// API list prices for each model, with cache multipliers. `LLMGateway(pricing:)` uses it
/// to price each response by its model id.
public struct PricingTable: Codable, Sendable, Equatable {
    public var models: [String: ModelPrice]
    public var fallback: ModelPrice
    public var cacheReadMultiplier: Double
    public var cacheWrite5mMultiplier: Double
    public var cacheWrite1hMultiplier: Double

    public init(
        models: [String: ModelPrice], fallback: ModelPrice, cacheReadMultiplier: Double = 0.1,
        cacheWrite5mMultiplier: Double = 1.25, cacheWrite1hMultiplier: Double = 2.0
    ) {
        self.models = models
        self.fallback = fallback
        self.cacheReadMultiplier = cacheReadMultiplier
        self.cacheWrite5mMultiplier = cacheWrite5mMultiplier
        self.cacheWrite1hMultiplier = cacheWrite1hMultiplier
    }

    // OpenAI: above 272,000 input tokens the whole request pays 2x input and 1.5x output.
    private static let openAILong = LongPromptRate(over: 272_000, inputMultiplier: 2, outputMultiplier: 1.5)

    /// Standard list prices, read 2026-12-31. Override with `load(from:)`.
    /// Batch, fast mode, data residency and cloud platform prices are not modelled.
    public static let builtin = PricingTable(
        models: [
            // Anthropic first-party API. Sources, which agree:
            // https://platform.claude.com/docs/en/about-claude/pricing
            // https://platform.claude.com/docs/en/build-with-claude/prompt-caching
            "claude-fable-5-2": ModelPrice(input: 8, output: 40, cacheRead: 0.20),
            "claude-mythos-5-2": ModelPrice(input: 8, output: 40, cacheRead: 0.20),
            "claude-fable-5-1": ModelPrice(input: 10, output: 50, cacheRead: 0.25),
            "claude-mythos-5-1": ModelPrice(input: 10, output: 50, cacheRead: 0.25),
            "claude-fable-5": ModelPrice(input: 10, output: 50),
            "claude-mythos-5": ModelPrice(input: 10, output: 50),
            "claude-opus-5-6": ModelPrice(input: 4, output: 20, cacheRead: 0.20),
            "claude-opus-5-5": ModelPrice(input: 4, output: 20, cacheRead: 0.20),
            "claude-opus-5": ModelPrice(input: 5, output: 25),
            "claude-opus-4-8": ModelPrice(input: 5, output: 25),
            "claude-opus-4-7": ModelPrice(input: 5, output: 25),
            "claude-opus-4-6": ModelPrice(input: 5, output: 25),
            "claude-opus-4-5": ModelPrice(input: 5, output: 25),
            "claude-opus-4-1": ModelPrice(input: 15, output: 75),
            "claude-opus-4": ModelPrice(input: 15, output: 75),
            "claude-sonnet-5-6": ModelPrice(input: 2, output: 10, cacheRead: 0.10),
            "claude-sonnet-5-5": ModelPrice(input: 2, output: 10, cacheRead: 0.10),
            "claude-sonnet-5": ModelPrice(input: 2, output: 10),
            "claude-sonnet-4-6": ModelPrice(input: 3, output: 15),
            "claude-sonnet-4-5": ModelPrice(input: 3, output: 15),
            "claude-sonnet-4": ModelPrice(input: 3, output: 15),
            // Over 100,000 prompt tokens every price is 5x: $0.50 in, $2.50 out, $0.05 cache read.
            "claude-haiku-5-5": ModelPrice(
                input: 0.10, output: 0.50,
                longPrompt: LongPromptRate(over: 100_000, inputMultiplier: 5, outputMultiplier: 5)),
            "claude-haiku-4-5": ModelPrice(input: 1, output: 5),
            // OpenAI standard tier. Source: https://developers.openai.com/api/docs/pricing
            "gpt-6.3-astra": ModelPrice(input: 8, output: 40, cacheRead: 0.4, longPrompt: openAILong),
            "gpt-6.2-astra": ModelPrice(input: 8, output: 40, cacheRead: 0.4, longPrompt: openAILong),
            "gpt-6.2-sol": ModelPrice(input: 2, output: 10, cacheRead: 0.1, longPrompt: openAILong),
            "gpt-6.1-sol": ModelPrice(input: 2, output: 10, cacheRead: 0.1, longPrompt: openAILong),
            "gpt-6.1-terra": ModelPrice(input: 1, output: 5, cacheRead: 0.05, longPrompt: openAILong),
            "gpt-6-astra": ModelPrice(input: 10, output: 50, cacheRead: 1, longPrompt: openAILong),
            "gpt-6-sol": ModelPrice(input: 2, output: 10, cacheRead: 0.2, longPrompt: openAILong),
            "gpt-6-luna": ModelPrice(input: 0.1, output: 0.5, cacheRead: 0.01, longPrompt: openAILong),
            "gpt-5.6-sol": ModelPrice(input: 5, output: 30, cacheRead: 0.5, longPrompt: openAILong),
            "gpt-5.6-terra": ModelPrice(input: 2, output: 12, cacheRead: 0.2, longPrompt: openAILong),
            "gpt-5.6-luna": ModelPrice(input: 0.2, output: 1.2, cacheRead: 0.02, longPrompt: openAILong),
            "gpt-5.5": ModelPrice(input: 5, output: 30, cacheRead: 0.5, longPrompt: openAILong),
            // The pro models have no cached-input discount.
            "gpt-5.5-pro": ModelPrice(input: 30, output: 180, cacheRead: 30, longPrompt: openAILong),
            "gpt-5.4-pro": ModelPrice(input: 30, output: 180, cacheRead: 30, longPrompt: openAILong),
            "gpt-5.2-pro": ModelPrice(input: 21, output: 168, cacheRead: 21),
            "gpt-5.4": ModelPrice(input: 2.5, output: 15, cacheRead: 0.25, longPrompt: openAILong),
            "gpt-5.4-mini": ModelPrice(input: 0.75, output: 4.5, cacheRead: 0.075),
            "gpt-5.4-nano": ModelPrice(input: 0.2, output: 1.25, cacheRead: 0.02),
            "gpt-5.3-codex": ModelPrice(input: 1.75, output: 14, cacheRead: 0.175),
            "gpt-5.2": ModelPrice(input: 1.75, output: 14, cacheRead: 0.175),
            "gpt-5.1": ModelPrice(input: 1.25, output: 10, cacheRead: 0.125),
            // No longer on OpenAI's page. Kept as copied from the Orca price table
            // (github.com/stablyai/orca) on 2026-11-16, not verified.
            "gpt-5": ModelPrice(input: 1.25, output: 10, cacheRead: 0.125),
            "gpt-5.3": ModelPrice(input: 1.75, output: 14, cacheRead: 0.175),
        ],
        fallback: ModelPrice(input: 4, output: 20)
    )

    /// The price of an id the table knows: an exact key, or a key followed only by a
    /// snapshot date (`-20261101`, `@20251101`, `-2026-04-23`). `nil` for anything else,
    /// so a newer version (`claude-opus-5-7`) or variant (`gpt-5.4-pro`) never takes
    /// the price of the older model its id starts with.
    public func knownPrice(for model: String) -> ModelPrice? {
        if let exact = models[model] { return exact }
        let key = models.keys.filter { key in
            guard model.hasPrefix(key) else { return false }
            let rest = model.dropFirst(key.count)
            guard rest.first == "-" || rest.first == "@" else { return false }
            let parts = rest.dropFirst().split(separator: "-", omittingEmptySubsequences: false)
            return (parts.map(\.count) == [8] || parts.map(\.count) == [4, 2, 2])
                && parts.joined().allSatisfy { $0.isASCII && $0.isNumber }
        }.max { $0.count < $1.count }
        return key.flatMap { models[$0] }
    }

    /// `knownPrice(for:)`, or `fallback` for an id the table does not know.
    public func price(for model: String) -> ModelPrice {
        knownPrice(for: model) ?? fallback
    }

    private func readRate(_ p: ModelPrice) -> Double { p.cacheRead ?? p.input * cacheReadMultiplier }

    /// Dollars for one cache-read token of `model`, at its short-prompt price.
    public func readPrice(for model: String) -> Double {
        readRate(price(for: model)) / 1_000_000
    }

    /// Dollars for one input token of `model`, at its short-prompt price.
    public func inputPrice(for model: String) -> Double {
        price(for: model).input / 1_000_000
    }

    /// Cost in US dollars of one request. Long-prompt prices depend on the request's own
    /// prompt length, so price each request before adding `TokenCounts` together.
    public func cost(model: String, tokens: TokenCounts) -> Double {
        let p = price(for: model)
        let long = p.longPrompt.flatMap { tokens.context > $0.over ? $0 : nil }
        let inputSide =
            Double(tokens.input) * p.input
            + Double(tokens.cacheRead) * readRate(p)
            + Double(tokens.cacheWrite5m) * p.input * cacheWrite5mMultiplier
            + Double(tokens.cacheWrite1h) * p.input * cacheWrite1hMultiplier
        let outputSide = Double(tokens.output) * p.output
        return (inputSide * (long?.inputMultiplier ?? 1) + outputSide * (long?.outputMultiplier ?? 1)) / 1_000_000
    }

    /// The table in the JSON file at `url`, or `builtin` when the file is missing or does not decode.
    public static func load(from url: URL) -> PricingTable {
        guard let data = try? Data(contentsOf: url),
              let table = try? JSONDecoder().decode(PricingTable.self, from: data)
        else { return .builtin }
        return table
    }
}
