# Design notes

The mechanisms in this package are not Swift-specific. This note describes each one in plain pseudocode, with the file where the Swift version lives. Everything here is a description of the current code, not a roadmap.

## Request flow

`LLMGateway.complete` (`Sources/LLMGatewayKit/Gateway/LLMGateway.swift`):

```text
complete(request, anonymous):
    if request has image: return completeVision(...)
    hit = semantic_cache.lookup(request.prompt, scope = cache_scope(request))
    if hit: log(source = cache, cost = 0); return hit

    prices = tier.price(len(prompt) / 4 input tokens, max_output or 256) for each tier
    estimate = max(prices), or the sum of the two largest when hedging is on
    if any gate denies (estimate): raise gate_denied
    hold = budget.reserve(estimate, anonymous)     # atomic, see below
    if hold is none: raise gate_denied("dailyBudgetExceeded")
    if request.task_type has a feature cap:
        feature_hold = budget.reserve(estimate, scope = task_type, cap = feature cap)
        if feature_hold is none: release(hold); raise gate_denied("featureBudgetExceeded:<task_type>")
    try:
        response = cascade.send(request, on_charge = record_cost_and_audit_entry)
    finally:
        budget.release(hold, feature_hold)         # also when the call failed
    semantic_cache.store(request.prompt, response.text, scope)
    return response
```

## Budget reservation

Goal: concurrent requests must not all pass a daily cap check and then all spend.

A check-then-spend design has a race: ten calls start together, each reads "spent: $0.00, cap: $0.05, my cost: $0.01", all proceed, and the day ends at $0.10. Reservation closes it:

```text
reserve(amount, cap, key):          # one atomic step: an actor method with no await,
    if spent[key] + held[key] + amount > cap: return false    # or one DB transaction
    held[key] += amount
    return true

release(amount, key): held[key] = max(0, held[key] - amount)
record(actual, key):  spent[key] += actual        # real cost, reported by the provider adapter
```

- A hold is not spend. It only blocks other callers while the call is in flight, and is released after the call whether it succeeded or threw. Real cost goes through `record`.
- The key includes the UTC date and the caller class (identified or anonymous), so each has its own cap and the day rolls over at midnight UTC.
- The hold is an estimate priced at the most expensive tier, so failing over stays inside it. If the call pays two tiers (a low-confidence answer, then an escalation) or uses more tokens, actual spend can pass the cap by the difference. The README Limitations section says so.
- Atomicity holds only within one store instance. A server-backed `BudgetStore` has to implement `reserve` as a transaction itself.

Code: `Budget/BudgetStore.swift` (the atomic check), `Budget/BudgetEnforcer.swift` (caps, keys).

## Circuit breaker states

One breaker per provider (`Reliability/CircuitBreaker.swift`).

```text
closed    --5 consecutive failures-->  open
open      --recovery_interval passes, next caller-->  half-open  (that caller is the probe)
half-open --probe succeeds-->  closed
half-open --probe fails-->     open   (waits a full recovery_interval again)
half-open --probe never reports-->  after recovery_interval, the next caller becomes the probe
```

- Only one probe runs at a time. Other callers during half-open are refused, so a recovering provider isn't hit by a burst.
- Any success resets the failure count. The threshold counts consecutive failures, not a rate.
- The cascade (`Reliability/TieredCascade.swift`) walks tiers in order and moves on when a tier's breaker refuses, the call throws, or the response's confidence is below that tier's floor. A low-confidence answer is still paid for and recorded as spend; it does not count as a breaker failure.
- If every tier refuses, throws or comes back below its floor, the call fails. A low-confidence answer is discarded, unless `fallbackToLowConfidence` is on: then the last one is returned.
- A probe whose task is cancelled gives the probe back at once (`releaseProbe(permit)`). The permit says whether the caller holds the probe, so a caller that was not the probe cannot free it.
- `CircuitBreakerCore` is the state machine as a plain value that takes the time as an argument. The actor wraps it with a clock. The benchmark runs the same value in virtual time.

## Retries, timeouts and hedging

Retries live in the provider wrapper (`Providers/RetryPolicy.swift`), so one tier attempt with its retries is one breaker result.

```text
retry_wait(attempt, error):                 # attempt counts from 0
    if attempt + 1 >= max_attempts or error is not retryable: stop
    if error has retry_after:
        if retry_after > max_retry_after: stop     # let the cascade move on
        return retry_after
    return random(0, min(max_delay, base_delay * 2^attempt))   # full jitter
```

Retryable: HTTP 408, 409, 429, every 5xx (529 included), and transport errors. A refusal or a 400 is not retried.

`TieredCascade.send` (`Reliability/TieredCascade.swift`):

```text
send(request):
    i = 0
    while i < tiers.count:
        if hedge_after is set and i + 1 < tiers.count:
            start A = attempt(tier i)
            after hedge_after, if A has not finished: start B = attempt(tier i + 1)
            first accepted answer of A or B wins; cancel the other
            if A fails before B starts: do not start B; i += 1 and continue
            if both fail: i += 2 and continue
        else:
            result = attempt(tier i); if accepted: return it; i += 1
    raise the last error

attempt(tier):
    permit = tier.breaker.acquire()          # none: skip the tier
    race provider.send(request) against sleep(attempt_timeout)
    answer:    record cost; breaker success; accept unless confidence < floor
    timeout or error: breaker failure
    cancelled: breaker.release_probe(permit); no failure is recorded
```

A cancelled call records no cost, because it returns no usage. A vendor can still bill it. The benchmark reports that amount as its worst-case cost.

## Benchmark model

`GatewayBenchCore` replays a trace in virtual time. It keeps a queue of timed events. Each request is a small state machine that follows `send` and `attempt` above. A call at time `t` takes the first trace sample for its provider at or after `t` that no earlier call took. The model calls `CircuitBreakerCore` and `RetryPolicy` from the library. `BenchEquivalenceTests` checks the model against the real `TieredCascade` on scripted scenarios.

## Cache keys

`SemanticCache` (`Caching/SemanticCache.swift`):

```text
lookup(prompt, scope):
    q = embed(prompt)
    candidates = entries where scope matches, not older than ttl, same embedding model id
    best = candidate with highest cosine(q, entry.embedding), if >= threshold (default 0.92)
    return best.response, or miss
```

- The scope is built by `LLMGateway` from the provider identifiers of every tier, the task type, `maxOutputTokens` and the system prompt. Two requests that differ in any of those never share an answer. The tier list stands in for the model because the answering tier is unknown at lookup time, so an answer from a backup tier is reused for the whole cascade.
- Lookup compares against every entry in scope: O(n) in cache size. Fine for hundreds of entries on a device, wrong for a large shared cache. Swap in a vector index before that.
- The 0.92 default has no tuning data behind it. The trace test uses a toy one-hot embedding so the counts are deterministic; it shows the mechanism, not real paraphrase quality.

`VisionCache` (`Caching/VisionCache.swift`) is the same shape, keyed on a perceptual hash of the image (Hamming distance) plus the exact prompt text, because the same image with a different question needs a different answer.

## Porting

Nothing above depends on Swift beyond the actor used for atomicity. In another language, the equivalents are a mutex or a single-threaded event loop around `reserve`, a Redis Lua script or SQL transaction for a shared budget, and any async circuit-breaker library for the state machine.
