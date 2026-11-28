# P0 Foundation: noko-httpx and noko-retry Implementation Plan

**Plan ID**: `p0-foundation-http-retry`
**Status**: Ready (Owner-Authorized for `IMPL-00A` Phase 0 Part A; split into executable child plans `p0-05-noko-httpx` and `p0-06-noko-retry`)
**Design Reference**: `design-docs/specs/architecture.md#31-layer-0-foundation-crates`, `#52-security-invariants`, `#71-binding-global-d17--d21-production-start-gate`; `design-docs/specs/dependencies.md#23-http-graphql-webauthn-crypto-and-web-parsing`; `design-docs/specs/design-lean-verification.md#42-foundationhttpxlean`, `#43-foundationretrylean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Owner Authorization (`IMPL-00A`)

This umbrella plan specifies `noko-httpx` (ephemeral fail-closed HTTP client seam, body-replay-safe redirect policies, SSRF connect-time IP guard seam, bounded body readers, `Retry-After` parsing, and positive-evidence transport dispatch classification) and `noko-retry` (idempotent-only saturating exponential backoff with jitter and cancellation), governed by `formal/NokoSpec/Foundation/Httpx.lean`, `formal/NokoSpec/Foundation/Retry.lean`, and `formal/NokoSpec/Common/WriteRetry.lean`.

**Scoped Owner Authorization (`IMPL-00A`)**: All 8 planning and Lean 4 specification waves (858 theorems) are merged on `main`, and the project owner has explicitly authorized executing Phase 0 Part A (`IMPL-00A`) immediately while `GATE-0` and `W8-REC-06` remain open and tracked separately (`design-docs/specs/architecture.md` §§7.1–7.2). Execution is decomposed into two parallel Wave 2 child plans depending on `p0-01-workspace-buildinfo-clock`:
- `impl-plans/completed/p0-05-noko-httpx.md` (`noko-httpx`)
- `impl-plans/completed/p0-06-noko-retry.md` (`noko-retry`)

### Scope

- **Included**: `crates/foundation/noko-httpx` and `crates/foundation/noko-retry` (both inheriting `[lints] workspace = true` with `unsafe_code = "forbid"`).
- **Excluded**: Per-tool error envelopes, concrete API host allowlists, and domain retry-safe method sets (owned by Layer 3 tool crates); RSS/Atom/HTML parsing (`noko-publicweb` / `noko-tool-web`).

### Non-Goals and Pitfalls to Avoid

- NEVER enable cookie jars or shared default connection pools across clients in `noko-httpx`.
- NEVER follow body-preserving `307`/`308` redirects when `resend_body == false` (even to an allowlisted HTTPS host) — refuse with `HttpxError::RedirectRefused` and send zero requests to the redirect target.
- NEVER classify an admitted failed request as `Outcome::NotDispatched` without positive pre-handoff failure evidence (`dns`, `connect`, or `tls`) and zero connection hand-over; missing observer, pooled keep-alive reuse without pre-handoff proof, or late unobserved cancellation MUST classify as `Outcome::Unknown`.
- NEVER retry non-idempotent operations (`idempotent == false`) in `noko-retry`.

---

## 2. Deliverables and Module Specifications

### Task 1: `noko-httpx` — Ephemeral Client, Redirect Policies, SSRF Seam, and Bounded Bodies

- **Files**: `crates/foundation/noko-httpx/Cargo.toml`, `crates/foundation/noko-httpx/src/{lib.rs,error.rs,client.rs,redirect.rs,ssrf.rs,body.rs,retry_after.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/Httpx.lean` (`RedirectRules`, `RefuseRedirects`, `AllowHosts`, `FollowRedirects`).
- **Public API**:
  - Enum `HttpxError` (`thiserror::Error`): `BodyTooLarge { limit: u64 }`, `RedirectRefused { reason: RedirectRefusalReason }`, `SsrfBlocked { ip: IpAddr }`, `Cancelled`, `Transport { failure: DispatchFailure, #[source] source: Box<dyn Error + Send + Sync> }`.
  - Struct `RedirectRules`: `hosts: Vec<String>`, `same_host_only: bool`, `keep_credentials_on_same_host: bool`, `resend_body: bool` (default `false`), `sensitive_headers: Vec<HeaderName>`, `max_redirects: usize` (default `10`).
  - Enum `RedirectPolicy`: `RefuseRedirects` (default), `AllowHosts(Vec<String>)` (requires explicit canonical effective HTTPS authority `<lowercase-host>:<effective-port>` match—portless entries normalize to `host:443`, port-qualified entries never authorize another port, empty `AllowHosts([])` refuses all redirects with zero forwarded requests—with fixed `max_redirects = 10` refusing at `hop_count >= 10`, `same_host_only = false`, `keep_credentials_on_same_host = false`, `resend_body = false`), `Follow(RedirectRules)` (an empty `hosts` filter imposes no host-list restriction while all other redirect guards still apply: configurable `max_redirects` defaulting to `10` refusing at `hop_count >= max_redirects`, canonical effective HTTPS origin checks for `same_host_only` and `keep_credentials_on_same_host` so any port change strips sensitive headers). Convenience constructor `RedirectPolicy::allow_hosts(hosts)` constructs `RedirectPolicy::AllowHosts(hosts)`.
  - Trait `IpGuard: Send + Sync` (`fn validate_ip(&self, ip: IpAddr) -> Result<(), HttpxError>`) plus `PublicIpGuard` rejecting loopback, RFC1918, link-local (`169.254.0.0/16`, `fe80::/10`), ULA (`fc00::/7`), CGNAT (`100.64.0.0/10`), multicast, and unspecified addresses at connect time on every hop.
  - Struct `ClientOptions`: `timeout: Option<Duration>`, `header_timeout: Option<Duration>`, `redirect: RedirectPolicy`, `ip_guard: Option<Arc<dyn IpGuard>>`, `tls_config: Option<Arc<rustls::ClientConfig>>` (for offline loopback HTTPS tests; no ambient `std::env` proxy option in `IMPL-00A`).
  - Trait `HttpDoer: Send + Sync` (test injection seam) and `HttpxClient` implementing the direct ephemeral `hyper`/`hyper-util`/`tower` + `tokio-rustls`/`rustls` (`ring` backend, never `aws-lc-rs`) observed transport with custom SSRF-guarded connector, manual redirect loop, no cookie store, and no ambient proxy reads (see `impl-plans/completed/p0-05-noko-httpx.md`).
  - Bounded readers: `read_body(resp, limit: u64) -> Result<Vec<u8>, HttpxError>` (reading `limit + 1` bytes triggers `BodyTooLarge` and discards partial bytes) and `read_body_prefix(resp, limit: u64) -> Result<(Vec<u8>, bool), HttpxError>` (keeps prefix, drains rest).
  - `Retry-After` parser: `RetryAfterAbove { RejectAbove, ClampAbove }` and `parse_retry_after(headers, now: InstantUtc, max_delay: Duration, above: RetryAfterAbove) -> Option<Duration>` supporting delta-seconds and IMF-fixdate HTTP dates.
  - Header helper: `keep_headers(headers, names) -> HeaderMap`.

### Task 2: `noko-httpx` — Positive-Evidence Transport Observer and Dispatch Classification

- **Files**: `crates/foundation/noko-httpx/src/{dispatch.rs,stage.rs,observer.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/Httpx.lean` (`Stage`, `Outcome`, `Event`, `Tracker`, `classify`, `notDispatched`, `outcome`) and `Common/WriteRetry.lean`.
- **Public API**:
  - Ordered enum `Stage`: `None < Dns < Connect < Tls < RequestWriting < RequestWritten < Response`.
  - Enum `Outcome`: `NotDispatched`, `Rejected`, `Unknown`.
  - Struct `DispatchFailure { pub stage: Stage, pub last_stage: Stage, pub bytes_written: bool, pub reused_conn: bool, pub status: Option<u16> }` with methods `not_dispatched(&self) -> bool` and `outcome(&self) -> Outcome`.
  - Struct `DispatchTracker` attached to the custom `hyper`/`tower` connector/dispatcher layer per request:
    - Records `pre_canceled`, `observer_attached`, `ever_handed_over`, `pre_handoff_failure_observed`, `best_stage`, and current attempt `Stage`.
    - Enforces exact `Foundation.Httpx` partition on failure (`status = None`):
      1. `pre_canceled == true && !ever_handed_over` (zero transport attempts admitted) -> `Outcome::NotDispatched` regardless of `observer_attached`.
      2. `!pre_canceled && observer_attached && !ever_handed_over && pre_handoff_failure_observed && stage <= Stage::Tls` -> `Outcome::NotDispatched`.
      3. All other failures (`ever_handed_over == true`, `!observer_attached` on admitted request, pooled connection reuse without pre-handoff failure proof, late unobserved cancellation) -> `bytes_written = true`, `Outcome::Unknown` (never retry-safe for writes).
    - On any received HTTP response (`status = Some(code)`) -> `stage = Stage::Response`, `Outcome::Rejected`.

### Task 3: `noko-retry` — Backoff, Jitter, and Cancellation-Aware Retry Loop

- **Files**: `crates/foundation/noko-retry/Cargo.toml`, `crates/foundation/noko-retry/src/{lib.rs,policy.rs,jitter.rs,loop_exec.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/Retry.lean` (`Policy`, `Jitter`, `Verdict`, `StopReason`, `backoff`, `next`, `run`).
- **Public API**:
  - Enum `Jitter`: `None`, `Deterministic { fraction_bps: u32 }` (integer ms formula `d + d * fraction_bps * ((attempt + 1) % 3) / 20_000`, re-capped by `cap_delay`), `Uniform { lo_bps: u32, hi_bps: u32, sample: Arc<dyn Fn() -> f64 + Send + Sync> }` (integer ms formula `d * factor_bps / 10_000`, re-capped by `cap_delay`).
  - Struct `RetryPolicy`: `max_attempts: u32` (clamped `>= 1`), `base_delay: Duration`, `max_delay: Option<Duration>` (`Some(Duration::ZERO)` caps at zero; `None` saturates at `MAX_DURATION_MS = 2^62` ms), `max_elapsed: Option<Duration>`, `max_exponent: u32` (`0` = uncapped exponent), `jitter: Jitter`.
  - Struct `Verdict { pub retryable: bool, pub retry_after: Option<Duration> }`.
  - Enum `StopReason`: `NotStarted`, `NonRetryable`, `RetryDisabled`, `RetryExhausted`, `MethodNotRetryable`, `Canceled`, `Succeeded`.
  - Struct `RetryStats { pub request_attempts: u32, pub retry_attempts: u32, pub backoff_total: Duration, pub stop_reason: StopReason }`.
  - Enum `RetryError<E>`: `NotStarted`, `Operation(E)` (makes pre-cancellation zero-attempt outcome type-safe without fabricating `E`).
  - Pure functions matching `Foundation.Retry`: `Policy::backoff(&self, attempt: u32) -> Duration`, `Policy::next(&self, attempt: u32, idempotent: bool, verdict: &Verdict, elapsed: Duration) -> (Duration, StopReason)` (with strict precedence `!verdict.retryable -> NonRetryable` before `!idempotent -> MethodNotRetryable`, and `Retry-After` capped by `max_delay` only, returning `RetryExhausted` when positive `max_elapsed` is exceeded by `elapsed + retry_after_delay`).
  - Async driver: `execute<T, E, F, Fut>(clock: &dyn Clock, cancel: CancellationToken, policy: &RetryPolicy, idempotent: bool, classify: impl Fn(&E) -> Verdict, op: F) -> (Result<T, RetryError<E>>, RetryStats)`.

---

## 3. Invariants and Required Test Cases

- **`noko-httpx` redirect & body tests** (using local `wiremock` / `axum` test servers):
  - Response `Set-Cookie` is NOT echoed on subsequent requests from the same client.
  - Default `RefuseRedirects` returns `3xx` unfollowed.
  - `AllowHosts` strips `Authorization`, `Proxy-Authorization`, `Cookie`, and caller `sensitive_headers` on eligible bodyless `301`/`302`/`303` hops; rejects `http://`, URL userinfo (`https://u:p@host`), unlisted hosts, and `> 10` hops.
  - **Mandatory 307/308 body-replay test**: `POST` with non-empty body to allowlisted HTTPS server returning `307` or `308` -> fails with `HttpxError::RedirectRefused` and records **zero requests** arriving at the redirect target.
  - `read_body` exact at `limit` -> `Ok`; `limit + 1` -> `Err(BodyTooLarge)`.
  - `parse_retry_after`: delta-seconds, IMF-fixdate, past date, invalid header, above `max_delay` under `RejectAbove` vs `ClampAbove`.
- **`noko-httpx` dispatch classification tests**:
  - **Pre-admission cancellation**: `CancellationToken` already cancelled before transport admission (no observer attached) -> zero transport attempts and `Outcome::NotDispatched`.
  - **Observed pre-handoff failure**: DNS/connect refusal observed by transport observer with zero hand-over -> `Outcome::NotDispatched`.
  - **Late/post-admission cancellation & pooled reuse**: cancellation observed after transport admission with no observer, or dropped response after pooled connection checkout / HTTP/2 `connHandedOver` -> `Outcome::Unknown` and zero write retries under `WriteRetry`.
  - Stage monotonicity property test (`proptest`) over random observer event sequences across multiple attempts.
- **`noko-retry` tests** (using `noko-clock::FakeClock`):
  - `idempotent = false` with `verdict.retryable = true` -> executes 1 attempt, `StopReason::MethodNotRetryable`, zero sleeps; `idempotent = false` with `verdict.retryable = false` -> executes 1 attempt, `StopReason::NonRetryable`, zero sleeps (`NonRetryable` precedes `MethodNotRetryable`).
  - Pre-cancelled `CancellationToken` -> 0 attempts, `Err(RetryError::NotStarted)`, `StopReason::NotStarted`.
  - `max_delay = Some(Duration::ZERO)` -> every computed backoff is `0`.
  - Huge `attempt` / `base_delay` with `max_delay = None` -> saturates cleanly at `MAX_DURATION_MS = 2^62` ms (or `max_delay` when `Some`), never panics or wraps.
  - `Retry-After` capped by `max_delay` only; when `max_elapsed > 0` and `elapsed + capped_retry_after > max_elapsed` (e.g., `elapsed = 90 ms`, `max_elapsed = 100 ms`, `retry_after = 20 ms`) -> stops immediately with `StopReason::RetryExhausted` (never clamps to remaining elapsed budget).
  - Cancellation during backoff sleep -> stops cleanly with `StopReason::Canceled` and leaves `backoff_total` unchanged.

---

## 4. Module Status and Dependencies

| Task / Module | Target Path | Depends On | Status |
|---------------|-------------|------------|--------|
| `noko-httpx` client, redirect, SSRF, body | `crates/foundation/noko-httpx/src/{client,redirect,ssrf,body,retry_after}.rs` | `p0-foundation-workspace`, `Foundation/Httpx.lean` | NOT_STARTED |
| `noko-httpx` transport observer & classifier | `crates/foundation/noko-httpx/src/{dispatch,stage,observer}.rs` | Task 1 | NOT_STARTED |
| `noko-retry` policy, jitter, async loop | `crates/foundation/noko-retry/src/*.rs` | `p0-foundation-workspace`, `Foundation/Retry.lean` | NOT_STARTED |

---

## 5. Verification Commands and Completion Criteria

Executed only after the global D17 gate is satisfied:

- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-httpx -p noko-retry` -> all unit, mock-server, and `proptest` suites pass.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-httpx -p noko-retry --all-targets -- -D warnings` -> exits `0`.
- `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest` -> confirms `unsafe_code = "forbid"` and Foundation boundary compliance.

### Completion Criteria

- [ ] Global D17 cross-domain gate satisfied before execution
- [ ] `noko-httpx` enforces 307/308 body-replay refusal, SSRF IP guard seam, and positive-evidence `NotDispatched` / fail-closed `Unknown` classification
- [ ] `noko-retry` matches `Foundation/Retry.lean` saturating backoff, jitter, and idempotent-only invariants
- [ ] All tests, `proptest` suites, clippy, and archtest pass on macOS and Linux

---

## 6. Progress Log

### Session: 2026-11-28 (Wave 1 Planning)
**Tasks Completed**: Plan authored against accepted design docs (`architecture.md`, `dependencies.md`, `design-lean-verification.md`).
**Blockers**: Execution gated by Global D17 Prerequisite.

### Session: 2026-11-28 (Step 4 Plan Reconciliation)
**Tasks Completed**: Reconciled Task 1 with `IMPL00A-DES-HTTP-TRANSPORT` (removed superseded `reqwest` wrapper and `use_proxy_from_env` option in favor of the direct observed `hyper`/`hyper-util`/`tower` + `tokio-rustls`/`rustls` (`ring`) contract in `p0-05-noko-httpx.md`) and synchronized canonical effective HTTPS authority / hop-limit wording (`IMPL00A-DES-REDIRECT-AUTHORITY`, `IMPL00A-DES-REDIRECT-HOP-LIMIT`).

## Related Plans

- **Depends On**: `p0-foundation-workspace.md`, `w1-lean-httpx-retry.md`, Global D17 gate
- **Next**: `p0-foundation-sqlite-process.md`, `p0-foundation-cron-cliargs.md`
