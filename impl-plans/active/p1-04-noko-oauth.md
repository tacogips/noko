# IMPL-01B Wave 1: crates/sdk/noko-oauth Implementation Plan

**Plan ID**: `p1-04-noko-oauth`
**Status**: Ready (Wave 1, parallelizable with `p1-04a-noko-fsafe-acl`)
**Parent Umbrella**: `impl-plans/active/p1-oauth-googleauth.md`
**Depends On**: None (`p1-01-workspace-sdk-scaffold` and `p1-03-noko-tool-kit` are already landed and verified at HEAD `b481f5c`)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1–1.2, 4.1, 6, 8.1–8.2); `design-docs/specs/dependencies.md`; `design-docs/specs/decisions.md` (`D1`–`D21`); `formal/NokoSpec/Common/WriteRetry.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/sdk/noko-oauth`, the provider-neutral Layer 1 OAuth 2.0 mechanism crate providing:
- Zero-unsafe `SecretString` (`zeroize::Zeroizing<String>`),
- Fallible CSPRNG PKCE (S256) and CSRF `state` generation (`rand_core::TryRngCore` + `os_rng` + `ring::digest::SHA256`),
- Strict RFC 3986 form/query codecs,
- Async loopback HTTP callback listener (`LoopbackListener`),
- Fail-closed no-redirect token endpoint POST (`HttpTransport` + `HttpxOAuthTransport` checking the full `3xx` status class before body processing, carrying `CancellationToken` across both dispatch and response-body buffering, and scrubbing secrets via `noko-redact` before truncation),
- Platform `BrowserOpener` + `TokioProcessSpawner` using frozen `tokio::process::Command` alone (zero `rustix` dependency, explicit `&EnvMap`, `500ms` launch grace raced against `child.wait()` and `cancel.cancelled()`, clean detach with `kill_on_drop(false)`).

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen at HEAD `b481f5c`, and `noko-tool-kit` (`EnvMap`, `ProgressWriter`) is already landed and passing tests. This worker touches ONLY `crates/sdk/noko-oauth/{src,tests}` and its own progress log.

### Write Ownership

- **writePaths**: `crates/sdk/noko-oauth/src`, `crates/sdk/noko-oauth/tests`, `impl-plans/active/p1-04-noko-oauth.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-oauth/Cargo.toml`, sibling crates (`noko-acp`, `noko-tool-kit`, `noko-google-auth`, `noko-fsafe`), `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT add `rustix` to `noko-oauth` or put any Google or provider-specific URLs, tool error codes, or `std::env::var*`/`vars*`/`set_var` reads anywhere in `crates/sdk/noko-oauth/src/`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`), `#[async_trait]`, `secrecy`, or `sha2`.
- Do NOT fall back to a weak PRNG or panic on OS entropy failure; propagate entropy failures as `Err(OAuthError::Entropy(_))`.
- Do NOT exceed 999 lines in any `.rs` file or include `"gateway"` in user-facing text (`D12`).

---

## 2. Repository Patterns to Follow

- Dyn-compatible boxed-future async traits & `Clock`: `crates/foundation/noko-clock/src/lib.rs:Clock` (lines 13–17) and `crates/foundation/noko-httpx/src/client.rs:HttpDoer` (lines 31–37).
- No-redirect HTTP client & cancellation-unaware body reader: `crates/foundation/noko-httpx/src/client.rs:HttpxClient::perform` (lines 87–97, returns `Ok(response)` on `3xx` under `RedirectPolicy::RefuseRedirects`; lines 334–343, wraps cancellation in `HttpxError::Transport`) and `crates/foundation/noko-httpx/src/body.rs:read_body` (lines 7–29, awaits frames without a `CancellationToken`).
- Secret redaction: `crates/foundation/noko-redact/src/lib.rs:Redactor` (lines 14–107).
- Shared `EnvMap` and `ProgressWriter`: `crates/sdk/noko-tool-kit/src/runner.rs` (re-exported in `crates/sdk/noko-tool-kit/src/lib.rs:21`).

---

## 3. Deliverables and Contracts

### Module Layout (Every `.rs` File Strictly `< 1000` Lines)

- `src/lib.rs`: public module exports and re-exports (`SecretString`, `OAuthError`, `RequestError`, `PkceVerifier`, `PkceChallenge`, `generate_pkce`, `generate_pkce_os`, `generate_state`, `generate_state_os`, `percent_encode_rfc3986`, `encode_form`, `build_auth_code_grant`, `build_refresh_token_grant`, `parse_query`, `QueryItem`, `LoopbackConfig`, `LoopbackListener`, `CallbackConn`, `CallbackRequest`, `HttpTransport`, `HttpxOAuthTransport`, `TokenRequest`, `TokenResponse`, `post_form`, `ProcessSpawner`, `TokioProcessSpawner`, `BrowserOpener`, `PlatformBrowserOpener`).
- `src/secret.rs`:
  - `#[derive(Clone)] pub struct SecretString(zeroize::Zeroizing<String>);`
  - Methods: `new(impl Into<String>) -> Self`, `expose_secret(&self) -> &str`, `is_empty(&self) -> bool`, `len(&self) -> usize`, `From<String>`.
  - `Debug` and `Display` ALWAYS emit `"[REDACTED]"` (zero secret bytes exposed).
- `src/error.rs`:
  - `OAuthError { BrowserUnavailable, InvalidInput(String), Entropy(String), Transport(String), RedirectRefused, ResponseTooLarge, Cancelled, Io(String) }`
  - `RequestError { MalformedRequestLine, UnsupportedMethod, UnsupportedVersion, InvalidTarget, MalformedPercentEncoding, InvalidUtf8, HeadTooLarge, IncompleteHead, Io(String) }`
- `src/pkce.rs`:
  - `pub struct PkceVerifier(pub SecretString);`
  - `pub struct PkceChallenge(pub String);`
  - Fallible CSPRNG seam accepting `&mut impl rand_core::TryRngCore`:
    ```rust
    pub fn generate_pkce<R: rand_core::TryRngCore + ?Sized>(
        rng: &mut R,
        bytes: usize,
    ) -> Result<(PkceVerifier, PkceChallenge), OAuthError>;
    pub fn generate_pkce_os(bytes: usize) -> Result<(PkceVerifier, PkceChallenge), OAuthError>;
    pub fn generate_state<R: rand_core::TryRngCore + ?Sized>(
        rng: &mut R,
    ) -> Result<SecretString, OAuthError>;
    pub fn generate_state_os() -> Result<SecretString, OAuthError>;
    ```
  - Enforces `bytes` in `{32, 48}` (else `OAuthError::InvalidInput`); encodes verifier and 32-byte state with `base64::engine::general_purpose::URL_SAFE_NO_PAD`; computes `S256` challenge via `ring::digest::digest(&ring::digest::SHA256, verifier.expose_secret().as_bytes())` -> `URL_SAFE_NO_PAD`; `plain` is NEVER emitted; any `TryRngCore::try_fill_bytes` error returns `Err(OAuthError::Entropy(_))` before constructing/publishing verifier or state. Production entrypoints pass `&mut rand_core::OsRng`.
- `src/codec.rs`:
  - `percent_encode_rfc3986(&str) -> String`: strict unreserved `[A-Za-z0-9\-._~]`, space -> `%20` (never `+`), uppercase hex `%XX`.
  - `encode_form(items: &[(String, String)]) -> String`: deterministic sorted by `(key, value)` with strict RFC 3986 encoding.
  - `build_auth_code_grant` and `build_refresh_token_grant`: sorted deterministic form bodies omitting empty `client_secret`.
  - `parse_query(target: &str) -> Result<Vec<QueryItem>, RequestError>`: validates origin-form target starting with `/` (rejecting absolute URIs, authority-form, `#` fragment, spaces/controls), parses ordered `QueryItem { key, value: Option<String> }` preserving duplicates, bare keys (`?flag`), and literal `+` (NOT decoded as space), strictly rejecting malformed percent-escapes (`%`, `%2`, `%ZZ`) and invalid UTF-8 after percent-decoding.
- `src/listener.rs`:
  - `LoopbackConfig { host: String, port: u16, allow_non_loopback: bool, max_request_bytes: usize }`.
  - `LoopbackListener::bind(cfg)`: accepts ONLY literal IPv4 (`127.0.0.0/8` by default, or any literal IPv4 when `allow_non_loopback == true`) or literal `::1`; rejects hostnames and IPv6 zone IDs (`%`); binds via `tokio::net::TcpSocket` with `set_reuseaddr(true)`; `port == 0` binds ephemeral port and exposes `local_addr()`.
  - `accept_once(clock: &dyn Clock, timeout: Duration, cancel: CancellationToken) -> Result<(CallbackConn, Result<CallbackRequest, RequestError>), OAuthError>`: reads HTTP request head up to `max_request_bytes` (`16_384` Google / `8_192` Wrike) until `\r\n\r\n`, NEVER reads request body, validates UTF-8 and strictly 3 space-separated tokens (`GET`, origin-form `target`, `HTTP/1.1` or `HTTP/1.0`); `CallbackConn::respond(status, content_type, body)` writes HTTP response with `Connection: close` so callers can reply HTTP `400` on `Err(RequestError)` before closing. Bounded by injected `Clock` and `CancellationToken`.
- `src/token.rs`:
  - Dyn-compatible boxed-future `HttpTransport` trait:
    ```rust
    pub trait HttpTransport: Send + Sync {
        fn post_form<'a>(
            &'a self,
            request: TokenRequest,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>>;
    }
    ```
  - `HttpxOAuthTransport`: wraps `noko_httpx::HttpxClient` configured with `noko_httpx::RedirectPolicy::RefuseRedirects`, enforces `Content-Type: application/x-www-form-urlencoded`, optional `Accept: application/json`, and 1 MiB (`1_048_576`) bounded response body via `noko_httpx::read_body`:
    - **Pre-dispatch & dispatch cancellation**: checks `cancel.is_cancelled()` before calling `execute` (returning `Err(OAuthError::Cancelled)`), and maps `HttpxError::Cancelled` OR any `execute` error where `cancel.is_cancelled()` is true to `Err(OAuthError::Cancelled)`.
    - **Full-class `3xx` rejection BEFORE body handling**: checks `resp.status().is_redirection()` (full `300..=399` range, NOT a 5-status subset) immediately upon receiving response headers and returns `Err(OAuthError::RedirectRefused)` without reading the body (in addition to mapping `Err(HttpxError::RedirectRefused { .. })`).
    - **Body-phase cancellation**: races `noko_httpx::read_body(resp, max_response_bytes)` against `cancel.cancelled()` via `tokio::select!`; cancelling after headers arrive returns `Err(OAuthError::Cancelled)` promptly with zero replay.
    - **Redaction before truncation**: scrubs `code`, `code_verifier`, `refresh_token`, `client_secret`, `access_token`, and any secret form values via `noko_redact::Redactor` on full error/body text BEFORE slicing/truncating to an excerpt length.
  - `post_form` helper applying redaction-before-truncation across any `HttpTransport`.
- `src/browser.rs`:
  - Dyn-compatible boxed-future `ProcessSpawner` and `BrowserOpener` traits:
    ```rust
    pub trait ProcessSpawner: Send + Sync {
        fn spawn_and_detach<'a>(
            &'a self,
            program: &'a str,
            args: &'a [String],
            env: &'a EnvMap,
            clock: &'a dyn Clock,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>>;
    }
    pub trait BrowserOpener: Send + Sync {
        fn present<'a>(
            &'a self,
            url: &'a str,
            env: &'a EnvMap,
            no_open: bool,
            progress: &'a mut dyn ProgressWriter,
            cancel: CancellationToken,
        ) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>>;
    }
    ```
  - `TokioProcessSpawner`: uses ONLY frozen `tokio::process::Command` (zero `rustix` dependency): checks `cancel.is_cancelled()` before spawn (`Err(OAuthError::Cancelled)`), configures `cmd.args(args).env_clear().envs(env).stdin(Stdio::null()).stdout(Stdio::null()).stderr(Stdio::null()).kill_on_drop(false)`, spawns child, and races `clock.sleep(Duration::from_millis(500))` against `child.wait()` and `cancel.cancelled()` via `tokio::select!`:
    - Cancellation during `500ms` launch grace -> calls `child.kill().await` (+ reap `child.wait().await`) and returns `Err(OAuthError::Cancelled)`.
    - Early non-zero exit during grace -> returns error (`OAuthError::Io(_)`).
    - Exit `0` or elapsed `500ms` grace -> drops `child` (`kill_on_drop(false)`) and returns `Ok(())` without killing the detached browser.
  - `PlatformBrowserOpener<S: ProcessSpawner>`: validates `url` starts with `https://` or `http://` and parses via `url::Url`; if `no_open`, writes `format!("{url}\n")` to `progress` without spawning; otherwise resolves `/usr/bin/open` on `#[cfg(target_os = "macos")]`, `xdg-open` on caller-supplied `env.get("PATH")` (ignoring empty segments, checking executable file, never `std::env`) on `#[cfg(target_os = "linux")]`, else `Err(OAuthError::BrowserUnavailable)`.
- `tests/`: `oauth_units.rs`, `oauth_listener_token.rs`, `oauth_proptest.rs`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - **Full `3xx` status-class rejection**: `crates/foundation/noko-httpx/src/client.rs:87-97` returns `Ok(response)` on `3xx` under `RedirectPolicy::RefuseRedirects`. Check `resp.status().is_redirection()` (`300..=399`) BEFORE calling `read_body` so `300`, `302`, `304`, `307`, `308`, etc. ALL return `Err(OAuthError::RedirectRefused)`.
  - **Cancellation across dispatch AND body buffering**: `HttpxClient::execute` wraps pre/in-flight cancellation inside `HttpxError::Transport`, and `noko_httpx::read_body` does NOT take a `CancellationToken`. Check `cancel.is_cancelled()` before/after `execute` AND wrap `read_body` in `tokio::select!` with `cancel.cancelled()`.
  - **`rand_core` 0.9.5 `OsRng`**: `OsRng` implements `TryRngCore` (NOT `RngCore`). Accept `R: TryRngCore + ?Sized`.
  - **Redaction before truncation**: Register all secret fields in `noko_redact::Redactor` and run `redact_str` on the FULL body/error text BEFORE any length truncation so a secret straddling the truncation index never leaks a partial prefix.
  - **Literal `+` in query parsing**: `parse_query` preserves literal `+`, duplicate keys, and bare keys in arrival order.
  - **`TokioProcessSpawner` without `rustix`**: Never import `rustix`; set `kill_on_drop(false)` so detached browser handoff survives handle drop, while explicitly calling `child.kill().await` when `cancel` fires during the `500ms` grace window.
  - **No `read_to_end` on loopback socket**: Stop reading at `\r\n\r\n` or `max_request_bytes`.
- **Unit & integration test cases (`input -> expected`)**:
  - `generate_pkce_os(32)` / `(48)` -> valid unpadded base64url lengths (`43` / `64` chars), S256 challenge length `43`; invalid byte sizes (`16`, `31`, `64`) -> `Err(OAuthError::InvalidInput)`.
  - RFC 7636 Appendix B S256 vector (deterministic `TryRngCore` yielding known 32 bytes) -> exact expected verifier and S256 challenge.
  - Failing `TryRngCore` mock -> `Err(OAuthError::Entropy(_))` for both `generate_pkce` and `generate_state` (no panic, no secret emitted).
  - `SecretString` `Debug` and `Display` -> `"[REDACTED]"` with zero secret characters.
  - `encode_form` -> space encoded as `%20`, sorted deterministic order, empty `client_secret` omitted from grant builders.
  - `parse_query` -> duplicate keys, bare keys, literal `+` preserved; malformed `%2`, `%ZZ`, absolute URL `http://x/`, missing leading `/` -> `Err(RequestError)`.
  - `LoopbackListener` -> rejects hostname `"localhost"`, non-loopback IPv4 when `allow_non_loopback = false`, IPv6 zone `::1%lo0`; accepts `127.0.0.1:0` and `::1`; oversized head `> max_request_bytes`, `POST`, or `HTTP/2` -> returns `(conn, Err(RequestError))` allowing caller to reply `400 Connection: close`; respects `FakeClock` timeout and `CancellationToken`.
  - `HttpxOAuthTransport` with `wiremock` / local TCP test server:
    - `200 OK` -> returns body.
    - `300`, `302`, AND `304` -> each returns `Err(OAuthError::RedirectRefused)` with exactly 1 origin request and 0 follow requests.
    - Post-header stalled-body cancellation (local `tokio::net::TcpListener` writes `HTTP/1.1 200 OK\r\nContent-Length: 64\r\n\r\n` and stalls without sending body; caller cancels once headers arrive) -> terminates promptly before test watchdog with `Err(OAuthError::Cancelled)`, 1 request, 0 retries.
    - `> 1 MiB` response -> `Err(OAuthError::ResponseTooLarge)`.
    - Error body containing `code`, `code_verifier`, `refresh_token`, `client_secret`, `access_token` straddling truncation boundary -> completely scrubbed (`[REDACTED]`).
  - `PlatformBrowserOpener` + `TokioProcessSpawner`:
    - `--no-open` writes `<url>\n` to `ProgressWriter` with 0 spawns; `javascript:alert(1)` rejected; explicit `EnvMap` passed to mock `ProcessSpawner` (empty `EnvMap` yields empty child env).
    - Live `TokioProcessSpawner` cancellation during `500ms` launch grace (spawning a short sleeping helper e.g. `/bin/sleep 5` on Unix, cancelling before `500ms`) -> kills launcher child promptly and returns `Err(OAuthError::Cancelled)`.
    - Live `TokioProcessSpawner` successful browser handoff (`exit 0` and surviving past `500ms` grace with `kill_on_drop(false)`) -> returns `Ok(())` and detaches cleanly without killing surviving child (test cleans up spawned child afterwards).
- **Required `proptest` suites (generated-input invariants)**:
  - RFC 3986 percent-encode -> decode round-trip for arbitrary UTF-8 strings (output contains only unreserved or `%XX`, never `+` for spaces).
  - `encode_form` / `parse_query` round-trip across arbitrary ordered `(key, value)` lists including duplicate keys, bare keys, and literal `+`, plus arbitrary malformed `%` sequences always rejected.
  - `generate_pkce` with arbitrary deterministic 32- or 48-byte `TryRngCore` inputs always produces valid unpadded base64url verifier and 43-char S256 challenge matching `ring::digest::SHA256`.
  - Redaction-before-truncation: for arbitrary non-trivial secrets embedded at arbitrary offsets (including across the truncation index), scrubbed+truncated error text never contains the secret.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-oauth --lib --locked` -> library compiles cleanly without dev-dep unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-oauth -- --check` -> formatting clean for owned crate.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-oauth --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-oauth --locked` -> all unit, listener, `wiremock`, stalled-body cancel, `TokioProcessSpawner`, and `proptest` suites pass.

### Completion Criteria

- [x] All modules (`secret`, `error`, `pkce`, `codec`, `listener`, `token`, `browser`) implemented under `crates/sdk/noko-oauth/src/`.
- [x] Every `.rs` file is strictly `< 1000` lines; zero `unsafe`; zero `std::env::*`; zero `rustix`; zero provider URLs; D12 clean.
- [x] `TryRngCore` + `os_rng` entropy error propagation, RFC 7636 S256 vector, full-class `3xx` (`300`, `302`, `304`), post-header stalled-body cancellation, redaction-before-truncation, `TokioProcessSpawner` grace-cancel & detach tests, and all `proptest` suites pass under locked `nextest`.
- [x] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-28
- **Status**: Planned (initial Wave 3 child plan authored for `IMPL-01`).
- **Notes**: Ready for execution after `p1-01-workspace-sdk-scaffold` and `p1-03-noko-tool-kit`.

### Session: 2026-11-29
- **Status**: Normalized for `IMPL-01B` Wave 1 (parallelizable with `p1-04a-noko-fsafe-acl`).
- **Notes**: Updated `src/token.rs` for full-class `3xx` rejection (`300`, `302`, `304`) before body handling and post-header stalled-body cancellation, and normalized `TokioProcessSpawner` to frozen `tokio::process::Command` alone (zero `rustix`, `kill_on_drop(false)`, `500ms` launch grace + cancel kill).

### Session: 2026-11-29 (implementation)
- **Status**: Implementation complete; formal review and integration remain downstream.
- **Notes**: Implemented the seven OAuth modules and scoped regression/property tests. Offline locked library check, scoped formatting and clippy passed; locked nextest passed 23 tests. Complete logs are in `tmp/impl-01b-p1-sdk-oauth-googleauth/p1-04-noko-oauth/`.

### Session: 2026-11-29 (redaction review revision)
- **Finding**: `IMPL01B-OAUTH-REDACT-ESCAPE-01` addressed by registering percent-encoded secrets and structurally redacting JSON errors before truncation.
- **Verification**: Scoped offline locked library check, formatting, and clippy passed; locked nextest passed 25 tests with zero failures or skips. Logs and source checksums are in `tmp/impl-01b-p1-sdk-oauth-googleauth/p1-04-noko-oauth/` (`revision-check-*.log`, `revision-source-01.sha256`). Independent review remains pending.
