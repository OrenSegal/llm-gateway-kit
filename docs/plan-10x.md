# Plan: from mock demo to measured kit

Date: 2026-12-05. This plan records what changed in the kit and why. Each item has the measure that shows it is done.

## Starting point

On 2026-12-05 the kit had these properties:

- It had no network code. Every test and the demo used mock providers (README, "Limitations").
- It had no measured result. The README table came from a scripted 22-request test with toy prices (`Tests/LLMGatewayKitTests/TraceReplayTests.swift`).
- Seven fixes were missing from `main`. GitHub shows PRs #10 to #16 as merged on 2026-11-12. Their commits are not in `git log origin/main`. The old merge commit of PR #13 (`a9e047c`) still holds six of them.
- `swift test` on `main` ran 53 tests. All passed (Linux, Swift 6.1.3, this session).

## Where the kit fits

| Option | Where it runs | What it gives | What a Swift app developer still needs |
|---|---|---|---|
| LiteLLM | Your server (Python proxy) | Retries, fallbacks, budgets per key, team and user | A server to run, and a network hop on each call |
| Portkey | Hosted gateway, or self-hosted | Fallbacks, retries, circuit breakers, budgets, traces | A third party in the request path, or a server to run |
| OpenRouter | Hosted marketplace | One API for many models, provider fallback, credit limits | A third party that bills each token |
| SwiftAI (mi12labs) | In the app | One API over Apple's on-device model, OpenAI and MLX, with cloud fallback | No breaker, budget or cost data in the sources found |
| Firebase AI Logic hybrid | In the app | On-device first, cloud fallback | Firebase; no budget or breaker in the sources found |

Sources: web search on 2026-12-05 (vendor comparison posts on dev.to, merge.dev, truefoundry.com, requesty.ai; the SwiftAI GitHub page; Firebase documentation). The posts are partly written by vendors. The kit does not depend on any of these claims.

The gap: the search found no Swift package that puts cost and reliability policy in the app itself. That policy is a breaker per provider, a cascade with hedging, a daily cap that holds under concurrency, and cost per feature. In the app, the policy needs no server and adds no network hop. It also keeps working when your own backend is down.

## The five changes

The order is value divided by effort, highest first.

### 1. Put the lost fixes back, and fix two more races

- **Why.** A gateway that drops correctness fixes is not safe to use. This change is small and has a high value.
- **What.**
  - Re-apply PRs #10, #11, #12, #13, #15 and #16 from `a9e047c`. PR #14 (micro-dollar store) stays out. It did not compile (`CLAUDE.md`, "Gates").
  - A cancelled half-open probe kept the probe for one more `recoveryInterval`. During that time the provider got no traffic. Now the cancelled caller gives back its own probe.
  - Per-feature budget caps were check-then-record. A burst could pass them. Now they reserve in one atomic step, as the main cap does.
  - With hedging on, one call can pay two tiers. Now the hold covers the two most expensive tiers.
- **Measure.** One test for each fix. The tests pass on Linux. CI on macOS has not run them (see "Unverified" below).

### 2. Real providers

- **Why.** Without a real adapter, every user writes the same HTTP code. The breaker and the budget then depend on code that nobody tested.
- **What.** `AnthropicProvider` (Messages API) and `OpenAICompatibleProvider` (Chat Completions). The second one also serves OpenRouter, Ollama, LM Studio and vLLM. Both providers have streaming, typed errors that give advice, cache-token pricing, and refusal handling. `RetryingProvider` adds full-jitter backoff and obeys `Retry-After`.
- **Measure.** Fixture tests check the request shape, the response mapping, the errors, streaming and retries. The tests make no network calls. The adapters have not run against a live API, because the session has no keys.

### 3. A fault-injection benchmark, plus hedging and timeouts

- **Why.** A reviewer asks for one number. Before this change, the kit had none.
- **What.** `LLMGatewayBench` replays a latency and error trace through five setups in virtual time. The trace is in a CSV file. The setups are: a single provider, retries, a cascade, a cascade with a breaker, and a cascade with a breaker and hedging. The model uses the library's own breaker state machine (`CircuitBreakerCore`) and `RetryPolicy`. A test runs scripted scenarios through the real `TieredCascade` and through the model, and compares the results. `RecordingProvider` records your own production trace in the same CSV format.
- **Measure.** One headline row in the README with its command and n. The spread over 20 seeds shows that one lucky draw does not make the result.

### 4. Cost accounting

- **Why.** "What did feature X cost yesterday?" is the first question after launch.
- **What.** Land the `LLMPricing` library (price table with a source and a date for each vendor). Each audit entry carries feature, provider, model and tokens. `costByFeature()` and `costByModel()` add them up. Per-feature daily caps reserve atomically.
- **Measure.** Tests for the prices, the attribution, and the feature caps under 10 concurrent calls.

### 5. Developer experience

- **Why.** A kit that takes 40 lines to set up does not get used.
- **What.** `LLMGateway(tiers:dailyBudgetUSD:)` sets up retries, timeouts and breakers in one call. Each error type has a `LocalizedError` text that tells you what to do. A test compiles every README code block.
- **Measure.** The quickstart is 10 lines. `ReadmeExampleTests` fails if a README line is not compiled.

## The pricing branch and Tokemeter

```mermaid
flowchart LR
    A[feat/hard-cap<br/>e1149ba, 88b36d6] --> B[feat/llm-pricing<br/>85eb9c2]
    O[old main history<br/>before the rewrite] --> A
    B -.Pricing.swift only.-> L[LLMPricing on this branch]
    T[tokemeter<br/>land/feat/llm-pricing<br/>884e2dc] -.depends on.-> B
    T -.should depend on.-> L
```

Facts, from `git log` and `git diff` in this session:

- `feat/llm-pricing` is 11 commits ahead of `main` and 30 behind. It sits on old history from before `main` was rewritten. Its merge base with `main` is `409aa0b`.
- 8 of the 11 commits are old copies of work that `main` already has (pre-rewrite hashes). 2 are `feat/hard-cap` (`e1149ba`, `88b36d6`), which is a second design of the budget reservation (reserve, commit, release, with a TTL). `main` has had its own reservation since 0.2.0 (`a842e5e` on `main`). The last commit (`85eb9c2`) adds `Sources/LLMPricing/Pricing.swift`.
- Tokemeter's `land/feat/llm-pricing` (`884e2dc`) deletes its own copy of the price table and imports `LLMPricing` from `../llm-gateway-kit`. Its CI clones `feat/llm-pricing` until a release exists.
- The model prices in Tokemeter's `main` and in `85eb9c2` are the same. Only comments, the file that holds `TokenCounts`, and Tokemeter's `cost(of: UsageEvent)` are different.

Recommendation:

1. Land `LLMPricing` from this branch. It takes only `Pricing.swift` from `85eb9c2`, without `feat/hard-cap`. It also adds source dates, `claude-mythos-5-1` and a strict loader.
2. Tag a release of this kit after CI passes on `main`. Then point Tokemeter's `Package.swift` at the tag by URL, and remove the clone step from Tokemeter's CI.
3. Then retire `feat/llm-pricing` and `feat/hard-cap`. Do not merge them: they would bring back the old history and a second reservation design. This plan does not delete any remote branch.

## Unverified

- macOS. CI runs only on pushes to `main` and on pull requests to `main` (`.github/workflows/ci.yml`). A push to this branch starts no CI run. The Darwin-only path of `URLSessionTransport.lines` (live streaming with `URLSession.bytes`) has not been compiled.
- Live APIs. No call was made with a real key.
- The benchmark trace is synthetic. Its parameters are in `Sources/GatewayBenchCore/Scenario.swift`. The numbers show what each mechanism does under that trace. They do not predict your traffic. To measure your traffic, record a trace with `RecordingProvider` and run the benchmark on it.
