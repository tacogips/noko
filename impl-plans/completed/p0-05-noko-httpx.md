# IMPL-00A Wave 2: noko-httpx Implementation Plan

**Plan ID**: `p0-05-noko-httpx`
**Status**: Completed (Wave 2 — Accepted in IMPL-00A)
**Parent Umbrella**: `impl-plans/active/p0-foundation-http-retry.md`
**Depends On**: `p0-01-workspace-buildinfo-clock`
**Design Reference**: `design-docs/specs/architecture.md` (§§3.1, 5.2); `design-docs/specs/dependencies.md` (§2.3); `design-docs/specs/design-lean-verification.md` (§4.2); `formal/NokoSpec/Foundation/Httpx.lean`; `formal/NokoSpec/Common/WriteRetry.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-httpx`: ephemeral fail-closed HTTP client seam (no cookie jar, no shared default pool, `rustls` with `ring`), explicit redirect policies (`RefuseRedirects`, `AllowHosts`, `FollowRedirects`) with `307`/`308` body-replay refusal, connect-time SSRF `IpGuard` seam, bounded body readers, `Retry-After` parser, and positive-evidence `DispatchTracker` transport observer matching `formal/NokoSpec/Foundation/Httpx.lean` and `Common/WriteRetry.lean`.

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-01-workspace-buildinfo-clock`). This worker touches ONLY `noko-httpx` source/test files and its own progress log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-httpx/src`, `crates/foundation/noko-httpx/tests`, `impl-plans/active/p0-05-noko-httpx.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache` (gitignored Cargo/rustc/mise build and cache outputs)

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-httpx/Cargo.toml`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT enable cookie jars, ambient `std::env` proxy reads, or opaque library redirect following.
- Do NOT treat `AllowHosts([])` as unrestricted `FollowRedirects`: empty `AllowHosts` MUST refuse all redirects with zero forwarded requests.
- Do NOT classify any failure as `Outcome::NotDispatched` without positive pre-admission cancellation (`pre_canceled && !ever_handed_over`) OR observer-backed pre-handoff failure (`observer_attached && !ever_handed_over && pre_handoff_failure_observed && stage <= Stage::Tls`).
- Do NOT use `unsafe` (`unsafe_code = "forbid"`).

---

## 2. Repository Patterns and Formal Specs to Follow

- Authoritative Lean 4 specs: `formal/NokoSpec/Foundation/Httpx.lean:6-135` (`Stage`, `Outcome`, `Event`, `Tracker`, `classify`, `RedirectRules`, `followRedirects`, `allowHosts`, `stripRedirectHeaders`) and `formal/NokoSpec/Common/WriteRetry.lean:4-18`.
- Clock contract: `crates/foundation/noko-clock/src/lib.rs` (`InstantUtc`, `Clock`).
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every file strictly `< 1000` lines).

---

## 3. Deliverables and Contracts

### Files

- `crates/foundation/noko-httpx/src/lib.rs`: re-exports.
- `crates/foundation/noko-httpx/src/error.rs`: `HttpxError`, `RedirectRefusalReason`.
- `crates/foundation/noko-httpx/src/stage.rs`: `Stage` (`None < Dns < Connect < Tls < RequestWriting < RequestWritten < Response`), `Outcome { NotDispatched, Rejected, Unknown }`, `WriteRetryDecision { Retry, Stop, Unknown }`.
- `crates/foundation/noko-httpx/src/observer.rs`: `Event` (all 12 Lean variants), `ErrInfo { pub is_context: bool, pub is_dns: bool }`, `Attempt`.
- `crates/foundation/noko-httpx/src/dispatch.rs`: `DispatchFailure`, `DispatchTracker` (`step`, `run`, `classify`, `not_dispatched`, `outcome`, `write_retry_decision`).
- `crates/foundation/noko-httpx/src/redirect.rs`: `RedirectRules`, `RedirectPolicy` (`RefuseRedirects`, `AllowHosts(Vec<String>)`, `Follow(RedirectRules)`), `RedirectRequest`, `RedirectDecision`, `evaluate_redirect`, `strip_redirect_headers`, `keep_headers`.
- `crates/foundation/noko-httpx/src/ssrf.rs`: `IpGuard` trait and `PublicIpGuard`.
- `crates/foundation/noko-httpx/src/body.rs`: `read_body`, `read_body_prefix`.
- `crates/foundation/noko-httpx/src/retry_after.rs`: `RetryAfterAbove { RejectAbove, ClampAbove }`, `parse_retry_after`.
- `crates/foundation/noko-httpx/src/client.rs`: `ClientOptions` (including optional `tls_config: Option<Arc<rustls::ClientConfig>>` for offline loopback HTTPS tests), `HttpDoer` trait, `HttpxClient` (ephemeral `hyper` + `tokio-rustls` client with custom observed SSRF-guarded connector and manual redirect loop).
- `crates/foundation/noko-httpx/tests/httpx_conformance.rs`: mock-server (`wiremock` + `rcgen`/`tokio-rustls`/`hyper` loopback HTTPS server), dispatch-classification, SSRF, and `proptest` suites.

---

## 4. Key Pitfalls and Required Test Cases

- **Exact Lean 4 alignment (`Httpx.lean` + `WriteRetry.lean`)**:
  - **Canonical effective HTTPS authority normalization (`IMPL00A-DES-REDIRECT-AUTHORITY`)**: Map every HTTPS origin/target URL and every allowlist entry in `hosts` to canonical `<lowercase-host>:<effective-port>` (ASCII-lowercased host, bracketed IPv6 literal such as `[::1]:8443`, omitted HTTPS port normalized to `443`; empty, port-`0`, or malformed entries fail closed and never match). Explicit `host:port` entries match ONLY that exact port and never authorize another port; portless `host` entries normalize to `<lowercase-host>:443` and never authorize non-`443` ports. Both `same_host_only` and `keep_credentials_on_same_host` compare canonical effective HTTPS origin authorities (`origin_authority == target_authority`), NOT hostname alone: `https://example.test` and `https://example.test:443` share `example.test:443`, whereas any port change (`https://example.test:443` -> `https://example.test:8443`) is cross-origin and MUST strip `Authorization`, `Proxy-Authorization`, `Cookie`, and caller `sensitive_headers` on an otherwise eligible hop.
  - **`AllowHosts` vs `Follow` and hop limits (`IMPL00A-DES-REDIRECT-HOP-LIMIT`)**: `AllowHosts(hosts)` checks `normalized_hosts.contains(target_authority)` first, refusing with `Err(HttpxError::RedirectRefused)` and zero forwarded requests whenever `hosts` is empty or the normalized target authority is unlisted, and applies fixed `max_redirects = 10` (refusing at `hop_count >= 10`), `same_host_only = false`, `keep_credentials_on_same_host = false`, `resend_body = false`. `Follow(rules)` with `rules.hosts.is_empty()` imposes no host-list restriction while enforcing HTTPS-only, `!has_userinfo`, configurable `hop_count < rules.max_redirects` (default `10`, refusing whenever `hop_count >= rules.max_redirects`), `same_host_only` (comparing effective HTTPS origin authority), `307`/`308` body-replay refusal when `carries_body && !rules.resend_body`, and header stripping (`authorization`, `proxy-authorization`, `cookie` + `sensitive_headers`) unless `keep_credentials_on_same_host && origin_authority == target_authority`.
  - `DispatchTracker::classify`: `ever_handed_over` is sticky across attempts; `AttemptStart` resets `pre_handoff_failure_observed = false` and `cur = Attempt::default()`; `DnsDone(false) | ConnectDone(false) | TlsFailed` sets `pre_handoff_failure_observed = true`; `ConnHandedOver(reused)` sets `ever_handed_over = true` and advances stage to `RequestWriting`.
  - `PublicIpGuard` MUST reject IPv4 loopback, RFC1918, link-local (`169.254.0.0/16`), CGNAT (`100.64.0.0/10`), multicast, broadcast, unspecified, reserved/doc ranges, AND IPv6 loopback, unspecified, ULA (`fc00::/7`), link-local (`fe80::/10`), multicast, AND IPv4-mapped IPv6 (`::ffff:0:0/96`) checked against IPv4 rules.
  - `read_body`: stop reading as soon as `limit + 1` bytes arrive, drop partial buffer, return `Err(HttpxError::BodyTooLarge { limit })`.
  - `parse_retry_after`: parse non-negative integer delta-seconds and IMF-fixdate RFC 2822/9110 dates; past date -> `Some(Duration::ZERO)`; invalid -> `None`; above `max_delay` -> `None` (`RejectAbove`) or `Some(max_delay)` (`ClampAbove`).
- **Test cases (input -> expected)**:
  - `Set-Cookie` from `wiremock` server -> NOT echoed on subsequent requests from same `HttpxClient`.
  - Default `RefuseRedirects` -> returns `3xx` response unfollowed.
  - `AllowHosts([])` on eligible bodyless HTTPS `302` -> `Err(HttpxError::RedirectRefused)` with zero forwarded requests; `Follow(RedirectRules::default())` (empty `hosts`) on same eligible HTTPS `302` -> follows while stripping `Authorization`/`Proxy-Authorization`/`Cookie` and rejecting `http://`, userinfo, and `hop_count >= 10`.
  - **Cross-port credential & allowlist authority tests (`IMPL00A-DES-REDIRECT-AUTHORITY`)**:
    - Bodyless HTTPS `302` from `https://example.test:443` to `https://example.test:8443` under `Follow` (empty `hosts`, `same_host_only = false`, `keep_credentials_on_same_host = true`) -> follows hop while stripping `Authorization`, `Proxy-Authorization`, `Cookie`, and caller `sensitive_headers`; same effective origin `https://example.test` -> `https://example.test:443` -> retains them.
    - Bodyless HTTPS `302` to `https://example.test:8443` under `AllowHosts(["example.test:443"])` and separately under `AllowHosts(["example.test"])` -> `Err(HttpxError::RedirectRefused)` with zero forwarded requests.
  - **Hop-limit boundary tests (`IMPL00A-DES-REDIRECT-HOP-LIMIT`)**: `Follow` with `max_redirects = 11` permits an eligible hop at `hop_count = 10` and refuses at `hop_count = 11`; default `Follow` (`max_redirects = 10`) and `AllowHosts` refuse at `hop_count = 10`.
  - **Mandatory 307/308 body-replay test (live loopback TLS via `rcgen` + `hyper` + `tokio-rustls`)**: `POST` with non-empty body to port-qualified allowlisted HTTPS origin (`AllowHosts([format!("127.0.0.1:{target_port}")])` or `localhost:{target_port}`) returning `307` and `308` -> `Err(HttpxError::RedirectRefused)` and **zero requests** received by the redirect target server.
  - `PublicIpGuard` on `127.0.0.1`, `10.0.0.1`, `169.254.169.254`, `100.64.0.1`, `::1`, `fc00::1`, `fe80::1`, `::ffff:127.0.0.1` -> `Err(SsrfBlocked)`; on `93.184.216.34` / `2606:2800:220:1::1` -> `Ok(())`; live dial to loopback with `PublicIpGuard` enabled -> blocked at connect time before TCP dial.
  - `read_body` at exact `limit` -> `Ok`; `limit + 1` -> `Err(BodyTooLarge)`; `read_body_prefix` on oversize -> `Ok((prefix_of_len_limit, true))`.
  - `parse_retry_after`: delta-seconds, IMF-fixdate, past date, malformed string, above `max_delay` under `RejectAbove` vs `ClampAbove`.
  - Dispatch classification: pre-admission cancelled `CancellationToken` (no observer) -> zero transport attempts and `Outcome::NotDispatched`; observed connect refusal / TLS failure with zero hand-over -> `Outcome::NotDispatched`; late post-admission cancellation without observer or dropped response after connection hand-over / pooled reuse -> `Outcome::Unknown` and `write_retry_decision == Unknown` (never `Retry`).
  - `proptest`: random `Event` sequences preserve stage monotonicity (`stage >= last_stage` and non-decreasing across steps when `!pre_canceled`) and exact `outcome_notDispatched_iff` characterization from `Httpx.lean:171-178`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-httpx --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-httpx -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-httpx --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-httpx --locked` -> all unit, mock-server (HTTP + loopback HTTPS), SSRF, dispatch, and `proptest` suites pass.

### Completion Criteria

- [x] All `noko-httpx` modules implemented matching `formal/NokoSpec/Foundation/Httpx.lean` and `Common/WriteRetry.lean`
- [x] Canonical effective HTTPS authority normalization, cross-port credential stripping, port-qualified allowlist refusal, hop-limit boundaries (`Follow` configurable default `10`, `AllowHosts` fixed `10`), mandatory `307`/`308` HTTPS body-replay refusal, `AllowHosts([])` refusal, SSRF IP guard, and positive-evidence `DispatchTracker` tests pass under `--locked`
- [x] Every file strictly `< 1000` lines; zero `unsafe`; zero `std::env` in `src/`; `fmt`, `clippy`, `nextest` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored for Wave 2 parallel execution after `p0-01-workspace-buildinfo-clock`, synchronized with Step 3 finding `IMPL00A-DES-03`.

### Session: 2026-11-28 (Step 4 Plan Reconciliation)
- Synchronized with accepted design findings `IMPL00A-DES-REDIRECT-AUTHORITY` (canonical `<lowercase-host>:<effective-port>` authority normalization and cross-port credential/allowlist counterexamples) and `IMPL00A-DES-REDIRECT-HOP-LIMIT` (configurable `Follow` hop limit defaulting to `10` vs fixed `10` for `AllowHosts`), and declared `artifactRoots: ["target", ".mise/cache"]`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented and reviewed the scoped HTTP transport, redirect and dispatch policies, body limits, SSRF guard and Retry-After parsing, with live TLS and property coverage. Corrected malformed allowlist entries, raw redirect userinfo, bounded prefix reads and overflow handling.
- Scoped locked check, format check and clippy passed; nextest passed 19 tests. Complete logs are in `tmp/impl-00a-p0-foundation-part-a/p0-05-noko-httpx/verification/` (`gate2-*`). Formal review and workflow finalization remain downstream.

### Session: 2026-11-28 (Test Integrity Revisions)
- Addressed TI-HTTPX-001 with live HTTPS 302 allowlist refusal and follow/header assertions, and direct insecure and userinfo redirect checks. Addressed TI-HTTPX-002 with all event payloads and varied tracker/error inputs in the dispatch property test, plus successful DNS/connect evidence coverage.
- The four scoped locked checks passed; nextest passed 21 tests. Complete logs are in `tmp/impl-00a-p0-foundation-part-a/p0-05-noko-httpx/verification/` (`ti-final-*`). Independent re-review remains downstream.

### Session: 2026-11-28 (Adversarial Review Revisions)
- Addressed ADV-HTTPX-001 by restricting followed statuses and clearing bodies and content headers on 301/302/303 while preserving GET and HEAD methods. Live TLS regressions cover status and method boundaries, including GET with a body.
- Addressed ADV-HTTPX-002 by aligning IPv4 and IPv6 public-address filtering with the formal public IP policy and adding regression examples.
- Scoped locked check, format check and clippy passed; nextest passed 23 tests. Complete logs are in `tmp/impl-00a-p0-foundation-part-a/p0-05-noko-httpx/verification/` (`adv-final2-*`). Independent re-review remains downstream.
