# LLM Gateway Kit

[![CI](https://github.com/OrenSegal/llm-gateway-kit/actions/workflows/ci.yml/badge.svg)](https://github.com/OrenSegal/llm-gateway-kit/actions/workflows/ci.yml) [![License: MIT](https://img.shields.io/badge/license-MIT-black)](LICENSE) [![Swift](https://img.shields.io/badge/swift-5.10%2B-orange)](Package.swift)

A Swift package that puts cost and reliability policy inside your app, between your code and the LLM providers. It needs no gateway server and adds no network hop. It uses Foundation only and has no dependencies.

**Measured result.** In a replayed 30-minute incident trace (n = 1,860 requests), a single provider answered 72.8% of requests within 5 s. The kit's cascade with breakers and hedging answered 99.3% within 5 s. It cost $0.67 per 1,000 answers, against $0.19 for the single provider. The trace is synthetic; see [Benchmark](#benchmark).

```bash
swift run -c release LLMGatewayBench
```

## What it does

- **Real providers.** `AnthropicProvider` (Messages API) and `OpenAICompatibleProvider` (Chat Completions: OpenAI, OpenRouter, Ollama, LM Studio, vLLM). Both stream, price cache tokens, and turn vendor errors into typed errors that tell you what to do.
- **Retries that respect the server.** Exponential backoff with full jitter. The retry obeys `Retry-After`. If the server asks for a long wait, the retry stops and the cascade moves to the next provider.
- **Cascade, breaker, hedge, timeout.** `TieredCascade` tries providers in order. Each provider has its own circuit breaker. `attemptTimeout` fails a stalled call. `hedgeAfter` starts the next provider when the current one is slow, and keeps the first answer.
- **Budgets that hold under concurrency.** `BudgetEnforcer` reserves the estimated cost before each call, in one atomic step. It has daily caps for signed-in callers, for anonymous callers and for each feature.
- **Cost per feature.** `CostAuditLogger` records feature, provider, model and tokens for each paid call. `costByFeature()` gives the totals. Prices come from `LLMPricing`, a table with a source and a date for each vendor.
- **Caching.** `SemanticCache` answers a reworded prompt from an earlier answer. `VisionCache` does the same for images by perceptual hash.

## Quickstart

Add the package. Version 0.3.0 is not tagged yet; until it is, use `branch: "main"` after this work merges.

```swift
dependencies: [
    .package(url: "https://github.com/OrenSegal/llm-gateway-kit.git", from: "0.3.0")
]
```

Make a gateway and send a prompt:

```swift
import LLMGatewayKit

let gateway = LLMGateway(
    tiers: [
        AnthropicProvider(model: "claude-haiku-5-5", apiKey: anthropicKey),
        OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: openAIKey),
    ],
    dailyBudgetUSD: 1.00
)
let answer = try await gateway.complete("What should I cook tonight?", feature: "recipes")
print(answer.text)
```

This one call gives each provider 3 attempts with jitter, a 30 s timeout per attempt, and its own breaker. It also sets a $1.00 daily cap ($0.10 for anonymous callers).

> **Do not ship a vendor API key inside an app.** Set `baseURL` to your own proxy that adds the key, and do not set `apiKey`. A provider with no key that points at the vendor's own host stops before it sends a request (`ProviderError.missingAPIKey`).

### Full control

```swift
let cascade = TieredCascade(
    tiers: [
        CascadeTier(provider: AnthropicProvider(model: "claude-haiku-5-5", apiKey: anthropicKey).retrying()),
        CascadeTier(provider: OpenAICompatibleProvider(model: "gpt-5.4-mini", apiKey: openAIKey).retrying()),
    ],
    attemptTimeout: 10,
    hedgeAfter: 2
)
let logger = CostAuditLogger()
let gateway = LLMGateway(
    cascade: cascade,
    budget: BudgetEnforcer(identifiedDailyCapUSD: 5, anonymousDailyCapUSD: 0.50),
    auditLogger: logger,
    featureDailyCapsUSD: ["vision": 1.00]
)
_ = try await gateway.complete(LLMRequest(prompt: "Name this dish", taskType: "chat"))
print(await logger.costByFeature())
```

`ReadmeExampleTests` compiles every Swift block in this README. If you change a block, change the test file too.

## How a request flows

```mermaid
flowchart TD
    A[App calls complete] --> B{Cache hit?}
    B -- yes --> R[Return the cached answer. No spend.]
    B -- no --> C{Gate chain allows?}
    C -- no --> X[Throw gateDenied]
    C -- yes --> D{Reserve the estimate<br/>against the daily cap<br/>and the feature cap}
    D -- no room --> X
    D -- reserved --> E{Breaker of tier 1<br/>allows a call?}
    E -- no --> G
    E -- yes --> F[Call tier 1<br/>with retries and a timeout]
    F -- slower than hedgeAfter --> H[Also call tier 2.<br/>Keep the first answer.]
    F -- answer --> S[Record the cost.<br/>Release the hold.<br/>Store in the cache.]
    H --> S
    F -- error or timeout --> G[Try the next tier]
    G -- no tier left --> Y[Release the hold.<br/>Throw the last error.]
    G --> E
```

A cache hit returns before the budget or a provider is used. On a miss, the gateway runs the gate chain and reserves the estimate. Then it sends the request through the cascade and records each paid call. [DESIGN.md](DESIGN.md) gives the pseudocode for each step.

## Benchmark

`LLMGatewayBench` replays a latency and error trace through five gateway setups. It runs in virtual time, so a 30-minute trace takes less than one second, and the same seeds give the same numbers. The model uses the library's own breaker state machine (`CircuitBreakerCore`) and `RetryPolicy`. `BenchEquivalenceTests` runs scripted scenarios through the real `TieredCascade` and through the model, and checks that the same provider answers each request.

The built-in trace is synthetic. All of its parameters are in [`Sources/GatewayBenchCore/Scenario.swift`](Sources/GatewayBenchCore/Scenario.swift):

- Primary (`claude-haiku-5-5` prices): median latency 0.8 s, 1.5% random errors. It has a 4-minute outage (529), 3 minutes of rate limits (429 with `Retry-After` of 1 to 8 s), and a 5-minute brownout (4x latency, and 15% of calls hang).
- Backup (`gpt-5.4-mini` prices): median latency 1.1 s, 0.8% errors, and one 1-minute blip during the brownout.
- 600 input and 250 output tokens for each call. Poisson arrivals at 1 request per second.

Result of `swift run -c release LLMGatewayBench` (n = 1,860 requests, arrival seed 7, trace seed 2026):

| Config | Answered | Answered in ≤ 5 s | p50 (s) | p95 (s) | p99 (s) | Calls/req | $ per 1k answers |
|---|---:|---:|---:|---:|---:|---:|---:|
| 1. primary only | 74.6% | 72.8% | 0.87 | 4.13 | 6.13 | 1.00 | $0.185 |
| 2. primary + retries | 80.8% | 75.5% | 0.93 | 5.57 | 9.74 | 1.39 | $0.185 |
| 3. cascade, no breaker | 99.8% | 94.4% | 1.03 | 5.15 | 11.54 | 1.26 | $0.538 |
| 4. cascade + breaker | 99.6% | 94.2% | 1.00 | 5.15 | 11.54 | 1.07 | $0.595 |
| 5. cascade + breaker + hedge | 99.6% | 99.3% | 1.00 | 3.18 | 4.15 | 1.20 | $0.673 |

Latency percentiles are over answered requests only. The full output also gives total cost, and a worst-case cost that charges each cancelled hedge call as if the vendor bills it. For config 5, the worst case is $1.47 against $1.25 recorded.

What the numbers show, for this trace:

- The cascade gives the most gain. A second provider takes the answer rate from 74.6% to 99.8%.
- Retries alone help a little (74.6% to 80.8%) and make the tail slower.
- Hedging fixes the tail. p99 goes from 11.54 s to 4.15 s, because a hung call no longer waits for its 10 s timeout.
- The breaker cuts calls per request from 1.26 to 1.07. In this trace it does not improve the answer rate or the latency. The brownout fails too few calls in a row to open it.
- Reliability costs money. The backup is about 8.5 times the primary's price, so each answer it gives costs more.

One trace is one draw. `swift run -c release LLMGatewayBench --seeds 20` repeats the run on 20 generated traces (35,980 requests in total). "Answered within 5 s" was 72.6% to 75.9% for the primary only, and 98.8% to 99.6% for config 5.

### Measure your own traffic

Record the latency and status of each real call (no prompt text is recorded), then replay the file:

```swift
let recorder = TraceRecorder()
let haiku = RecordingProvider(AnthropicProvider(model: "claude-haiku-5-5", apiKey: anthropicKey), recorder: recorder)
_ = try await haiku.send(LLMRequest(prompt: "ping"))
try await recorder.csv().write(toFile: "my-trace.csv", atomically: true, encoding: .utf8)
```

```bash
swift run -c release LLMGatewayBench --trace my-trace.csv \
  --primary anthropic:claude-haiku-5-5 --backup openai:gpt-5.4-mini
```

The file format is `t_ms,provider,latency_ms,status,retry_after_s`. A status of 0 means the call did not complete.

## Results on a scripted trace

`Tests/LLMGatewayKitTests/TraceReplayTests.swift` replays 22 requests through one `LLMGateway`, and checks each count below. The providers are mocks at $0.01 (cheap) and $0.05 (backup) per call. The test shows that each mechanism works. It does not measure savings.

| Phase | Requests | What happened |
|---|---|---|
| Cache | 4 new questions, then 6 rewordings of them | 4 paid calls, 6 served from the semantic cache |
| Spend limit | 5 anonymous questions, $0.075/day anonymous cap, each holding $0.05 (the backup's price) while in flight | 3 served, 2 refused with `dailyBudgetExceeded` before reaching a provider |
| Outage | Cheap provider down, 7 new questions | All 7 served by the backup. The cheap provider was tried 5 times, then its breaker opened and it was skipped |

The trace uses a toy one-hot embedding, so "reworded" means "has the same keyword". It does not measure the paraphrase quality of a real embedding model.

## Design

- [DESIGN.md](DESIGN.md): the budget reservation, the breaker states, the cache keys and the hedge race, in pseudocode.
- [docs/decisions.md](docs/decisions.md): design decisions, with the commit and the tests for each.
- [docs/plan-10x.md](docs/plan-10x.md): what changed in 0.3.0 and why, how the kit compares with server-side gateways, and the plan for the shared price table.

The patterns come from the LLM gateway in Shelfie, my kitchen-inventory iOS app (pre-launch). Shelfie runs its own server-side gateway and does not use this package. One lesson from it: an image cache keyed on a composite of several photos almost never hits. `VisionCache` pays off only when the same image really comes back. Check that on your traffic before you turn it on.

## Build and test

```bash
swift build
swift test
swift run LLMGatewayKitDemo   # mock providers, no keys
```

The package builds on macOS and on Linux. On Linux, streaming reads the full body before the first event, because Foundation on Linux has no `URLSession.bytes`.

If `swift build` fails at the link step with `ld: unknown option: -no_warn_duplicate_libraries`, a `swiftly` toolchain is before Xcode's toolchain in `$PATH`. Use `make build`, `make test` and `make run`. They run `xcrun swift`.

## Limitations

- **The adapters have not run against a live API.** Fixture tests check the request and response shapes from each vendor's documentation. No test uses a real key.
- **The benchmark trace is synthetic.** The numbers show what each mechanism does under that trace. They do not predict your traffic. Record a trace with `RecordingProvider` to measure your own.
- **The benchmark is a model of the cascade.** It shares the breaker and retry code with the library, and equivalence tests compare it with the real cascade. It does not model the cache, the budget, or concurrency inside one provider.
- **No production use.** Shelfie does not import this package. I do not know of an app that does.
- **Spend can pass the cap by the error in the estimate.** A call reserves an estimate at the price of the most expensive tier (the two most expensive with hedging on). Text requests count input tokens as characters divided by 4, and 256 output tokens when `maxOutputTokens` is not set. Vision requests count 1,300 input and 400 output tokens. A call that pays for a low-confidence answer and then escalates pays for two tiers. A call can also use more tokens than estimated. Each call in flight can pass the cap by that difference. Calls after that are refused. A cap smaller than one estimate refuses every call.
- **A cancelled or failed call records nothing.** There is no usage to price. A vendor can still bill a hedge call that lost, or a call that timed out. The benchmark's worst-case column shows that amount.
- **The default budget store is on the device.** `UserDefaultsBudgetStore` is per device. On iOS it resets when the app is deleted. Use it to stop runaway loops, not for billing. For billing, use a server-backed `BudgetStore`. Days roll over at midnight UTC.
- **Reservations are atomic only inside one store.** Enforcers made without a `store` argument share `UserDefaultsBudgetStore.shared`. A server-backed store must make `reserve` atomic itself, and must expire holds from a client that stopped during a call.
- **The older scoped `canSpend` does not reserve.** Use `featureDailyCapsUSD` or `reserve(estimatedCostUSD:scope:capUSD:)`.
- **Caches are in memory, have no size limit, and are scanned in full.** Nothing persists across launches. Expired entries use memory until you call `evictExpired()`.
- **Embedding calls are not budgeted, and identical requests that start together are not merged.** Every text request embeds its prompt once.
- **Cache keys have limits.** `LLMGateway` separates cached answers by task type, `maxOutputTokens`, system prompt and the list of tiers. An answer from a backup tier is used again for the whole cascade. The 0.92 similarity default has no published tuning data; measure it on your traffic.
- **A `recoveryInterval` of 0 removes the probe limit.**

## What this is not

- Not an auth or paywall solution. Use your own (RevenueCat, StoreKit, your backend).
- Not a chat UI kit. It has no SwiftUI views.
- Not tied to one vendor. Implement `LLMProvider` for any other API.

## License

MIT. See [LICENSE](LICENSE).
