# IMPL-00A Wave 2: noko-retry Implementation Plan

**Plan ID**: `p0-06-noko-retry`
**Status**: Completed (Wave 2 — Accepted in IMPL-00A)
**Parent Umbrella**: `impl-plans/active/p0-foundation-http-retry.md`
**Depends On**: `p0-01-workspace-buildinfo-clock`
**Design Reference**: `design-docs/specs/architecture.md` (§3.1); `design-docs/specs/design-lean-verification.md` (§4.3); `formal/NokoSpec/Foundation/Retry.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-retry`: idempotent-only retry policy, integer-millisecond saturating exponential backoff (`MAX_DURATION_MS = 2^62` ms), basis-point deterministic and uniform jitter, `Retry-After` elapsed-budget enforcement, and cancellation-aware async retry driver over `noko-clock::Clock`, matching `formal/NokoSpec/Foundation/Retry.lean` exactly.

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-01-workspace-buildinfo-clock`). This worker touches ONLY `noko-retry` source/test files and its own progress log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-retry/src`, `crates/foundation/noko-retry/tests`, `impl-plans/active/p0-06-noko-retry.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache` (gitignored Cargo/rustc/mise build and cache outputs)

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-retry/Cargo.toml`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT clamp `Retry-After` to remaining `max_elapsed`; when `elapsed + capped_retry_after > max_elapsed` (for positive `max_elapsed`), MUST return `StopReason::RetryExhausted`.
- Do NOT saturate uncapped delays to `Duration::MAX`; saturate to `MAX_DURATION_MS = 1u64 << 62` ms per `Retry.lean:4`.
- Do NOT use `unsafe` or `std::env` in `src/`.

---

## 2. Repository Patterns and Formal Specs to Follow

- Authoritative Lean 4 model: `formal/NokoSpec/Foundation/Retry.lean:4-95` (`maxDurationMs`, `satAdd`, `satMulPow2`, `capDelay`, `Jitter`, `Policy`, `backoff`, `retryAfterDelay`, `next`, `runLoop`, `run`) and `#guard` vectors at lines `168-180`.
- Clock contract: `crates/foundation/noko-clock/src/lib.rs` (`Clock`, `FakeClock`).
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every file strictly `< 1000` lines).

---

## 3. Deliverables and Contracts

### Files

- `crates/foundation/noko-retry/src/lib.rs`: re-exports and `MAX_DURATION_MS`.
- `crates/foundation/noko-retry/src/jitter.rs`: `Jitter`, integer-ms basis-point helpers (`sat_add_ms`, `sat_mul_pow2_ms`, `cap_delay_ms`, `apply_jitter_ms`).
- `crates/foundation/noko-retry/src/policy.rs`: `RetryPolicy`, `Verdict`, `StopReason`, `RetryStats`, `RetryError<E>`, pure `backoff_ms`, `backoff`, `retry_after_delay_ms`, `next_ms`, `next`.
- `crates/foundation/noko-retry/src/loop_exec.rs`: async `execute` driver using `noko_clock::Clock` and `tokio_util::sync::CancellationToken`.
- `crates/foundation/noko-retry/tests/retry_conformance.rs`: deterministic `FakeClock`, boundary, and `proptest` suites matching `Retry.lean`.

### Key Public Signatures

- `pub const MAX_DURATION_MS: u64 = 1u64 << 62;`
- `pub enum Jitter { None, Deterministic { fraction_bps: u32 }, Uniform { lo_bps: u32, hi_bps: u32, sample: Arc<dyn Fn() -> f64 + Send + Sync> } }`
- `pub struct RetryPolicy { pub max_attempts: u32, pub base_delay: Duration, pub max_delay: Option<Duration>, pub max_elapsed: Option<Duration>, pub max_exponent: u32, pub jitter: Jitter }`
- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct Verdict { pub retryable: bool, pub retry_after: Option<Duration> }`
- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum StopReason { NotStarted, NonRetryable, RetryDisabled, RetryExhausted, MethodNotRetryable, Canceled, Succeeded }`
- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct RetryStats { pub request_attempts: u32, pub retry_attempts: u32, pub backoff_total: Duration, pub stop_reason: StopReason }`
- `#[derive(Debug, Clone, PartialEq, Eq)] pub enum RetryError<E> { NotStarted, Operation(E) }`
- Pure methods on `RetryPolicy`: `attempts(&self) -> u32`, `backoff_ms(&self, attempt: u32) -> u64`, `backoff(&self, attempt: u32) -> Duration`, `retry_after_delay_ms(&self, ra_ms: u64) -> u64`, `next(&self, attempt: u32, idempotent: bool, verdict: &Verdict, elapsed: Duration) -> (Duration, StopReason)`.
- `pub async fn execute<T, E, F, Fut>(clock: &dyn Clock, cancel: CancellationToken, policy: &RetryPolicy, idempotent: bool, classify: impl Fn(&E) -> Verdict, op: F) -> (Result<T, RetryError<E>>, RetryStats) where F: FnMut(u32) -> Fut, Fut: Future<Output = Result<T, E>>`

---

## 4. Key Pitfalls and Required Test Cases

- **Exact Lean 4 alignment (`Retry.lean`)**:
  - **Stop-reason precedence (`Retry.lean:48-59`)**:
    1. `!verdict.retryable` -> `(0, StopReason::NonRetryable)` (**BEFORE `!idempotent`!**)
    2. `!idempotent` -> `(0, StopReason::MethodNotRetryable)`
    3. `attempts == 1` -> `(0, StopReason::RetryDisabled)`
    4. `attempt + 1 >= attempts` -> `(0, StopReason::RetryExhausted)`
    5. `max_elapsed == Some(e)` with `e > 0` and `elapsed >= e` -> `(0, StopReason::RetryExhausted)`
    6. `verdict.retry_after == Some(ra)`: `d = cap_delay_ms(max_delay, ra)`; if `max_elapsed == Some(e)` with `e > 0` and `elapsed + d > e` -> `(0, StopReason::RetryExhausted)`; else `(d, StopReason::Succeeded)`.
    7. `verdict.retry_after == None`: `(backoff(attempt), StopReason::Succeeded)`.
  - **Integer ms arithmetic**: Use `u128` intermediates and saturate at `MAX_DURATION_MS = 2^62` ms so huge `attempt` / `base_delay` never overflows or panics.
  - **Jitter formulas (`Retry.lean:28-32`)**:
    - `Deterministic { fraction_bps }`: `d + d * fraction_bps * ((attempt + 1) % 3) / 20_000`, then `cap_delay_ms`. Check: `d = 100 ms, attempt = 0, fraction_bps = 5000` -> `125 ms`.
    - `Uniform { lo_bps, hi_bps, sample }`: clamp `sample()` to `[0.0, 1.0]`, map to `factor_bps` in `[lo_bps, hi_bps]`, compute `d * factor_bps / 10_000`, then `cap_delay_ms`.
  - **Pre-sleep / mid-sleep cancellation (`Retry.lean:85, 180`)**: When cancelled before or during sleep, stop immediately with `StopReason::Canceled` and do **NOT** add the cancelled sleep duration to `stats.backoff_total`.
- **Test cases (input -> expected)**:
  - `idempotent = false, retryable = false` -> 1 attempt, `StopReason::NonRetryable`, 0 sleeps.
  - `idempotent = false, retryable = true` -> 1 attempt, `StopReason::MethodNotRetryable`, 0 sleeps.
  - Pre-cancelled `CancellationToken` -> 0 attempts, `Err(RetryError::NotStarted)`, `StopReason::NotStarted`.
  - `max_delay = Some(Duration::ZERO)` -> `backoff` and `retry_after_delay` are always `Duration::ZERO`.
  - Huge `attempt = u32::MAX`, `base_delay = Duration::from_secs(1_000_000)`, `max_delay = None` -> saturates cleanly at `Duration::from_millis(MAX_DURATION_MS)` (`2^62` ms), never panics.
  - Deterministic jitter in `RetryPolicy::backoff` (`base_delay = 100 ms, max_delay = None, max_exponent = 0, fraction_bps = 5000`, scaling `d = satMulPow2(100, attempt)` before jitter per `Retry.lean:25-32`) -> `attempt = 0` yields `125 ms` (`d = 100`), `attempt = 1` yields `300 ms` (`d = 200`), `attempt = 2` yields `400 ms` (`d = 400`). Separately, the isolated helper `apply_jitter_ms(d = 100, attempt, Deterministic { fraction_bps: 5000 })` -> `attempt = 0` yields `125 ms`, `attempt = 1` yields `150 ms`, `attempt = 2` yields `100 ms`.
  - `elapsed = 90 ms, max_elapsed = Some(100 ms), retry_after = Some(20 ms)` -> `StopReason::RetryExhausted` (0 delay, no clamp).
  - Cancellation during `FakeClock` backoff sleep -> stops with `StopReason::Canceled` and `stats.backoff_total == Duration::ZERO` (not incremented by cancelled sleep).
  - `proptest`: for all generated `(policy, jitter, attempt, ra)`, `backoff <= MAX_DURATION_MS`, `max_delay = Some(cap) => backoff <= cap && retry_after_delay <= cap`, `request_attempts <= max(1, max_attempts)`, and `request_attempts > 0 => retry_attempts < request_attempts`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-retry --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-retry -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-retry --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-retry --locked` -> all unit, `FakeClock`, and `proptest` suites pass.

### Completion Criteria

- [x] `noko-retry` implemented matching `formal/NokoSpec/Foundation/Retry.lean` (precedence, `2^62` ms cap, basis-point jitter, `Retry-After` exhaustion, pre-sleep cancellation accounting)
- [x] All unit, `FakeClock`, and `proptest` cases pass under `--locked`
- [x] Every file strictly `< 1000` lines; zero `unsafe`; zero `std::env` in `src/`; `fmt`, `clippy`, `nextest` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored for Wave 2 parallel execution after `p0-01-workspace-buildinfo-clock`, synchronized with Step 3 finding `IMPL00A-DES-04`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented and reviewed retry policy, jitter, cancellation-aware execution, and conformance tests against `Retry.lean`.
- Scoped locked library check, formatting check, clippy, and nextest passed; nextest ran 8 tests with 0 failures. Logs: `tmp/impl-00a-p0-foundation-part-a/p0-06-noko-retry/`.
- Formal review and workflow finalization remain downstream.
