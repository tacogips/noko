# IMPL-02 Wave 2: HTTP Transport, Bounded SSE Streaming, and WriteRetry Gate

**Plan ID**: `p2-04-httpturn-transport`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p2-aiagents-core-drivers.md`
**Depends On**: `p2-01-workspace-core-contracts`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1 item 2, 5.2, 6, 7.1, 8.1 item 3); `formal/NokoSpec/Common/WriteRetry.lean`

---

## 1. Intent, Context, and Ownership

Implement the `noko-httpx`-backed HTTP/SSE transport (`HttpxTransport`), incremental SSE line framer with `60s` per-chunk idle timeout and `16 MiB` line cap, redaction-before-truncation error reader (`64 KiB` read -> redacted `500`-char excerpt), and fail-closed `NokoSpec.Common.WriteRetry.decide` retry engine (`src/driver/httpturn/`) inside `crates/ai-agents/noko-ai-agents`. Runs in parallel with `p2-02`, `p2-03`, and `p2-05` in Wave 2 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/driver/httpturn`, `crates/ai-agents/noko-ai-agents/tests/httpturn_transport.rs`, `impl-plans/active/p2-04-httpturn-transport.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT use `reqwest` or edit `crates/foundation/noko-httpx/*`, `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/driver/mod.rs`, or sibling Wave 2 modules.
- Do NOT retry ANY request after caller cancellation, after `bytes_written == true`, or on ANY received HTTP response (`stage == Response`, including `408`/`409`/`429`/`5xx`).
- Do NOT call `std::env::*` anywhere under `src/`; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Full-class `3xx` check before body read & cancellation wrapping `HttpxClient::execute` + `read_body`: `crates/sdk/noko-google-auth/src/http_auth.rs:27-71`.
- `HttpxClient` cancellation mapping (`HttpxError::Transport` returned on pre/mid-dispatch cancel): `crates/foundation/noko-httpx/src/client.rs:181,207,268,316,334-343`.
- `noko-httpx` `Stage`, `DispatchFailure`, `WriteRetryDecision`, `read_body`, `read_body_prefix`, `parse_retry_after`: `crates/foundation/noko-httpx/src/{lib,stage,dispatch}.rs`.
- Saturating exponential backoff: `crates/foundation/noko-retry/src/lib.rs` (`sat_mul_pow2_ms`, `cap_delay_ms`).
- Formal `WriteRetry` laws: `formal/NokoSpec/Common/WriteRetry.lean:1-33`.

---

## 3. Deliverables and Pinned Contracts

Split across `src/driver/httpturn/{mod,retry,transport,sse}.rs`:
- **Exact `WriteRetry` gate (`retry.rs`)**:
  - `pub enum DispatchStage { BeforeSend, Sending, Response }`
  - `pub enum RetryDecision { Retry, Stop, Unknown }`
  - `pub fn decide(stage: DispatchStage, bytes_written: bool, safe_method: bool) -> RetryDecision`: exact match to `WriteRetry.lean`:
    - `if bytes_written { RetryDecision::Unknown }`
    - `else if stage == DispatchStage::Response { RetryDecision::Stop }`
    - `else if safe_method { RetryDecision::Retry } else { RetryDecision::Stop }`
  - `pub fn map_httpx_stage(stage: noko_httpx::Stage) -> DispatchStage`: `None|Dns|Connect|Tls => BeforeSend`, `RequestWriting|RequestWritten => Sending`, `Response => Response`.
  - `pub fn backoff_delay_ms(policy: &RetryPolicy, attempt_index: u32) -> u64`: uses clamped `RetryPolicy` (`max_attempts` in `1..=10`, delays in `0..=60_000`) and `noko_retry::{sat_mul_pow2_ms, cap_delay_ms}` -> `min(initial * 2^(attempt-1), max)`.
- **Buffered & Streaming Transport (`transport.rs`)**:
  - `pub struct HttpRequest { pub method: http::Method, pub url: String, pub headers: http::HeaderMap, pub body: bytes::Bytes, pub timeout: Option<Duration> }`.
  - `pub struct BufferedHttpResponse { pub status: u16, pub headers: http::HeaderMap, pub body: Vec<u8> }`.
  - `pub enum HttpBodyStream { Incoming(hyper::body::Incoming), Chunks(tokio::sync::mpsc::Receiver<Result<bytes::Bytes, String>>) }` (allows deterministic unit testing of stalled/chunked/oversized SSE streams without network I/O!).
  - `pub struct StreamingHttpResponse { pub status: u16, pub headers: http::HeaderMap, pub body: HttpBodyStream }`.
  - `pub enum TransportFailure { Cancelled, RedirectRefused { status: u16 }, Transport { stage: DispatchStage, bytes_written: bool, message: String }, BodyTooLarge { limit: u64 }, IdleTimeout, BodyIo(String) }`.
  - `pub trait StreamingHttpTransport: Send + Sync`:
    - `fn send_buffered<'a>(&'a self, req: HttpRequest, max_body_bytes: u64, cancel: &'a CancellationToken) -> BoxFuture<'a, Result<BufferedHttpResponse, TransportFailure>>`
    - `fn send_streaming<'a>(&'a self, req: HttpRequest, cancel: &'a CancellationToken) -> BoxFuture<'a, Result<StreamingHttpResponse, TransportFailure>>`
  - `pub struct HttpxTransport` implementing `StreamingHttpTransport` atop `noko_httpx::HttpxClient::new(ClientOptions { redirect: RedirectPolicy::RefuseRedirects, .. })`:
    1. Check `cancel.is_cancelled()` up front -> `Err(TransportFailure::Cancelled)`.
    2. Execute `client.execute(request, cancel).await`.
    3. **CRITICAL**: Check `cancel.is_cancelled()` AGAIN immediately on `Err(HttpxError::Cancelled | HttpxError::Transport { .. })` and return `Err(TransportFailure::Cancelled)` BEFORE mapping to `DispatchStage` / consulting `WriteRetry::decide`!
    4. Check `response.status().is_redirection()` (`300..=399`) BEFORE reading ANY body bytes -> `Err(TransportFailure::RedirectRefused { status })`.
    5. For `send_buffered`, race `noko_httpx::read_body(response, max_body_bytes)` against `cancel.cancelled()`.
- **Retryable execution helpers (`mod.rs`)**:
  - `pub async fn execute_buffered_with_retry(transport: &dyn StreamingHttpTransport, req: HttpRequest, max_body_bytes: u64, safe_method: bool, policy: RetryPolicy, clock: &dyn Clock, cancel: &CancellationToken) -> Result<BufferedHttpResponse, TransportFailure>`
  - `pub async fn execute_streaming_with_retry(transport: &dyn StreamingHttpTransport, req: HttpRequest, safe_method: bool, policy: RetryPolicy, clock: &dyn Clock, cancel: &CancellationToken) -> Result<StreamingHttpResponse, TransportFailure>`
  - Both sleep between eligible retries via `clock.sleep(Duration::from_millis(backoff_delay_ms(..)))` raced against `cancel.cancelled()`.
  - `pub async fn read_error_excerpt(body: HttpBodyStream, redactor: &Redactor, cancel: &CancellationToken) -> Result<String, TransportFailure>`: reads at most `64 KiB` (`65_536` bytes), runs `redactor.redact_str(...)` on the FULL read body **BEFORE** truncating to `500` chars.
- **Incremental SSE Parser (`sse.rs`)**:
  - Constants: `MAX_SSE_LINE_BYTES = 16 * 1024 * 1024` (`16 MiB`), `SSE_IDLE_TIMEOUT = Duration::from_secs(60)`.
  - `pub struct SseEvent { pub event: Option<String>, pub data: String }`.
  - `pub async fn consume_sse<F>(body: HttpBodyStream, idle_timeout: Duration, max_line_bytes: usize, clock: &dyn Clock, cancel: &CancellationToken, on_event: F) -> Result<(), TransportFailure>`:
    - Reads frames via `http_body_util::BodyExt::frame()` (or mock `mpsc` chunks), racing EACH frame against BOTH `cancel.cancelled()` AND `clock.sleep(idle_timeout)`.
    - Enforces `max_line_bytes` BEFORE line accumulation (rejecting unterminated `> 16 MiB` lines immediately with `BodyTooLarge`).
    - Handles `\n` and `\r\n`, ignores SSE comments (`:`), accumulates multi-line `data:` fields joined with `\n`, flushes on blank line and EOF.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - `HttpxClient::execute` returns `HttpxError::Transport { failure: DispatchFailure { stage: Stage::None, bytes_written: false, .. }, .. }` when cancelled before handoff! Failing to check `cancel.is_cancelled()` before `decide(...)` causes an illegal retry on a cancelled safe request.
  - `HttpxClient` under `RedirectPolicy::RefuseRedirects` returns `Ok(Response)` for `3xx` instead of `Err(RedirectRefused)`. You MUST check `response.status().is_redirection()` (`300..=399`, not just 5 redirect codes) BEFORE reading body bytes.
  - Truncating an error body to 500 chars BEFORE calling `redactor.redact_str` leaves partial secrets intact when a secret spans byte 500. Always redact the full `<= 64 KiB` body first, THEN truncate cleanly on UTF-8 char boundaries.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/httpturn_transport.rs`)**:
  - `proptest` over all `(DispatchStage, bytes_written, safe_method)` -> `written_never_retries`, `unsafe_never_retries`, `unknown_never_retries`, and `stage == Response` never retries (`WriteRetry.lean`).
  - `execute_streaming_with_retry` / `execute_buffered_with_retry` with mock transport -> (a) `BeforeSend, bytes_written=false, safe_method=true` retries up to `max_attempts` with clamped bounded backoff via `FakeClock`; (b) `BeforeSend, bytes_written=false, safe_method=false` fails in 1 call (`Stop`); (c) `Sending/BeforeSend, bytes_written=true` fails in 1 call (`Unknown`); (d) HTTP `408`/`409`/`429`/`500`/`503` fails in 1 call with zero replay; (e) pre-cancelled and mid-dispatch-cancelled requests fail in 1 call (`Cancelled`) with zero retry.
  - `HttpxTransport` against `wiremock` -> `300`, `302`, `304`, `307`, `308` all return `RedirectRefused` with 1 origin request and 0 follow requests.
  - `consume_sse` -> multi-chunk UTF-8 SSE events parsed accurately; stalled chunk triggers `IdleTimeout` via `FakeClock`; `cancel` aborts promptly; unterminated `> 16 MiB` line returns `BodyTooLarge` immediately.
  - `read_error_excerpt` -> secret spanning character 495..520 is completely redacted (`[REDACTED]`) before 500-char truncation.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/driver/httpturn/*.rs crates/ai-agents/noko-ai-agents/tests/httpturn_transport.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test httpturn_transport --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test httpturn_transport --locked`

### Completion Criteria

- [x] `src/driver/httpturn/` implements `HttpxTransport`, `WriteRetry` gate, SSE framing, and redaction-before-truncation with zero `reqwest`, zero `std::env`, and every `.rs` file `< 1000` lines.
- [x] All unit, `wiremock`, and `proptest` cases in `tests/httpturn_transport.rs` pass under `--locked`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 2 parallel child plan authored for `IMPL-02`).
- **Notes**: Depends only on `p2-01-workspace-core-contracts`; disjoint from `p2-02`, `p2-03`, `p2-05`.

### Session: 2026-11-29 — implementation
- **Status**: Implementation and scoped verification complete; formal review pending.
- **Changes**: Added HTTP transport, conservative retry, bounded SSE framing, and redacted error excerpts with focused integration and property tests.
- **Verification**: All three plan commands exited 0; nextest ran 11 tests with 11 passing. Complete logs: `tmp/impl-02-p2-aiagents/p2-04-httpturn-transport/final-{fmt,clippy,nextest}.log`.
