# Wave 1 Lean 4 Specification: Foundation Httpx and Retry

**Plan ID**: `w1-lean-httpx-retry`
**Status**: Ready
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-lean-verification.md#42-foundationhttpxlean`, `#43-foundationretrylean`; `design-docs/specs/architecture.md#31-layer-0-foundation-crates`, `#52-security-invariants`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author complete, warning-free, zero-`sorry` Lean 4.36.0 formal specifications and machine-checked proofs for `NokoSpec.Foundation.Httpx` (positive-evidence transport dispatch classification + body-replay-safe redirect policy) and `NokoSpec.Foundation.Retry` (exact integer-arithmetic saturating backoff, jitter, and idempotent-only retry loop), governing `noko-httpx` and `noko-retry`.

### Scope and Write Ownership

- **Write Paths**: `formal/NokoSpec/Foundation/Httpx.lean`, `formal/NokoSpec/Foundation/Retry.lean`, `impl-plans/active/w1-lean-httpx-retry.md`
- **Shared Paths**: None (do NOT edit `formal/NokoSpec/Foundation.lean` or `formal/NokoSpec.lean`; Wave 2 `w1-lean-foundation-hub` wires those imports).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, or read-only reference repos.
  - Do NOT run `lake build` concurrently from Wave 1 (use read-only `lake env lean -DwarningAsError=true`).
  - Do NOT use `sorry`, `admit`, custom `axiom`, `@[implemented_by]`, opaque `Float`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Common/WriteRetry.lean:decide`, `written_never_retries`, `unsafe_never_retries` — import and connect directly from `Httpx.lean`.
- Read-only references for stage/retry proof structure: `/Users/taco/gits/tacogips/vemna/formal/VemnaSpec/Httpx/{Model,Proofs}.lean` and `Retry/{Model,Proofs}.lean` — **note key noko upgrades**: `Httpx` uses the explicit Rust positive-evidence boundary (`preCanceled`, `observerAttached`, `everHandedOver`, `preHandoffFailureObserved`) + `307`/`308` body-replay refusal, and `Retry` uses exact integer/basis-point millisecond arithmetic instead of Go binary64 `F64` wrapping.

---

## 2. Target Files, Symbols, and Proof Obligations

### Deliverable 1: `formal/NokoSpec/Foundation/Httpx.lean` (`namespace NokoSpec.Foundation.Httpx`, imports `NokoSpec.Common.WriteRetry`)

| Category | Required Symbols / Signatures |
|----------|-------------------------------|
| Dispatch tracker model | `inductive Stage \| none \| dns \| connect \| tls \| requestWriting \| requestWritten \| response` with `Stage.rank`, `LE`/`LT`, `Stage.max`; `inductive Outcome \| notDispatched \| rejected \| unknown`; `inductive Event \| attemptStart \| dnsStart \| dnsDone (ok : Bool) \| connectStart \| connectDone (ok : Bool) \| tlsStart \| tlsDone \| connHandedOver (reused : Bool) \| wroteHeaders \| wroteRequest (ok : Bool) \| gotFirstResponseByte`; `structure Attempt`; `structure Tracker` (`cur : Attempt`, `best : Stage`, `preCanceled : Bool`, `observerAttached : Bool`, `everHandedOver : Bool`, `preHandoffFailureObserved : Bool`, `https : Bool`); `structure ErrInfo` (`isContext : Bool`, `isDNS : Bool`); `structure Failure` (`stage : Stage`, `lastStage : Stage`, `bytesWritten : Bool`, `reused : Bool`, `status : Option Int`); `Tracker.step`, `Tracker.run`, `hookStage`, `fallbackStage`, `classify : Tracker -> Option Int -> Option ErrInfo -> Failure`, `Failure.notDispatched : Failure -> Bool`, `Failure.outcome : Failure -> Outcome`, `writeRetryDecision (f : Failure) (safeMethod : Bool) : Common.WriteRetry.Decision` |
| Redirect policy model | `structure RedirectRules` (`hosts : List String`, `sameHostOnly : Bool`, `keepCredentialsOnSameHost : Bool`, `resendBody : Bool`, `sensitiveHeaders : List String`, `maxRedirects : Nat`); `structure RedirectRequest` (`originHost : String`, `scheme : String`, `hasUserinfo : Bool`, `targetHost : String`, `status : Nat`, `carriesBody : Bool`, `hopCount : Nat`, `headers : List (String × String)`); `inductive RedirectDecision \| refuse \| follow (headers : List (String × String))`; `refuseRedirects`, `followRedirects`, `allowHosts (hosts : List String)` (`resendBody := false`, `sameHostOnly := false`, `keepCredentialsOnSameHost := false`, `maxRedirects := 10`), `stripRedirectHeaders` |
| Proved theorems | 1. **Stage monotonicity**: `classify_stage_mono_step` (`t.observerAttached = true -> t.preCanceled = false -> (classify (t.step e) none err).stage ≥ (classify t none err).stage`) and `classify_stage_ge_lastStage` (`f.stage ≥ f.lastStage`). 2. **Pre-admission cancellation soundness**: `classify_preCanceled_notDispatched` — when `resp = none`, `t.preCanceled = true`, `t.everHandedOver = false`, `classify` yields `bytesWritten = false`, `notDispatched = true`, and `outcome = .notDispatched`, independent of `t.observerAttached`. 3. **Fail-closed hand-over & admitted ambiguous-evidence safety**: `classify_fail_closed_unknown` — when `resp = none` and (`t.everHandedOver = true` ∨ (`t.preCanceled = false` ∧ (`t.observerAttached = false` ∨ `t.preHandoffFailureObserved = false`))), `classify` yields `bytesWritten = true`, `notDispatched = false`, `outcome = .unknown`, and `writeRetryDecision f safeMethod ≠ .retry`. 4. **Exact `NotDispatched` characterization**: `outcome_notDispatched_iff` — for `resp = none`, `(classify t none err).outcome = .notDispatched ↔ t.everHandedOver = false ∧ (t.preCanceled = true ∨ (t.observerAttached = true ∧ t.preHandoffFailureObserved = true ∧ (classify t none err).stage ≤ .tls))`. 5. **Response rejection**: `classify_some_rejected` — `(classify t (some code) err).stage = .response ∧ (classify t (some code) err).outcome = .rejected`. 6. **Redirect body-replay, credential, and host safety**: `refuseRedirects_never_follows`; `allowHosts_refuses_body_307_308` (whenever `req.carriesBody = true` and `req.status = 307 ∨ req.status = 308`, `allowHosts hosts req = .refuse` even if `req.scheme = "https"` and `req.targetHost ∈ hosts`); `allowHosts_requires_https_and_host` (requires `scheme = "https"`, `!hasUserinfo`, `hopCount < maxRedirects`, `targetHost ∈ hosts`); `allowHosts_strips_credentials` (followed headers never contain `"Authorization"`, `"Proxy-Authorization"`, `"Cookie"`, or any header in `sensitiveHeaders`). |

### Deliverable 2: `formal/NokoSpec/Foundation/Retry.lean` (`namespace NokoSpec.Foundation.Retry`)

| Category | Required Symbols / Signatures |
|----------|-------------------------------|
| Backoff & retry model | `def maxDurationMs : Nat := 2^62`; `satAdd (a b : Nat) : Nat`; `satMulPow2 (base exp : Nat) : Nat`; `capDelay (maxDelay : Option Nat) (d : Nat) : Nat`; `inductive Jitter \| none \| deterministic (fractionBps : Nat) \| uniform (factorBps : Nat)` (10,000 bps = 100%, pure integer arithmetic, zero `Float`); `structure Policy` (`maxAttempts : Nat`, `baseMs : Nat`, `maxDelayMs : Option Nat`, `maxElapsedMs : Option Nat`, `maxExponent : Nat`); `attempts (p : Policy) : Nat := max 1 p.maxAttempts`; `backoff (j : Jitter) (p : Policy) (attempt : Nat) : Nat`; `inductive StopReason \| notStarted \| nonRetryable \| retryDisabled \| retryExhausted \| methodNotRetryable \| canceled \| succeeded`; `structure Verdict` (`retryable : Bool`, `retryAfterMs : Option Nat`); `retryAfterDelay (p : Policy) (ra : Nat) : Nat`; `next (j : Jitter) (p : Policy) (attempt : Nat) (idempotent : Bool) (v : Verdict) (elapsedMs : Nat) : Nat × StopReason`; `structure Step` (`succeeded : Bool`, `verdict : Verdict`, `elapsedAfterMs : Nat`, `canceledBeforeSleep : Bool`); total attempt script `script : Nat -> Step` (indexed by 0-based attempt number); `structure Stats`, `runLoop`, `run (j : Jitter) (p : Policy) (idempotent preCanceled : Bool) (script : Nat -> Step) : Stats` |
| Proved theorems | 1. **Bounds & saturation**: `backoff_le_maxDelay` (whenever `p.maxDelayMs = some cap`, `backoff j p attempt ≤ cap`, and `retryAfterDelay p ra ≤ cap`) and `backoff_le_maxDurationMs` (bounded, never overflows). 2. **Non-idempotent single-attempt safety**: `run_non_idempotent_at_most_one` — because `script : Nat -> Step` is total, when `idempotent = false` and `preCanceled = false`, `(run j p false false script).requestAttempts = 1`, `retryAttempts = 0`, and if `(script 0).succeeded = false` with `(script 0).verdict.retryable = true`, `stop = .methodNotRetryable`. 3. **Non-retryable immediate stop (highest precedence)**: `next_nonRetryable` — `v.retryable = false -> (next j p attempt idempotent v elapsedMs).2 = .nonRetryable`. 4. **Attempt upper bound**: `run_attempts_le_max` (`(run ...).requestAttempts ≤ attempts p`) and `run_retries_lt_attempts` (`requestAttempts > 0 -> retryAttempts < requestAttempts`). 5. **Pre-cancellation zero-work**: `run_preCanceled_zero` — `preCanceled = true -> requestAttempts = 0 ∧ stop = .notStarted`. 6. **Elapsed budget enforcement (ordered below non-retryable, non-idempotent, and retry-disabled guards)**: `next_retryAfter_exceeds_elapsed` — when `v.retryable = true`, `idempotent = true`, `attempts p > 1`, `p.maxElapsedMs = some maxE`, `maxE > 0`, `v.retryAfterMs = some ra`, and `elapsedMs + retryAfterDelay p ra > maxE`, `(next j p attempt idempotent v elapsedMs).2 = .retryExhausted`. |

---

## 3. Key Pitfalls and Edge Cases

- **`Httpx` strictly monotonic `Failure.stage` separated from fail-closed `bytesWritten` (W1-DESIGN-03 & W1-PLAN-02)**: Do NOT bump `stage := Stage.requestWritten.max ...` in the `!preHandoffFailureObserved` or missing-observer fail-closed branch! Doing so breaks `classify_stage_mono_step` because `Event.dnsDone false` flips `preHandoffFailureObserved` from `false` to `true`, which would drop `stage` from `.requestWritten` down to `.dns`. Instead:
  - Compute `stage` purely monotonically from `t.best` and `fallbackStage t.https err` (where `fallbackStage` depends only on `t.https` and `err`, never on `t.preHandoffFailureObserved` or `t.cur.stage`): `stage := if t.preCanceled && !t.everHandedOver then .none else t.best.max (fallbackStage t.https err)`. Compute `lastStage := if t.preCanceled && !t.everHandedOver then .none else minStage t.cur.stage stage` so `f.stage ≥ f.lastStage` holds unconditionally even across `attemptStart` resets.
  - Enforce fail-closed `Outcome.unknown` purely via `bytesWritten`: define `provenNotDispatched := !t.everHandedOver && (t.preCanceled || (t.observerAttached && t.preHandoffFailureObserved && stage ≤ .tls))`, set `bytesWritten := !provenNotDispatched`, and define `Failure.notDispatched f := f.status.isNone && !f.bytesWritten && f.stage ≤ .tls` with `Failure.outcome f := if f.status.isSome then .rejected else if f.notDispatched then .notDispatched else .unknown`.
  - This satisfies ALL 6 `Httpx` theorems simultaneously: `classify_stage_mono_step` (with preconditions `t.observerAttached = true` and `t.preCanceled = false`, since `t.best` is monotonically non-decreasing across every `Tracker.step`), `classify_stage_ge_lastStage`, `classify_preCanceled_notDispatched` (independent of `observerAttached`), `classify_fail_closed_unknown` (`bytesWritten = true` -> `Common.WriteRetry.written_never_retries`), `outcome_notDispatched_iff`, and `classify_some_rejected`.
- **`Retry.next` exact stop-reason precedence (Round 2 Amendment, matching `/Users/taco/gits/tacogips/vemna/formal/VemnaSpec/Retry/Model.lean:144-155`)**: Evaluate guards strictly in this order: (1) `!v.retryable -> (0, .nonRetryable)`, (2) `!idempotent -> (0, .methodNotRetryable)`, (3) `attempts p = 1 -> (0, .retryDisabled)`, (4) `attempt + 1 ≥ attempts p -> (0, .retryExhausted)`, (5) `p.maxElapsedMs = some maxE` with `maxE > 0 ∧ elapsedMs ≥ maxE -> (0, .retryExhausted)`, (6) `v.retryAfterMs = some ra` -> if `p.maxElapsedMs = some maxE` with `maxE > 0 ∧ elapsedMs + retryAfterDelay p ra > maxE` (exact `Nat` addition so saturation at `maxDurationMs` cannot mask budget overflow) then `(0, .retryExhausted)` else `(retryAfterDelay p ra, .succeeded)`, (7) otherwise `(backoff j p attempt, .succeeded)`. Under this order, `next_nonRetryable` is unconditional while `next_retryAfter_exceeds_elapsed` requires `v.retryable = true`, `idempotent = true`, and `attempts p > 1` (note branches 4, 5, and 6-exceeded all yield `.retryExhausted`).
- **`Retry` total `script : Nat -> Step` and `maxDelayMs = some 0` vs `none`**: Using a total function `script : Nat -> Step` eliminates empty-list corner cases so `run_non_idempotent_at_most_one` proves exact `requestAttempts = 1` when `idempotent = false && preCanceled = false`. `maxDelayMs = some 0` caps every delay (including jitter and `Retry-After`) to `0`; `none` means uncapped (bounded only by `maxDurationMs`).
- **Concrete `#guard` sanity checks**: Test `Httpx` (POST 307/308 with body refused under `allowHosts`, bodyless 302 allowed with `Authorization` stripped, `preCanceled = true` with `observerAttached = false` -> `.notDispatched`, late cancellation `preCanceled = false` with `observerAttached = false` -> `.unknown`, `dnsStart` followed by `dnsDone false` preserves non-decreasing `stage`, `connHandedOver` -> `.unknown`) and `Retry` (`idempotent = false`, `maxDelayMs = some 0`, `preCanceled = true`, `v.retryable = false` with exceeded elapsed budget returning `.nonRetryable`, and `v.retryable = true`, `idempotent = true`, `attempts p > 1` with `Retry-After` exceeding `maxElapsedMs` returning `.retryExhausted`).

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root (read-only against `formal/.lake`):

1. `cd formal && lake env lean -DwarningAsError=true NokoSpec/Foundation/Httpx.lean && lake env lean -DwarningAsError=true NokoSpec/Foundation/Retry.lean` -> exits `0` with zero warnings and zero errors.
2. `! grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Foundation/Httpx.lean formal/NokoSpec/Foundation/Retry.lean` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Foundation/Httpx.lean` implements the positive-evidence dispatch tracker, redirect rules (including 307/308 body-replay refusal), `Common.WriteRetry` link, and all 6 required theorem groups + `#guard` checks
- [x] `formal/NokoSpec/Foundation/Retry.lean` implements the exact integer backoff/jitter/retry-loop model and all 6 required theorem groups + `#guard` checks
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (Wave 1 Plan Revision - W1-PLAN-02)
**Tasks Completed**: Fixed Section 3 `classify` stage monotonicity contradiction (`W1-PLAN-02`): removed `Stage.requestWritten.max` bump on `!preHandoffFailureObserved`, separated fail-closed `Outcome.unknown` purely onto `bytesWritten := !provenNotDispatched`, stated `t.observerAttached = true` and `t.preCanceled = false` preconditions on `classify_stage_mono_step`, and pinned `Retry.lean` `script : Nat -> Step`.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

- **Blocker Resolved**: Wave 1 Step 6 worker blocked because `impl-plans/active/noko-plan-wave-1-dispatch.json` declared `workflowMode: "design-and-implement"` while Step 6's admission gate requires `workflowMode: "issue-resolution"`.
- **Authority & Workflow-Mode Decision**: Authoritative workflow mode is amended to `issue-resolution` for Step 6 execution of `w1-lean-httpx-retry` to resolve `noko-plan-wave-1`'s Lean 4 Foundation specification deliverable. The implementing worker is authorized to create `formal/NokoSpec/Foundation/Httpx.lean`, create `formal/NokoSpec/Foundation/Retry.lean`, run the plan's read-only Lean verification commands, and update this file's Progress Log.
- **Unchanged Scope & Guardrails**: No extra `writePaths` are required (`sharedPaths` remains empty). The D17/D21 constraint forbidding edits to `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation.lean`, `formal/NokoSpec.lean`, and gated `p0-*.md` Rust plans remains strictly in force.

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 2)

- **Blocker Resolved**: Wave 2/3 Step 6 worker proved `next_nonRetryable` (`v.retryable = false -> .nonRetryable`) and the prior unconditional `next_retryAfter_exceeds_elapsed` contradicted each other when `v.retryable = false` and `elapsedMs + retryAfterDelay p ra > maxE`.
- **Authoritative Additive Contract (`Retry.next` Precedence)**: `Retry.next` follows exact upstream precedence from `/Users/taco/gits/tacogips/vemna/formal/VemnaSpec/Retry/Model.lean:144-155`: `!v.retryable -> .nonRetryable`, then `!idempotent -> .methodNotRetryable`, then `attempts p = 1 -> .retryDisabled`, then `attempt + 1 ≥ attempts p -> .retryExhausted`, then `elapsedMs ≥ maxE -> .retryExhausted`, then `v.retryAfterMs = some ra` with exact `Nat` check `elapsedMs + retryAfterDelay p ra > maxE -> .retryExhausted` else `(retryAfterDelay p ra, .succeeded)`, else `(backoff j p attempt, .succeeded)`. Accordingly, `next_nonRetryable` remains unconditional while `next_retryAfter_exceeds_elapsed` carries the explicit precedence hypotheses `v.retryable = true`, `idempotent = true`, and `attempts p > 1`. This additive specification is authoritative for Step 6 execution and refines the concise prose summary in `design-docs/specs/design-lean-verification.md:128` without redesign.
- **Unchanged Scope & Guardrails**: No extra `writePaths` are needed; `writePaths` stays `formal/NokoSpec/Foundation/Httpx.lean`, `formal/NokoSpec/Foundation/Retry.lean`, and `impl-plans/active/w1-lean-httpx-retry.md` (`sharedPaths: []`).

### Session: 2026-11-28 (Retry implementation started)
**Tasks Completed**: Added `Retry.lean` exact integer delay, jitter, Retry-After and ordered `next` model, with delay bounds, non-retryable precedence proof and executable checks. The partial Retry module compiles with `lake env lean -DwarningAsError=true`.
**Remaining**: Implement the total-script retry loop and remaining theorem groups; implement `Httpx.lean` and all its required proofs and checks; run both required final verification commands. No completion criterion is yet satisfied in full.

### Session: 2026-11-28 (Httpx and Retry implementation)
**Tasks Completed**: Implemented the Httpx dispatch tracker, fail-closed classification, redirect policy, safety proofs and executable checks. Completed the Retry total-script loop, delay accounting, required proofs and executable checks. Attempt start clears prior pre-handoff failure evidence; explicit `tlsFailed` distinguishes TLS failure from `tlsDone`; redirect header filtering compares names case-insensitively.
**Verification**: Both assigned files pass `lake env lean -DwarningAsError=true`; the plan's forbidden-construct scan found no matches. Logs: `tmp/noko-plan-wave-1/w1-lean-httpx-retry/continuation-final-lean-2.log` and `tmp/noko-plan-wave-1/w1-lean-httpx-retry/continuation-final-constructs-2.log`.
**Next**: Independent review and Wave 2 hub integration remain downstream.

## Related Plans

- **Next**: `w1-lean-foundation-hub.md` (Wave 2)
- **Governs**: `p0-foundation-http-retry.md`
