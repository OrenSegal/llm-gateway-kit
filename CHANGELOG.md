# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

Planned as 0.3.0. See `docs/plan-10x.md`.

### Added

- `AnthropicProvider` (Messages API, `anthropic-version` 2026-10-21) and `OpenAICompatibleProvider` (Chat Completions; OpenAI, OpenRouter, Ollama, LM Studio, vLLM). Both stream, price cache tokens, and map refusals and vendor errors.
- `HTTPTransport` and `URLSessionTransport`: the network seam. Works on Linux through FoundationNetworking.
- `ProviderError`: typed errors with advice per status, and `isRetryable`.
- `RetryPolicy` and `RetryingProvider` (`provider.retrying()`): backoff with full jitter; obeys `Retry-After`, `retry-after-ms` and HTTP-date values; stops when the server asks for a wait longer than `maxRetryAfter`.
- `TieredCascade(attemptTimeout:hedgeAfter:fallbackToLowConfidence:clock:)`, `send(onEvent:onCharge:)`, `CascadeEvent`, `ProviderCharge`.
- `CircuitBreakerCore`, `CircuitBreaker.acquire()` and `releaseProbe(_:)`; `GatewayClock` and `SystemClock`.
- `LLMPricing` library product: `PricingTable` (with `builtinSources` and a throwing `init(contentsOf:)`), `ModelPrice`, `TokenCounts`.
- `LLMUsage.cacheReadTokens` and `cacheWriteTokens`; `LLMProvider.cost(of:)` with a default.
- `LLMRequest.system` and `imageMediaType`.
- `CostAuditLogger.Entry` carries feature, provider, model id and tokens; `costByFeature()` and `costByModel()`.
- `BudgetEnforcer.reserve(estimatedCostUSD:scope:capUSD:)` and `LLMGateway(featureDailyCapsUSD:)`.
- `LLMGateway(tiers:dailyBudgetUSD:...)` and `complete(_:feature:isAnonymous:)`.
- `LLMGatewayBench` and `GatewayBenchCore`: fault-injection benchmark in virtual time. `TraceRecorder` and `RecordingProvider` record your own trace.
- `ReadmeExampleTests`: compiles every Swift block in the README.
- `docs/plan-10x.md`; decisions 6 to 8 in `docs/decisions.md`.
- `DESIGN.md`: budget reservation, breaker states and cache keys in language-neutral pseudocode; now also retries, hedging and the benchmark model.
- README: a request-flow diagram, the benchmark table, and Limitations entries.

### Changed

- `LLMGatewayError` has a new case, `attemptTimedOut`, and conforms to `LocalizedError`. An exhaustive `switch` over it needs the new case.
- `CircuitBreaker.state` is a computed property over `CircuitBreakerCore`.
- With `hedgeAfter` set, `LLMGateway` holds the sum of the two most expensive tiers' estimates.
- The system prompt is part of the cache scope.
- CI: least-privilege `permissions`, job timeout, `actions/checkout` pinned to a commit sha; Dependabot now tracks GitHub Actions.

### Fixed

- PRs #10 to #13, #15 and #16 were shown as merged on 2026-11-12, but their commits were not on `main`. They are back:
  - `LLMGateway` reserves each call's estimate at the most expensive tier's price instead of the first tier's. Before, concurrent calls that failed over to a pricier tier could together spend several times the daily cap.
  - A cancelled call is not a provider failure and does not try the next tier.
  - An empty perceptual hash is a cache miss.
  - Enforcers share one default `UserDefaultsBudgetStore`; negative, NaN and infinite amounts are rejected.
  - A text request embeds its prompt once per cache miss.
- A cancelled half-open probe gave the probe back only after another `recoveryInterval`. It now gives it back at once.
- Per-feature caps can reserve, so a burst cannot pass them together.

## [0.2.0] - 2026-11-02

### Changed

- **Breaking:** `BudgetStore` requires `reserve(_:capUSD:forKey:)` and `release(_:forKey:)`. Custom stores must make `reserve` atomic.
- **Breaking:** `VisionCache.lookup` and `store` require a `prompt`.
- `LLMGateway` now enforces the budget it is given even when a custom gate chain leaves out `BudgetGate`.
- `CostAuditLogger` gets one `.provider` entry per paid provider call, so an escalated call logs more than one and a call that paid and then threw is logged too.
- `complete` sends a request with an image through `completeVision` instead of the text cache.

### Added

- `BudgetEnforcer.reserve(estimatedCostUSD:isAnonymous:)` and `release(_:)`.
- `TieredCascade.send(_:onSpend:)`, which reports the cost of each provider call.
- `SemanticCache` `scope` parameter on `lookup` and `store`, default empty.
- `CircuitBreaker.wouldAllowAttempt()`, a check that doesn't take the probe.

### Fixed

- Concurrent calls can no longer pass the daily cap together: `LLMGateway` reserves the estimate atomically before the request and releases it afterwards, on failure too.
- Recorded spend covers every provider call that returned a response, priced by the tier that made it. Before, an escalated call recorded only the last tier, a `modelID` different from the provider's `identifier` fell back to the first tier's price, and a call where every tier returned low confidence recorded nothing.
- The vision cache no longer answers a different question about the same image.
- `LLMGateway` no longer shares cached answers across task types, `maxOutputTokens` values or cascades with different tiers.
- `CircuitBreaker` allows exactly one half-open probe at a time. A probe that never reports stops blocking after `recoveryInterval`.

## [0.1.1] - 2026-10-26

### Added

- `TraceReplayTests`: a scripted 22-request trace through `LLMGateway` that pins cache hits, budget refusals and circuit-breaker failover. The README reports its counts.

### Fixed

- `SemanticCache.lookup` and `VisionCache.lookup` now treat entries older than `ttl` as misses. Before, expired entries were served until `evictExpired()` ran, which contradicted the `ttl` doc comments.

## [0.1.0] - 2026-09-28

### Added

- Initial release: `SemanticCache` (embedding-similarity text response cache),
  `VisionCache` (perceptual-hash image response cache), `CircuitBreaker` +
  `TieredCascade` (per-provider circuit breakers with confidence-based
  quality escalation), `BudgetEnforcer` (daily USD spend caps,
  identified/anonymous tiers, and arbitrary per-scope envelopes),
  `LLMGate`/`CompositeLLMGate` (composable pre-flight gate chain), and
  `LLMGateway` (the orchestrator tying all of the above together).
- `LLMGatewayKitDemo` executable target showing end-to-end setup.
- Unit test suite covering all core components.
