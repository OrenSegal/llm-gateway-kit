# Decisions

Eight choices that shape how the kit behaves. Each links the commit and the
tests that hold it in place. The commits record what was decided, not what
else was weighed: the alternatives below were written on 2026-11-07, and
"not recorded" marks options nobody wrote about at the time.

## 1. Reserve the estimate before the call instead of checking, then spending

- **Context.** v0.1.0 checked spent-so-far against the cap, made the call,
  then recorded the cost. Ten calls that start together all read
  "spent $0.00, cap $0.05, my cost $0.01", all pass, and the day ends at
  $0.10. The v0.1.0 tests ran calls one at a time, so they passed while the
  cap could be overrun under concurrency. An audit found it, not a user; 0.1.1
  shipped with the race disclosed in Limitations ("the budget cap is soft
  under concurrency"), and 0.2.0 fixed it.
- **Decision.** `reserve(amount, cap, key)` checks `spent + held + amount`
  against the cap and adds the hold in one step with no `await` inside the
  actor method. The hold is released after the call, on failure too, and
  real cost is recorded separately (`DESIGN.md`, "Budget reservation").
- **Alternatives.** A lock around the whole provider call: serializes every
  request, so one slow call blocks all others. Post-hoc reconciliation
  (record, then refuse the next call): still lets a burst through. Neither is
  recorded as weighed at the time.
- **Consequences.** A burst cannot pass the cap together as long as each call
  costs no more than its hold. The hold is an estimate priced at the most
  expensive tier (until 0.2.0 it was the first tier, and a burst during
  failover could spend several times the cap). A call that pays two tiers
  after a low-confidence answer, or uses more tokens than estimated, can
  still overshoot by the difference (README, Limitations). Atomicity
  holds only inside one store; a server-backed `BudgetStore` must make
  `reserve` a transaction.
- **Evidence.** 971be2f (PR #5, released in 0.2.0). Tests:
  "concurrent calls cannot pass a cap that only fits one of them",
  "each store admits exactly the reservations that fit under concurrency",
  "a failed call gives its reservation back".

## 2. Exactly one half-open probe, with a timeout

- **Context.** In v0.1.0 every caller arriving while the breaker was
  half-open went through, so a recovering provider took the whole burst.
- **Decision.** The first caller after `recoveryInterval` becomes the only
  probe; others are refused. If the probe never reports, the next caller
  after another `recoveryInterval` replaces it. `wouldAllowAttempt()` lets a
  gate check state without taking the probe.
- **Alternatives.** Allow N probes, or a success rate over a window: not
  recorded.
- **Consequences.** A `recoveryInterval` of 0 removes the probe limit
  (README, Limitations). The threshold counts consecutive failures, not a
  rate, so an alternating fail/succeed provider never opens.
- **Evidence.** 971be2f (PR #5). Tests: "half-open allows exactly one of
  several concurrent probes", "a probe that never reports stops blocking
  after the recovery interval",
  "a CircuitBreakerGate on a cascade's breaker leaves the probe for the cascade".

## 3. Cache scope is the tier list, task type and output limit, not the model that answered

- **Context.** v0.1.0 keyed the semantic cache on the prompt alone, so a
  different task type or output limit could receive another request's
  answer, and the vision cache answered a different question about the
  same image.
- **Decision.** `LLMGateway` builds the scope from every tier's provider id,
  the task type and `maxOutputTokens`; the vision key adds the exact prompt.
  The answering tier is unknown at lookup time, so the tier list stands in
  for the model.
- **Alternatives.** Key on the answering model: impossible before the call.
  Key on the first tier only: would mix answers from cascades with different
  backups. Not recorded beyond that.
- **Consequences.** An answer from a backup tier is reused for the whole
  cascade. A reworded question about the same image is a paid call.
- **Evidence.** 971be2f (PR #5). Tests: "the semantic cache separates task
  types and output limits", "the vision cache does not answer a different
  question about the same image", "the same prompt in two scopes keeps two
  entries that never cross".

## 4. The kit never talks to a vendor API (replaced by decision 6 in 0.3.0)

- **Context.** The kit's job is cost and reliability around any provider.
- **Decision.** Everything goes through the `LLMProvider` protocol
  (`send`, `estimatedCostUSD`, `identifier`); the package ships no OpenAI,
  Anthropic or Gemini adapter and has no networking code.
- **Alternatives.** Bundle adapters for two or three vendors: not recorded.
- **Consequences.** No vendor SDK dependency and nothing to keep in sync
  with vendor APIs, but also no adapter that has been run against a real
  provider. Cost accuracy is whatever your adapter's `estimatedCostUSD`
  computes.
- **Evidence.** `Sources/LLMGatewayKit/Core/LLMProvider.swift`; the demo and
  every test use mock providers.

## 5. Report behavior as counts a test asserts, not as savings

- **Context.** There is no real traffic to measure savings on: Shelfie, the
  app these patterns come from, runs its own server-side gateway and does not
  use this package.
- **Decision.** `TraceReplayTests` replays 22 scripted requests through one
  gateway and asserts each count in the README table, using a toy one-hot
  embedding so the counts are deterministic.
- **Alternatives.** Publish a cost-savings percentage: no data to back it.
- **Consequences.** CI fails if the README's counts stop matching the code.
  The trace shows that each mechanism fires, not how often it would on real
  traffic or how well a real embedding model catches paraphrases.
- **Evidence.** 1ef3096 (PR #3). Test: "a scripted 22-request trace: cache
  hits, budget denials, breaker failover".

## 6. Ship two vendor adapters behind the same protocol

- **Context.** Decision 4 left every user to write the HTTP code. The
  breaker, the retries and the cost then depended on code that no test
  covered. Written on 2026-12-05.
- **Decision.** Ship `AnthropicProvider` and `OpenAICompatibleProvider`
  over an `HTTPTransport` seam, with no new dependency. `LLMProvider` stays
  the only thing the gateway calls, so a custom adapter still works.
- **Alternatives.** Depend on a vendor SDK: there is no official Swift SDK
  for either vendor, and a dependency is a cost for every user. One adapter
  per vendor: the Chat Completions shape covers OpenAI, OpenRouter, Ollama,
  LM Studio and vLLM with one type.
- **Consequences.** The package now has to follow vendor API changes. The
  adapters have run only against fixtures, not a live API.
- **Evidence.** Tests: the "Anthropic provider", "OpenAI-compatible
  provider" and "Retries" suites in `Tests/LLMGatewayKitTests/ProviderTests.swift`.

## 7. Measure reliability with a virtual-time model that shares the library's state machines

- **Context.** Decision 5 had counts, not measurements. A benchmark with
  real sleeps is slow and gives different numbers on each run.
- **Decision.** A discrete-event model of the cascade replays a trace in
  virtual time. It calls the library's `CircuitBreakerCore` and
  `RetryPolicy`, so those decisions are the shipped code. Equivalence tests
  run the same scripts through the real `TieredCascade`.
- **Alternatives.** Run the real cascade with scaled sleeps: timing noise
  changes hedge results between runs. A virtual clock under the real async
  code: needs a scheduler that knows when every task is idle.
- **Consequences.** The control flow of the model is a second copy of
  `TieredCascade.send`. The equivalence tests must grow when `send` changes.
- **Evidence.** `Sources/GatewayBenchCore/Simulator.swift`; tests in
  `Tests/LLMGatewayKitTests/BenchTests.swift`.

## 8. Hedging and low-confidence fallback are off by default

- **Context.** Hedging can pay for two calls. A low-confidence answer
  exists because a confidence floor rejected it.
- **Decision.** `hedgeAfter` and `fallbackToLowConfidence` default to off.
  With hedging on, the budget hold covers the two most expensive tiers.
- **Alternatives.** Hedge by default: in the benchmark it adds 13% to
  recorded cost for config 5 against config 4 ($1.2463 against $1.1031).
- **Consequences.** The p99 gain of hedging needs one line of setup.
- **Evidence.** Tests: "with hedging on, the hold covers the two most
  expensive tiers", "by default a paid low-confidence answer is dropped
  when the next tier fails".
