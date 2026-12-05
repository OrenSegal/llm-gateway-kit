import Foundation

/// The orchestrator that ties the three pillars together: cache lookup →
/// gate chain → budget-checked, circuit-broken tiered provider cascade →
/// cost recording → cache store. The gate chain runs only on a cache miss,
/// so a denying gate does not stop a cached answer. This is the type most apps only ever need
/// to touch directly.
///
/// Request flow for `complete(_:isAnonymous:)`:
///   1. Check the semantic cache. A hit returns immediately with no provider
///      call and no spend.
///   2. On a miss, run the gate chain. Any denial short-circuits with `.gateDenied`.
///   3. Reserve the estimated cost against the budget. If that would cross the
///      cap, the call is refused with `.gateDenied`.
///   4. Run the tiered provider cascade (which owns its own circuit breakers),
///      recording the real cost of every provider call that returns a response.
///   5. Release the reservation, store the response in the cache.
///
/// `completeVision(_:isAnonymous:)` follows the same shape but checks the
/// vision (perceptual-hash) cache instead of the semantic cache.
public final class LLMGateway: @unchecked Sendable {
    private let gate: any LLMGate
    private let semanticCache: SemanticCache?
    private let visionCache: VisionCache?
    private let cascade: TieredCascade
    private let budget: BudgetEnforcer
    private let auditLogger: CostAuditLogger
    private let featureDailyCapsUSD: [String: Double]

    /// - Parameter featureDailyCapsUSD: Optional daily caps per feature, keyed
    ///   by `LLMRequest.taskType`. A call reserves against its feature's cap
    ///   and the caller's cap in the same way, so a burst cannot pass either.
    public init(
        cascade: TieredCascade,
        budget: BudgetEnforcer,
        gate: (any LLMGate)? = nil,
        semanticCache: SemanticCache? = nil,
        visionCache: VisionCache? = nil,
        auditLogger: CostAuditLogger = CostAuditLogger(),
        featureDailyCapsUSD: [String: Double] = [:]
    ) {
        self.featureDailyCapsUSD = featureDailyCapsUSD
        self.cascade = cascade
        self.budget = budget
        self.gate = gate ?? CompositeLLMGate(gates: [])
        self.semanticCache = semanticCache
        self.visionCache = visionCache
        self.auditLogger = auditLogger
    }

    /// The short way in: tiers in order (cheapest first), one daily budget.
    /// Each provider gets retries with jitter, every attempt gets a timeout,
    /// and each tier gets its own circuit breaker.
    ///
    /// ```swift
    /// let gateway = LLMGateway(
    ///     tiers: [AnthropicProvider(model: "claude-haiku-5-5", apiKey: key),
    ///             OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: otherKey)],
    ///     dailyBudgetUSD: 1.00
    /// )
    /// let answer = try await gateway.complete("What should I cook tonight?")
    /// ```
    ///
    /// - Parameters:
    ///   - anonymousDailyBudgetUSD: Cap for `isAnonymous` calls. Defaults to a tenth of `dailyBudgetUSD`.
    ///   - hedgeAfter: Seconds before the next tier also starts. `nil` (default) disables hedging.
    ///   - store: Where spend is kept. Defaults to `UserDefaultsBudgetStore.shared`.
    public convenience init(
        tiers providers: [any LLMProvider],
        dailyBudgetUSD: Double,
        anonymousDailyBudgetUSD: Double? = nil,
        retries: RetryPolicy = RetryPolicy(),
        attemptTimeout: TimeInterval = 30,
        hedgeAfter: TimeInterval? = nil,
        semanticCache: SemanticCache? = nil,
        featureDailyCapsUSD: [String: Double] = [:],
        store: BudgetStore = UserDefaultsBudgetStore.shared
    ) {
        let tiers = providers.map { provider in
            CascadeTier(provider: retries.maxAttempts > 1 ? provider.retrying(retries) : provider)
        }
        self.init(
            cascade: TieredCascade(tiers: tiers, attemptTimeout: attemptTimeout, hedgeAfter: hedgeAfter),
            budget: BudgetEnforcer(
                identifiedDailyCapUSD: dailyBudgetUSD,
                anonymousDailyCapUSD: anonymousDailyBudgetUSD ?? dailyBudgetUSD / 10,
                store: store
            ),
            semanticCache: semanticCache,
            featureDailyCapsUSD: featureDailyCapsUSD
        )
    }

    /// `complete` for a plain prompt. `feature` becomes the request's `taskType`.
    public func complete(_ prompt: String, feature: String = "default", isAnonymous: Bool = false) async throws -> LLMResponse {
        try await complete(LLMRequest(prompt: prompt, taskType: feature), isAnonymous: isAnonymous)
    }

    /// Text completion. Cheapest-first: cache, then budget-gated provider cascade.
    /// A request with an image goes through `completeVision`, because the text
    /// cache can't see the image.
    public func complete(_ request: LLMRequest, isAnonymous: Bool = false) async throws -> LLMResponse {
        if request.image != nil {
            return try await completeVision(request, isAnonymous: isAnonymous)
        }

        let scope = cacheScope(for: request)
        let lookup = await semanticCache?.lookupKeepingEmbedding(prompt: request.prompt, scope: scope)
        if let cached = lookup?.response {
            await auditLogger.log(CostAuditLogger.Entry(source: .semanticCache, costUSD: 0, feature: request.taskType))
            return LLMResponse(text: cached, usage: LLMUsage(inputTokens: 0, outputTokens: 0), modelID: "cache")
        }

        let estimatedCost = estimate(inputTokens: request.prompt.count / 4, outputTokens: request.maxOutputTokens ?? 256)
        let response = try await sendWithinBudget(request, estimatedCost: estimatedCost, isAnonymous: isAnonymous)
        if let semanticCache, let lookup {
            await semanticCache.store(prompt: request.prompt, response: response.text, scope: scope, embedding: lookup.embedding)
        }
        return response
    }

    /// Vision completion. Same shape as `complete`, keyed on image perceptual
    /// hash and the prompt instead of prompt embedding.
    public func completeVision(_ request: LLMRequest, isAnonymous: Bool = false) async throws -> LLMResponse {
        guard let image = request.image else {
            return try await complete(request, isAnonymous: isAnonymous)
        }

        let scope = cacheScope(for: request)
        if let visionCache, let cached = await visionCache.lookup(image: image, prompt: request.prompt, taskType: scope) {
            await auditLogger.log(CostAuditLogger.Entry(source: .visionCache, costUSD: 0, feature: request.taskType))
            return LLMResponse(text: cached, usage: LLMUsage(inputTokens: 0, outputTokens: 0), modelID: "cache")
        }

        let estimatedCost = estimate(inputTokens: 1_300, outputTokens: request.maxOutputTokens ?? 400)
        let response = try await sendWithinBudget(request, estimatedCost: estimatedCost, isAnonymous: isAnonymous)
        if let visionCache {
            await visionCache.store(image: image, prompt: request.prompt, response: response.text, taskType: scope)
        }
        return response
    }

    private func sendWithinBudget(_ request: LLMRequest, estimatedCost: Double, isAnonymous: Bool) async throws -> LLMResponse {
        let decision = await gate.evaluate(context: LLMGateContext(isAnonymous: isAnonymous, estimatedCostUSD: estimatedCost))
        guard decision.isAllowed else {
            if case .deny(_, let reason) = decision {
                throw LLMGatewayError.gateDenied(reason: reason)
            }
            throw LLMGatewayError.gateDenied(reason: "unknown")
        }
        guard let reservation = await budget.reserve(estimatedCostUSD: estimatedCost, isAnonymous: isAnonymous) else {
            throw LLMGatewayError.gateDenied(reason: "dailyBudgetExceeded")
        }
        let feature = request.taskType
        let featureCap = featureDailyCapsUSD[feature]
        var featureReservation: BudgetEnforcer.Reservation?
        if let featureCap {
            featureReservation = await budget.reserve(estimatedCostUSD: estimatedCost, scope: feature, capUSD: featureCap)
            if featureReservation == nil {
                await budget.release(reservation)
                throw LLMGatewayError.gateDenied(reason: "featureBudgetExceeded:\(feature)")
            }
        }
        let releaseHolds = { [budget] in
            await budget.release(reservation)
            if let featureReservation { await budget.release(featureReservation) }
        }

        do {
            let response = try await cascade.send(request, onCharge: { [budget, auditLogger] charge in
            await budget.record(actualCostUSD: charge.costUSD, isAnonymous: isAnonymous)
            if featureCap != nil { await budget.record(actualCostUSD: charge.costUSD, scope: feature) }
            await auditLogger.log(CostAuditLogger.Entry(
                source: .provider, costUSD: charge.costUSD, feature: feature, provider: charge.provider,
                modelID: charge.modelID, inputTokens: charge.usage.inputTokens, outputTokens: charge.usage.billedOutputTokens
            ))
            })
            await releaseHolds()
            return response
        } catch {
            await releaseHolds()
            throw error
        }
    }

    /// Priced at the most expensive tier, because a failure or an open breaker
    /// on a cheaper tier sends the call there. Pricing the hold at the first
    /// tier let a burst during failover spend several times the cap. With
    /// hedging on, one call can pay two tiers, so the hold is the sum of the
    /// two most expensive.
    private func estimate(inputTokens: Int, outputTokens: Int) -> Double {
        let prices = cascade.tiers.map { $0.provider.estimatedCostUSD(inputTokens: inputTokens, outputTokens: outputTokens) }.sorted(by: >)
        return cascade.hedgeAfter == nil ? (prices.first ?? 0) : prices.prefix(2).reduce(0, +)
    }

    /// Everything besides the prompt and image that changes the answer. The
    /// cascade's tiers stand in for the model, since which tier answers isn't
    /// known until after the lookup. `description` quotes the strings, so
    /// different values can't join into the same scope.
    private func cacheScope(for request: LLMRequest) -> String {
        [
            cascade.tiers.map(\.provider.identifier), [request.taskType],
            [request.maxOutputTokens.map(String.init) ?? "default"], [request.system ?? ""],
        ].description
    }

    public var auditLog: CostAuditLogger { auditLogger }
}
