# Formal Verification with Lean 4

This document defines how **Lean 4** formal specifications under `formal/NokoSpec/` govern the **noko** Rust + GPUI system (`D17`, `D18`, `D19`, `D20`, `D21`).

---

## 1. Purpose and Verification Claim

Under binding owner decisions `D17` and `D21` ([decisions.md](decisions.md)), **before ANY Rust production implementation begins** (including Phase 0 Rust crates, except as qualified by the scoped owner-authorized `IMPL-00A` and `IMPL-00B` Phase 0 exceptions in [architecture.md](architecture.md#71-binding-global-d17--d21-production-start-gate) while `GATE-0` and `W8-REC-06` remain open and tracked separately), **all migration plans, implementation plans, formal Lean 4 specifications (`formal/NokoSpec/`) covering every domain from `vemna` and `riela`, and the 100% traceability and upstream defect-remediation audit (`design-docs/specs/design-verification-cutover.md`)** must be authored, adversarially reviewed (`gemini-4-neon` + `gpt-6.2-sol`), and compiled cleanly with `cd formal && lake build` under `-DwarningAsError=true` with **zero `sorry` and zero `admit`** and substantive domain theorems (no vacuous placeholders).

- **Wave 1 scope vs Rust production authorization**: Completing Wave 1 (master design docs, six Phase 0 implementation plans, and the seven `NokoSpec.Foundation` Lean 4 modules) finishes the Foundation planning and specification wave only; passing Wave 1 alone **does not** authorize writing Phase 0 Rust production code while later-domain migration plans, implementation plans, Lean 4 specifications, or the `D21` traceability/cutover audit remain pending.

Lean 4 verifies theorems about pure Lean definitions; it does not directly parse Rust source code. Therefore, `noko`'s verification regime rests on three explicit layers:

1. **Executable Lean 4 Domain Models (`formal/NokoSpec/**`)**: Pure, total Lean 4 definitions capturing each domain's decision logic, state machines, invariants, parsers, planners, and relational store transitions cleanly for Rust (`D19` — no Swift quirk modeling).
2. **Machine-Checked Proofs (`lake build`)**: Universal proofs (holding for every input, not sampled inputs) checked under `-DwarningAsError=true` with zero `sorry`, zero `admit`, and only Lean's standard axioms (`propext`, `Classical.choice`, `Quot.sound`).
3. **Differential Conformance to Rust (`noko-formal-harness`)**: A Lean 4 JSONL oracle executable (`formal/Oracle/Main.lean`) plus committed boundary vectors (`testdata/formal/*.jsonl`) and `proptest`-driven differential tests in `cargo nextest` (`NOKO_FORMAL_ORACLE=1`) verifying that the Rust implementation agrees with the proved Lean model across boundary and generated inputs.

The claim supported by this pipeline is explicit: **the domain specification is machine-proved correct, and the Rust implementation is continuously differential-tested against the proved model.** Keeping Rust decision logic factored as pure functions matching the Lean module boundaries minimizes the model-to-code gap.

> **Scope Boundary (D15, D19)**: Unlike legacy `vemna`, `noko` does NOT maintain Swift golden-vector emitters or a Lean-to-Go code generator. Lean 4 models in `formal/NokoSpec/` are the authoritative specification for `noko`'s Rust decision logic.

---

## 2. Toolchain and Build Policy

- **Pinned Lean Version**: Lean `4.36.0` managed via `mise.toml` (`"github:leanprover/lean4" = "4.36.0"`), matching `lean` and `lake` on `PATH`.
- **Lake Package**: `formal/lakefile.toml` defines library `NokoSpec` with `moreLeanArgs = ["-DwarningAsError=true"]`.
- **Zero External Lean Dependencies**: Lean core + `Std` only (no Mathlib dependency) so proofs build rapidly and deterministically in local and CI environments.
- **Mandatory Verification Command** (also `mise run formal:verify`):

```bash
cd formal && lake build && ! grep -rnE '\b(sorry|admit)\b' NokoSpec NokoSpec.lean
```

### 2.1 Proof Hygiene Rules

1. **Zero `sorry` or `admit`**: Forbidden anywhere under `formal/NokoSpec/` and `formal/NokoSpec.lean`.
2. **Zero warnings**: `-DwarningAsError=true` rejects unused variables, unused imports, simp lints, and shadowed declarations.
3. **Standard axioms only**: Custom `axiom` declarations, `sorryAx`, and `@[implemented_by]` overrides on proved functions are prohibited.
4. **Total, decidable executable cores**: Models use plain algebraic types (`Bool`, `Nat`, `Int`, `UInt8`..`UInt64`, `String`, `List`, `Option`, `Except`, inductive enums, structures). Opaque floating-point (`Float`) is never used inside proved theorems; exact integer/fixed-point arithmetic models timing and backoff bounds cleanly.

---

## 3. Repository Layout (`formal/`)

```text
formal/
├── lakefile.toml                        # Lake package NokoSpec (-DwarningAsError=true)
├── lake-manifest.json
├── NokoSpec.lean                        # Root import hub (Common + Foundation + future domains)
├── NokoSpec/
│   ├── Common/                          # Reusable proved libraries (already present)
│   │   ├── AssocMap.lean                # Finite key-unique maps & extensionality
│   │   ├── ListLemmas.lean              # Sortedness, dedup, bounded folds, invariants
│   │   ├── Rel.lean                     # Pure relational tables & atomic Txn rollback/frame lemmas
│   │   ├── WriteRetry.lean              # Conservative write-retry decision matrix
│   │   ├── GoogleTokenSource.lean       # Credential precedence & expiry refresh
│   │   └── TomlSubset.lean              # Strict TOML subset parser & duplicate-key rejection
│   ├── Foundation.lean                  # Wave 1 Foundation module re-exports
│   ├── Foundation/                      # Wave 1 Foundation specs & proofs (7 modules)
│   │   ├── Fsafe.lean
│   │   ├── Httpx.lean
│   │   ├── Retry.lean
│   │   ├── Flock.lean
│   │   ├── Cron.lean
│   │   ├── Routine.lean
│   │   └── CliArgs.lean
│   ├── Core/                            # Subsequent waves: Workflow, Session, Loop, NodeStallWatchdog, ...
│   ├── Registry/                        # Subsequent waves: DirTxn, Activation, PackageLock
│   ├── Services/                        # Subsequent waves: PublicWebSSRF, PairingScope, BotBoard, AskAction
│   ├── Plugins/                         # Subsequent waves: PluginManifest, PluginLifecycle, TierIsolation, SigV4, MetaSpendSafety
│   └── App/                             # Subsequent waves: HostStateMachine
└── Oracle/                              # Subsequent wave: JSONL differential oracle for cargo nextest
```

---

## 4. Wave 1 Foundation Specifications (`formal/NokoSpec/Foundation/`)

All seven Foundation modules below are imported from `formal/NokoSpec/Foundation.lean`, which is imported from `formal/NokoSpec.lean`. Each module pairs its executable domain model and machine-checked theorems in a clean, self-contained file (splitting into submodules only if a file grows large).

### 4.1 `Foundation/Fsafe.lean` (governs `noko-fsafe`)

- **Model**:
  - Byte/segment path model (`split`, `join`, `validComponent`, `rooted`, `validRel`, `splitRel`, `splitLeaf`, `hasParentComponent`, `trimRoot`, lexical `clean`, lexical `resolve`).
  - Access/ownership policy model (`FileKind`, `OwnerCheck`, `FileMeta { kind, uid, mode, nlink }`, `checkOwnerPolicy`).
- **Required Proved Theorems**:
  1. **Root containment**: If `validRel p = true`, then `resolve root (split p)` has `root` as a prefix and never escapes above `root`.
  2. **Component hygiene**: `validRel p = true` implies `p` is non-empty, not rooted, contains no NUL byte, and contains no empty, `.`, or `..` component.
  3. **Cleaning idempotence**: `clean (clean p) = clean p` for all paths `p`.
  4. **Prefix / `trimRoot` soundness**: `trimRoot` returns `some rel` only when `p` equals `root` or lies strictly beneath `root /`.
  5. **Owner/mode/hardlink fail-closed checks**: `checkOwnerPolicy` rejects symlinks, special files, foreign UIDs (`uid != euid`), group/other permission bits (`mode &&& 0o077 != 0`), and hard-linked regular files (`nlink > 1`) when `requireSingleLink = true`.

### 4.2 `Foundation/Httpx.lean` (governs `noko-httpx`)

- **Model**:
  - Ordered transport `Stage` (`none < dns < connect < tls < requestWriting < requestWritten < response`), `Outcome` (`notDispatched | rejected | unknown`), Rust transport observer `Event` stream (`attemptStart`, `dnsStart`, `dnsDone`, `connectStart`, `connectDone`, `tlsStart`, `tlsDone`, `connHandedOver (reused : Bool)`, `wroteHeaders`, `wroteRequest`, `gotFirstResponseByte`), `Attempt`, `Tracker` (recording `preCanceled`, `observerAttached`, `everHandedOver`, `preHandoffFailureObserved`, `best`, `cur`), `hookStage`, `fallbackStage`, `classify`, `notDispatched`, `outcome`, and integration with `Common.WriteRetry.decide`.
  - **Positive non-dispatch evidence boundary (Rust transport contract)**: Because Rust `reqwest`/`hyper` transports do not expose Go `httptrace` implicitly, `noko-httpx` enforces two independent positive-evidence paths for `NotDispatched` (`bytesWritten = false`) on a failure (`resp = none`), with every other case defaulting fail-closed to `Outcome.unknown` (`bytesWritten = true`):
    1. **Pre-admission cancellation**: Cancellation positively established *before* transport admission (`preCanceled = true`, `everHandedOver = false`, zero transport attempts admitted) yields `bytesWritten = false`, `notDispatched = true`, and `Outcome.notDispatched`, **regardless of whether `observerAttached` is `true` or `false`**.
    2. **Observed pre-handoff failure**: For an admitted request (`!preCanceled`), `observerAttached = true`, `everHandedOver = false`, and an explicit pre-handoff failure (`dns`, `connect`, or `tls`) positively observed by the `hyper`/`tower` transport observer yields `bytesWritten = false`, `notDispatched = true`, and `Outcome.notDispatched`.
    3. **Fail-closed `Unknown`**: Whenever `everHandedOver = true` (any connection hand-over, including pooled/keep-alive checkout or HTTP/2 framing, even if cancelled thereafter) OR `!preCanceled` without positive observer-backed pre-handoff failure (`!observerAttached` or `!preHandoffFailureObserved`, covering late/post-admission cancellation with no observer, dropped responses after pooled reuse, and ambiguous transport errors), `classify` sets `bytesWritten = true`, `notDispatched = false`, and `Outcome.unknown`.
  - Redirect policy model (`RedirectRules { hosts, sameHostOnly, keepCredentialsOnSameHost, resendBody, sensitiveHeaders }`, `RedirectRequest { scheme, hasUserinfo, host, status, carriesBody, headers }`, `RefuseRedirects`, `AllowHosts`, `FollowRedirects`, stripping `Authorization`, `Proxy-Authorization`, `Cookie`, and `sensitiveHeaders`).
- **Required Proved Theorems**:
  1. **Stage monotonicity**: Every observer event `e` satisfies `(classify (t.step e) none err).stage >= (classify t none err).stage` for fixed error info, and `f.stage >= f.lastStage`.
  2. **Pre-admission cancellation soundness**: Whenever `resp = none`, `preCanceled = true`, and `everHandedOver = false`, `classify` yields `bytesWritten = false`, `notDispatched = true`, and `outcome = .notDispatched` (zero transport attempts, independent of `observerAttached`).
  3. **Fail-closed hand-over & admitted ambiguous-evidence safety**: For any failure (`resp = none`), whenever `everHandedOver = true` OR (`!preCanceled` AND (`!observerAttached` OR `!preHandoffFailureObserved`))—including unobserved late/post-admission cancellation and dropped responses after pooled connection reuse—`classify` yields `bytesWritten = true`, `notDispatched = false`, and `outcome = .unknown` (never `.notDispatched`, and `Common.WriteRetry.decide` never returns `.retry`).
  4. **Exact `NotDispatched` characterization**: For `resp = none`, `outcome = .notDispatched` if and only if `everHandedOver = false` AND (`preCanceled = true` OR (`observerAttached = true` AND `preHandoffFailureObserved = true` AND `stage <= .tls`)).
  5. **Response rejection**: Any classified response (`resp = some status`) yields `stage = .response` and `outcome = .rejected`.
  6. **Redirect body-replay, credential, and host safety**:
     - `RefuseRedirects` never follows any 3xx redirect.
     - Under `AllowHosts` (`resendBody = false`), any redirect carrying a request body—specifically body-preserving `307` and `308` redirects when `carriesBody = true`—is **always refused** (`ErrRedirectRefused`, zero forwarded requests), even when the target URL is an allowlisted HTTPS host.
     - Eligible bodyless redirects (`301`/`302`/`303` or `carriesBody = false`) still enforce HTTPS-only, no URL userinfo, hop limit (fixed `10` for `AllowHosts`; configurable `maxRedirects` defaulting to `10` for `FollowRedirects`, refusing whenever `hopCount >= maxRedirects`), canonical port-aware authority allowlisting, and stripping of `Authorization`, `Proxy-Authorization`, `Cookie`, and caller `sensitiveHeaders` unless `keepCredentialsOnSameHost` explicitly holds on the exact same effective HTTPS origin.
     - **Canonical HTTPS authority normalization (URL-to-Lean comparison key)**: Every HTTPS request origin/target URL and every allowlist entry in `hosts` maps to a canonical effective authority `<lowercase-host>:<effective-port>` (with ASCII-lowercased host, bracketed IPv6 literal such as `[::1]:8443`, and omitted HTTPS port normalized to `443`; empty, port-`0`, or malformed entries are rejected fail-closed and never match). Explicit `host:port` entries match only that exact port and never authorize another port; portless `host` entries normalize to `<lowercase-host>:443` and never authorize non-`443` ports. Both `sameHostOnly` and `keepCredentialsOnSameHost` compare canonical effective HTTPS origin authorities (`originAuthority == targetAuthority`), so `https://example.test` and `https://example.test:443` share `example.test:443`, whereas any port change (`https://example.test:443` -> `https://example.test:8443`) is cross-origin and MUST strip `Authorization`, `Proxy-Authorization`, `Cookie`, and caller `sensitiveHeaders` on an otherwise eligible hop.
- **Required Downstream Conformance Cases (`noko-httpx` tests)**:
  - POST with a body to an allowlisted HTTPS target returning `307` or `308` under `AllowHosts` fails with `ErrRedirectRefused` and records zero requests arriving at the redirect target.
  - Bodyless HTTPS `302` from `https://example.test:443` to `https://example.test:8443` under `Follow` (empty host filter, `keep_credentials_on_same_host = true`) follows the hop while stripping `Authorization`, `Proxy-Authorization`, `Cookie`, and caller `sensitiveHeaders` (whereas same-origin `https://example.test` -> `https://example.test:443` retains them); under `AllowHosts(["example.test:443"])` (or `AllowHosts(["example.test"])`), the same `:8443` target fails with `ErrRedirectRefused` and records zero forwarded requests.
  - Hop-limit boundary: `Follow` with `max_redirects = 11` permits an eligible hop at `hop_count = 10` and refuses at `hop_count = 11`, while default `Follow` and `AllowHosts` refuse at `hop_count = 10`.
  - Pre-admission cancellation (`CancellationToken` already cancelled before transport admission, no observer attached) executes zero transport attempts and classifies as `Outcome::NotDispatched`.
  - Late/post-admission cancellation with no observer (or after connection checkout) and dropped response after pooled connection reuse classify as `Outcome::Unknown` and perform zero write retries.

### 4.3 `Foundation/Retry.lean` (governs `noko-retry`)

- **Model**:
  - `Policy { maxAttempts, baseMs, maxDelayMs, maxElapsedMs, maxExponent }`, saturating non-negative `Nat` millisecond arithmetic capped at `maxDurationMs = 2^62` ms (`satAdd`, `satMulPow2`, `capDelay`), `Jitter` (`none`, `deterministic (fractionBps)` computing `d + d * fractionBps * ((attempt + 1) % 3) / 20000`, `uniform (factorBps)` computing `d * factorBps / 10000`, re-capped via `capDelay`), `backoff`, `StopReason` (`notStarted`, `nonRetryable`, `retryDisabled`, `retryExhausted`, `methodNotRetryable`, `canceled`, `succeeded`), `Verdict`, `next` (with strict precedence `!v.retryable -> nonRetryable`, `!idempotent -> methodNotRetryable`, `attempts p == 1 -> retryDisabled`, `attempt + 1 >= attempts p -> retryExhausted`, positive `maxElapsedMs` with `elapsedMs >= e -> retryExhausted`, then `retryAfterMs` budget check or `backoff`), and fuel-bounded `run` loop (pre-sleep cancellation yields `canceled` without adding the cancelled sleep to `backoffTotalMs`).
- **Required Proved Theorems**:
  1. **Non-negativity, integer saturation & upper cap**: Every `backoff` and `retryAfterDelay` saturates at `<= maxDurationMs = 2^62` ms (including when `maxDelayMs = none`); whenever `maxDelayMs = some cap`, `0 <= backoff j p attempt <= cap` and `0 <= retryAfterDelay p ra <= cap`.
  2. **Non-idempotent single-attempt safety & stop-reason precedence**: `next` checks `!v.retryable` before `!idempotent` (so `v.retryable = false` always yields `nonRetryable`, even when `idempotent = false`). When `idempotent = false` and `preCanceled = false`, `run` executes `1` request attempt (`retryAttempts = 0`) and stops with `methodNotRetryable` when the failed attempt's verdict has `retryable = true` (never retries).
  3. **Attempt upper bound**: `(run ...).requestAttempts <= max 1 p.maxAttempts`, and `retryAttempts < requestAttempts` whenever `requestAttempts > 0`.
  4. **Pre-cancellation zero-work**: When `preCanceled = true`, `requestAttempts = 0` and `stop = .notStarted`.
  5. **Elapsed budget enforcement**: `Retry-After` is capped by the delay policy (`retryAfterDelay p ra = capDelay p.maxDelayMs ra`, never clamped to remaining `maxElapsedMs`); when `maxElapsedMs = some e` with `e > 0` and `elapsed + retryAfterDelay p ra > e` (for a retryable, idempotent attempt with remaining attempts), `next` returns `retryExhausted`.

### 4.4 `Foundation/Flock.lean` (governs `noko-flock`)

- **Model**:
  - Lock key, holder identity, `LockMode` (`exclusive | shared`), per-key `Entry` (OS lock state + active holder multiset/depth), and process-scoped `Registry` with `acquire` (re-entrant when caller presents matching `HeldToken`) and `release` operations.
- **Required Proved Theorems**:
  1. **Depth non-negativity & OS lock exactness**: Under `ValidRegistry`, the OS lock for key `k` is held if and only if total holder depth `> 0`.
  2. **Exact last-holder release (order-independent)**: Releasing all acquired tokens in *any* order releases the OS lock if and only if the last remaining holder releases.
  3. **Re-entrant stability**: Re-entrant `acquire` by an existing holder increments depth by `1` without invoking a duplicate OS lock acquisition (preventing self-deadlock).
  4. **Exclusive mutual exclusion**: In any valid registry state, an exclusive holder never coexists with another distinct holder (shared or exclusive) on the same key.
  5. **Frame preservation**: Operating on key `k` leaves every distinct key `k' != k` unchanged (leveraging `Common.AssocMap`).

### 4.5 `Foundation/Cron.lean` (governs `noko-cron`)

- **Model**:
  - Six-field `Schedule` (second `0..59`, minute `0..59`, hour `0..23`, day-of-month `1..31`, month `1..12`, day-of-week `0..6` with `7 -> 0` normalization, plus `domRestricted` and `dowRestricted` flags).
  - Shorthand `every` interval validator (`seconds`, `minutes`, `hours`) requiring exact divisors of `60` or `24`.
  - Local wall-clock record `LocalDateTime { second, minute, hour, dayOfMonth, month, dayOfWeek }` and `matches : Schedule -> LocalDateTime -> Bool` implementing the standard DOM-OR-DOW rule when both are restricted.
  - **Timezone projection and calendar-relative horizon**:
    - `ZoneProjection := Int -> LocalDateTime` projects any UTC epoch second `t : Int` into its local wall-clock calendar fields in the selected timezone `loc` (supporting `UTC`, fixed-offset zones such as `Asia/Tokyo` UTC+9, and arbitrary DST-aware timezone projections supplied by `chrono-tz` in differential oracle tests).
    - `Cutoff { epochSec : Int, subsecNanos : Nat }` (with `subsecNanos < 1_000_000_000`) models both the cutoff instant `before` and the selected timezone's **calendar-relative nine-year lower bound** `horizonLower` (the same local wall-clock date/time nine calendar years earlier in `loc`, clamping 29 February to 28 February, kept explicitly distinct from the operational `MAXIMUM_CATCH_UP_SECONDS = 3600` catch-up cap).
  - **Admissible candidate window**: Define `maxCandidateSec before := if before.subsecNanos > 0 then before.epochSec else before.epochSec - 1` and `minCandidateSec horizonLower := if horizonLower.subsecNanos == 0 then horizonLower.epochSec else horizonLower.epochSec + 1`. A whole-second epoch instant `t : Int` (zero sub-second fraction) is admissible for `(sched, toLocal, before, horizonLower)` iff `minCandidateSec horizonLower <= t <= maxCandidateSec before` (equivalently `horizonLower <= (t, 0) < before`) and `matches sched (toLocal t) = true`.
  - `previousOccurrence : Schedule -> ZoneProjection -> Cutoff -> Cutoff -> Option Int` searches descending over `[minCandidateSec horizonLower, maxCandidateSec before]` using `toLocal` to evaluate `matches`.
- **Required Proved Theorems**:
  1. **DOW normalization**: `normalizeDow 7 = 0`, and every normalized value satisfies `d < 7`.
  2. **Shorthand divisor soundness**: `validateEvery` accepts `(unit, n)` iff `n > 0` and `n` divides the unit's modulus (`60` for seconds/minutes, `24` for hours). **Authoritative conformance vectors** (explicitly superseding the inconsistent `"45s"` success example in `impl-plans/active/p0-foundation-cron-cliargs.md` §3): `"15s"` (`60 % 15 = 0`), `"15m"`, `"6h"`, and `"30"` succeed, whereas `"45s"` (`60 % 45 = 15 != 0`), `"7m"`, `"0m"`, `"5d"`, and `""` MUST be rejected with `CronError::InvalidEveryShorthand`.
  3. **DOM-OR-DOW semantics**: When both DOM and DOW are restricted, `matches` holds iff the local date matches DOM *or* matches DOW (and all other local fields match); when only one is restricted, that field must match.
  4. **Previous-occurrence strict soundness and maximality (`some t`)**: Whenever `previousOccurrence sched toLocal before horizonLower = some t`:
     - `t` is strictly before `before` (`t <= maxCandidateSec before`, so for integral `before.subsecNanos = 0`, `t < before.epochSec`—a result equal to an integral cutoff violates the specification),
     - `t` satisfies the calendar-relative nine-year lower bound (`minCandidateSec horizonLower <= t`),
     - `matches sched (toLocal t) = true`, and
     - no admissible whole-second epoch instant `t'` strictly greater than `t` (`t < t' <= maxCandidateSec before`) satisfies `matches sched (toLocal t') = true`.
  5. **Exact `none` completeness**: `previousOccurrence sched toLocal before horizonLower = none` **if and only if** no whole-second epoch instant `t` in `[minCandidateSec horizonLower, maxCandidateSec before]` satisfies `matches sched (toLocal t) = true` (ruling out false `none`).
  6. **Integral vs fractional cutoff & timezone sensitivity theorems**:
     - For an always-matching schedule (`* * * * * *`) with a non-empty horizon (`minCandidateSec horizonLower <= maxCandidateSec before`), an integral cutoff `(T, 0)` returns `some (T - 1)` while a fractional cutoff `(T, n)` with `n > 0` returns `some T` (for any `toLocal`).
     - Same-cutoff, different-timezone discrimination (proved theorem + Rust conformance test): for `0 0 9 * * *` and cutoff `2026-10-27T12:00:00Z` (`1793102400`), `toLocal = utcProjection` yields `some 1793091600` (`2026-10-27T09:00:00Z`) whereas `toLocal = fixedOffsetProjection (+32400)` (`Asia/Tokyo`) yields `some 1793059200` (`2026-10-27T00:00:00Z`), alongside `America/New_York` DST spring-forward/fall-back conformance tests in `noko-cron`.

### 4.6 `Foundation/Routine.lean` (governs `noko-routine`)

- **Model**:
  - `OverlapPolicy` (`skip | cancelRunning | queue | concurrent`), `OverlapSource` (`binding | workflow | default`), `OverlapSettings`, `resolveOverlap : Option OverlapSettings -> Option OverlapSettings -> Except OverlapError ResolvedOverlap`.
  - Overlap scheduler state machine (`OverlapState { active, queued }`, `admit`, `completeOne`, `OverlapDecision`: `startNow`, `skipRun`, `cancelAndStart`, `enqueue`, `rejectQueueFull`).
  - Routine completion metadata update (`recordRunCompletion { lastRunAt, runCount }`).
- **Required Proved Theorems**:
  1. **Precedence**: Non-`none` binding policy always overrides workflow policy; when both omit policy, `resolveOverlap` selects `skip` with source `default`.
  2. **Cap validation**: Any explicitly supplied cap `< 1` is rejected with an error; mismatched caps (for example `maxQueuedRuns` under `skip`) are ignored on valid resolution.
  3. **Concurrency & queue bounds**: Every reachable `OverlapState` from an empty state satisfies `active <= maxConcurrent` and `queued <= maxQueued`.
  4. **Lossless queue draining**: `completeOne` with `queued > 0` transitions exactly one queued run into active without dropping runs or exceeding `maxConcurrent`.
  5. **Completion monotonicity**: `recordRunCompletion` never moves `lastRunAt` backward (`newLastRunAt >= oldLastRunAt`) and increments `runCount` by exactly `1`.

### 4.7 `Foundation/CliArgs.lean` (governs `noko-cliargs`)

- **Model**:
  - `Token` (`longFlag (name : String)`, `shortFlag (name : String)`, `attachedValue (flag value : String)`, `terminator`, `positional (value : String)` — Rust `noko-cliargs::Token::ShortFlag(String)` is authoritative and **explicitly supersedes** the conflicting `ShortFlag(char)` signature in `impl-plans/active/p0-foundation-cron-cliargs.md` Task 3, preserving the full suffix after `-` without truncation, splitting, or positional misclassification so `scanAll` satisfies the exact 1-token-per-arg length invariant `scanAll_length` and `isHelpToken` matches strictly `longFlag "help"` or `shortFlag "h"`), `ScanState`, `nextToken`, `consumeValue` (with leading-dash guard), and `scanAll`.
  - **Authoritative scanner conformance regression**: `argv = ["-ab", "-h", "--", "-ab"]` MUST scan to `[ShortFlag("ab"), ShortFlag("h"), Terminator, Positional("-ab")]` (length 4 matching `scanAll_length`), with `is_help_token` true ONLY for the second token (`ShortFlag("h")`) and the post-terminator `"-ab"` strictly `Positional("-ab")`.
  - `RemoteSelector` (`local`, `named`, `allRemotes`) and `validateRemoteSelector`.
- **Required Proved Theorems**:
  1. **Termination & consumption**: Every non-empty `nextToken` call strictly reduces the remaining argv length; `scanAll` terminates on every input.
  2. **Terminator barrier**: Once `--` is scanned, every subsequent argument is emitted verbatim as `positional` / `rest` (never parsed as a flag or help option).
  3. **Leading-dash value safety**: `--opt=val` accepts any `val` (including values starting with `-`), whereas separate-token `consumeValue` with `rejectLeadingDash = true` rejects values starting with `-`.
  4. **Remote selector exclusivity**: `validateRemoteSelector` never accepts both `--remote <name>` and `--all-remotes`, and always rejects `--remote "*"` and empty remote names.

---

## 5. Subsequent-Wave Formal Verification Roadmap

Per the global `D17` gate (Section 1, subject to the scoped owner-authorized `IMPL-00A` and `IMPL-00B` exceptions in [architecture.md](architecture.md#71-binding-global-d17--d21-production-start-gate)), **all** specification waves below—together with their migration and implementation plans—must be authored, adversarially reviewed, and compiled cleanly before **any** Rust production code (including Phase 0) begins:

| Namespace | Target Rust Crates | Primary Proved Invariants |
|-----------|--------------------|---------------------------|
| `NokoSpec.Core.NodeStallWatchdog` (`D18`) | `noko-runner`, `noko-workflow`, `noko-session` | Policy inheritance bounds (`threshold >= checkInterval`), totality & ordered determinism of `decideStallAction` (including zero caps `max_nudges = 0` / `max_handover_restarts = 0` and unavailable follow-up targets), send-failure nudge exit after arbitration, strict arbitration precedence, bounded nudges & shared restart cap, and both durable resume crash boundaries (pre-record pending replacement and post-record unaccepted handover orphan preserving one restart charge and fresh-session redacted handover lineage) |
| `NokoSpec.Core.Workflow` | `noko-workflow` | Fanout dependency-wave topological ordering, branch expression parser round-trip & termination, `extends` cycle rejection |
| `NokoSpec.Core.Session` | `noko-session`, `noko-store` | Session/step state-machine transitions, atomic staged publication visibility, `Common.Rel` migration soundness (`migrate_N_to_N1`) |
| `NokoSpec.Core.Loop` | `noko-loop` | Gate decision determinism, baseline regression verdicts, recovery lineage preservation |
| `NokoSpec.Core.Retention` | `noko-retention` | Active/pinned/referenced rows and payloads are never selected for deletion |
| `NokoSpec.Core.Work` | `noko-work` | Task lease fencing, idempotent decisions, handover/takeover single-owner transition |
| `NokoSpec.Registry` | `noko-registry`, `noko-pkgmanager` | Atomic directory-transaction recovery, lockfile pin determinism, pre-install policy gating |
| `NokoSpec.Services` | `noko-publicweb`, `noko-pairing`, `noko-bot`, `noko-ask` | SSRF IP blocklist soundness, pairing scope/TTL/single-use enforcement, bot board grouping & permission timeout, Ask action single-decision & 24h expiry |
| `NokoSpec.Plugins` (`D20`) | `noko-plugin`, `noko-app-core`, `noko-server`, `crates/plugins/*`, `noko-archtest` | `noko-plugin.toml` manifest schema & platform/version validation; deterministic workflow identifier resolution (`noko/<name>` and legacy `riela/<name>` -> unique `(plugin_id, action, pinned_executable)`, fail-closed on missing/disabled/ambiguous bindings, no argument-driven tier escalation); plugin install/link/enable/disable lifecycle & injected env allowlist isolation; **plugin-scoped host authorization across both `NOKO_SOCKET_PATH` and `NOKO_API_URL`** (`PluginInvocationContext` with `effectiveScopes = declaredScopes ∩ policyCeiling`, default-deny empty scopes, token-revocation fail-closed, proved theorems that a permitted scoped plugin operation succeeds under matching invocation context while owner control operations such as `instance cancel`, `instance reload`, `environment reload`, and managing unrelated plugins are unconditionally denied for every plugin token on both transports while owner operator CLI control remains authorized—paired with integration conformance tests covering both an allowed plugin host call and denied unrelated owner management over both transports); graph reachability proof for compile-time tier isolation and D20 loose coupling (zero plugin->core/services deps); AWS SigV4 canonicalization; Meta spend-safety fail-closed checks |
| `NokoSpec.App` | `noko-app-core`, `noko-desktop` | Host startup/shutdown state machine, profile/control-socket ownership checks |

---

## 6. Relational Store Modeling (`Common.Rel`) and Differential Harness

### 6.1 Relational Store Modeling Rules

All SQLite-backed stores (`session`, `routine`, `bot`, `ask`, `work`, `specialist`, `memory`) follow `NokoSpec.Common.Rel`:

1. Each SQL table is a `Rel.Table K R` (backed by `Common.AssocMap`) with key uniqueness (`Table.Unique`).
2. Every store transaction is a total function `Rel.Txn State StoreError Result`. Error paths preserve the pre-state unchanged (`Rel.error_rollback`, `Rel.bind_second_error_rollback`).
3. Every schema-generation migration `migrate_N_to_N1 : StateN -> StateN1` proves `ValidStateN s -> ValidStateN1 (migrate_N_to_N1 s)` with no unintended row loss.

### 6.2 Differential Testing Flow (`noko-formal-harness`)

1. **Oracle protocol**: `formal/Oracle/Main.lean` reads JSONL `{"id": 1, "module": "...", "fn": "...", "args": {"name": ...}}` and outputs `{"id": 1, "ok": true, "result": ...}` or an error reply. Arguments use binder names; anonymous binders use `argN` (zero-based). Exact integers are serialized as strings where 64-bit precision requires it. `noko-oracle --registry` lists registered entries; `--examples` checks the registered examples. The strict input scanner delegates parsing to Lean core `Json.parse`, which is partial and belongs to the trusted runtime boundary.
   The architectural decision for an `Except` value inside `result` is the uniform wire shape `{"ok": v}` for success or `{"error": e}` for failure; this is distinct from the outer protocol reply. All oracle boundary codecs use this uniform representation.
2. **Two-tier CI execution**:
   - **Always-on (`cargo nextest run`)**: Differential tests compare Rust functions against committed boundary/property vectors in `testdata/formal/*.jsonl` (runs even where Lean is not installed).
   - **Live oracle (`NOKO_FORMAL_ORACLE=1 cargo nextest run`)**: Streams `proptest`-generated inputs directly through `formal/Oracle` and asserts exact agreement with Rust.
   - **Store differential (`storediff`)**: Executes deterministic `Op` sequences against both a live `rusqlite` database and the Lean `Common.Rel` oracle, projecting SQLite tables into canonical logical snapshots after every step.
3. **Harness layout and coverage**: `src/adapters` maps oracle entries to Rust operations; `src/gen` provides boundary and seeded generators; `src/storediff` compares stateful operation transcripts and snapshots; `tests` exercises committed vectors, registry coverage and live comparisons. `Direct` adapters compare exact values, `Relational` adapters name and justify a relation, and `KnownDivergence` adapters identify a bounded model gap. The `Pending` adapter kind remains temporarily until P11-E5-FIX resolves its entries or records residual obligations. Exemptions distinguish `ModelHelper`, `ModelFixture`, `CoveredByStorediff`, `NeedsHook`, `NonRuntimePolicy`, and `Unshipped`; hook exemptions require recorded owner ratification. The divergence ledger records findings and their disposition.
4. **Sharded manifest and regeneration**: Per-module sidecars identify vectors and generator inputs; `testdata/formal/manifest.sha256.json` hashes the shared and model inputs. Every Lean edit requires `mise run formal:vectors`, even for proof-only or comment changes. Regenerate affected vectors and commit them with their sidecars and global manifest. `mise run formal:verify` checks the manifest and compares the live oracle registry to the committed snapshot.
5. **Configuration**: The library receives configuration explicitly and does not read the process environment. Test callers parse `NOKO_FORMAL_*` settings for the oracle, case count, workers, timeout, seed and module filter, then pass the resulting configuration in.

**Owner-ratified non-plugin hook exemptions** (`D-P9-O3-HOOKS-RATIFIED`, post-1.0; see each adapter for its product-refactor rationale):

- `Agents.AgentDriverPolicy.dispatch`
- `Agents.AgentDriverPolicy.cursorLaunch`
- `Agents.CodexIsolatedResume.authStagePermissions`
- `Agents.CodexIsolatedResume.planIsolation`
- `Agents.CodexIsolatedResume.applyChildWrite`
- `Agents.CodexIsolatedResume.cleanup`
- `Agents.CodexIsolatedResume.teardownPlan`
- `Agents.CodexIsolatedResume.applyTeardown`
- `Agents.CodexIsolatedResume.onCrash`
- `Agents.CodexIsolatedResume.canStartTurn`
- `Agents.TypeSafeDecision.accepts`
- `Protocol.AcpStateMachine.allocId`
- `Protocol.AcpStateMachine.cancelInFlight`
- `Protocol.AcpStateMachine.emitOnce`
- `Agents.AgentRpcAdmission.cancelTerminal`
- `Agents.OpenRouterDecisions.attemptsBounded`
- `Core.CacheBoundIO.release`
- `Core.CacheBoundIO.openRole`
- `Core.CacheBoundIO.rollbackSeed`
- `Core.DistributedLeaseFence.ackStopped`
- `Core.DistributedLeaseFence.complete`
- `Core.DistributedLeaseFence.canClaim`
- `Core.MemorySearch.charge`
- `Core.NestedFanout.mayStart`
- `Core.NestedFanout.schedulerStep`
- `Core.NestedFanout.admitExternal`
- `Core.NestedFanout.externalEffects`
- `Core.NestedFanout.resumeExternal`
- `Core.NestedFanout.externalBranchCallee`
- `Core.NestedFanout.canSettleLocalBoundary`
- `Core.NestedFanout.waveEligible`
- `Core.NodeStallWatchdog.trace`
- `Core.NodeStallWatchdog.applyAction`
- `Core.RunnerCore.totalReducibleBytes`
- `Core.RunnerCore.compactPrompt`
- `Core.RunnerCore.compactFuel`
- `Core.RunnerCore.runSteps`
- `Core.RunnerCore.replayOrDispatch`
- `Core.RunnerCore.stepRun`
- `Core.RunnerCore.spillReduction`
- `Core.RunnerCore.reducibleBytes`
- `Core.SessionStore.executeDiscard`
- `Core.SessionStore.releaseFuel`
- `Core.SessionStore.releasePayloads`
- `Core.SessionStore.sweepStep`
- `Core.SessionStore.isReferenced`
- `Core.SessionStore.eraseFamily`
- `Core.SessionStore.deleteFamily`
- `Core.SessionStore.admitsGitRecovery`
- `Core.SessionStore.decideGitRecovery`
- `Core.SessionStore.admitsDirectRoute`
- `Core.SpecialistStore.mutateTask`
- `Core.SpecialistStore.ownerActiveCount`
- `Core.SpecialistStore.assignTask`
- `Core.SpecialistStore.advanceLaunchPhase`
- `Core.SpecialistStore.canRelaunch`
- `Core.SpecialistStore.selectHeadOfLine`
- `Core.SpecialistStore.completeDelivery`
- `Core.SpecialistStore.fenceStaleDelivering`
- `Core.SpecialistStore.canAutoRetry`
- `Core.SpecialistStore.takeoverLease`
- `Core.SpecialistStore.renewLease`
- `Core.SpecialistStore.releaseLease`
- `Core.SpecialistStore.clampBackoff`
- `Runtime.DirTxnAtomicity.applyRecovery`
- `Runtime.PkgRegistryResolve.peel`
- `Runtime.PkgRegistryResolve.validShape`
- `Runtime.RetentionPolicy.canAcquireSessionLock`
- `Runtime.RetentionPolicy.canWriteMessageRow`
- `Runtime.RetentionPolicy.canResumeCleanup`
- `Runtime.RetentionPolicy.checkFamilyAdmission`
- `Runtime.RetentionPolicy.rowSessionRefs`
- `Runtime.RetentionPolicy.canWriteSessionRow`
- `Runtime.RetentionPolicy.planTombstoneResume`
- `Services.ServerAuthSandbox.checkRequestGate`
- `Services.ServerAuthSandbox.dispatchBearer`
- `Services.ServerAuthSandbox.appleCliVerified`
- `Services.ServerAuthSandbox.appleLaunchAllowed`
- `Services.ServerAuthSandbox.dispatchContainer`
- `Services.ServerAuthSandbox.checkEnvelopeLimit`
- `Services.ServerAuthSandbox.policyAllowsPluginBinary`
- `Services.ServerAuthSandbox.mergeSandboxPluginPolicy`
- `Services.ServerAuthSandbox.sandboxEnforcementValid`
- `Services.ServerAuthSandbox.sandboxCanExecPluginBinary`
- `Services.ServerAuthSandbox.beginCeremony`
- `Services.ServerAuthSandbox.finishCeremony`
- `Services.ServerAuthSandbox.beginSession`
- `Services.ServerAuthSandbox.isSessionValid`
- `Services.ServerAuthSandbox.appleNetworkFlag`
- `Services.ServerAuthSandbox.settleApple`
- `Services.ServerAuthSandbox.selectBackend`
- `Services.ServerAuthSandbox.seccompAllowSyscall`
- `Services.ServerAuthSandbox.appleMountsAdmitted`
- `Services.ServerAuthSandbox.safeComponent`
- `Services.ServerAuthSandbox.overlaps`
- `Services.ServingAdmission.close`
- `Services.ServingAdmission.confirm`
- `Services.ContainerSelection.selectAppleArtifacts`
- `Services.ContainerSelection.mayReleaseAppleCustody`
- `Services.ContainerSelection.provesPodmanRoot`
- `Services.ContainerSelection.mayRemoveReopenedPodman`
- `Services.ContainerSelection.mayRemoveColdPodman`
- `Services.ContainerSelection.admitsApple`
- `Services.ContainerSelection.confirmsBrokerShutdown`
- `Services.ContainerSelection.mayUnregisterApple`
- `Services.ContainerSelection.mayAdoptLostPodmanCreate`
- `Services.ContainerSelection.mayRetireOrphanStage`
- `Services.ContainerSelection.provesReopenedPodmanAbsence`
- `Services.MediaToolContainer.admitTool`
- `Services.MediaToolContainer.cacheAdmission`
- `Services.MediaToolContainer.cacheLookup`
- `Services.PluginSystem.matchesCatalogFilter`
- `Services.PluginSystem.searchCatalog`
- `Services.PluginSystem.launchPluginCommand`
- `Services.PluginSystem.launchEventStream`
- `Services.PluginSystem.canRunUnconfined`
- `Services.PluginSystem.planPluginExec`
- `Services.PluginSystem.downloadCatalogPackage`
- `Services.PluginSystem.enabledBindings`
- `Services.PluginSystem.validateManifest`
- `Services.PluginSystem.effectiveExecConfig`
- `Services.PluginSystem.launchPlugin`
- `Services.PluginSystem.overlapsReservedOwnerPath`
- `Services.PluginSystem.canonicalPath`
- `Services.PluginSystem.pathContains`
- `Services.PluginSystem.selectPublishPlan`
- `Services.PublicWebPolicy.consumeContinuation`
- `Services.PublicWebPolicy.stepRedirect`
- `Services.PublicWebPolicy.allowBrowserEgress`
- `Services.TaskKnowledgeModel.reachable`
- `Services.TaskKnowledgeModel.authorizedCorpus`
- `Services.TaskKnowledgeModel.commitAndAdvanceWatermark`

---

## 7. Boundaries Outside Lean 4

The following concerns are tested empirically via `cargo nextest` unit, integration, crash/fault-injection, and cross-platform macOS/Linux runs rather than modeled in Lean:

- OS kernel syscall semantics (`openat`, `flock`, signals, process groups, Seatbelt/Bubblewrap).
- SQLite C engine WAL durability, fsync behavior, and multi-process contention.
- Network socket I/O, TLS handshakes, and live third-party APIs (gated behind `NOKO_TEST_LIVE_*`).
- GPU rendering and native window/tray integration in GPUI (`noko-app`) and macOS Swift helpers (`noko-apple`).

---

## 8. References

- [architecture.md](architecture.md) — Crate boundaries and module ownership
- [decisions.md](decisions.md) — Binding owner decisions `D15`, `D17`, `D18`, `D19`, `D20`, `D21`
- [dependencies.md](dependencies.md) — Lean 4.36.0 and Rust verification toolchain

Coverage is invoked with `bash formal/scripts/coverage.sh Common` or `bash formal/scripts/coverage.sh all`; the latter writes `formal/.lake/oracle-coverage-inventory.tsv` in sorted order. A nonzero status means coverage is incomplete.

### Recursive oracle registrations

Recursive registrations carry `-- oracle-recursion: <kind>; bound; proof` and a named theorem. The shared `Oracle.Fuel` kernel supplies saturation and clamp lemmas. Bounds include watchdog traces at 65,536, Cron window and search fuel at 1,048,576, and recursive value nesting at 4,096. Full-horizon Cron relies on proofs and small-window oracle cases. Coverage reached 818/818; `formal:verify` is green.
