# IMPL-01 Wave 3: crates/sdk/noko-oauth Implementation Plan

**Plan ID**: `p1-04-noko-oauth`
**Status**: Ready (Wave 3)
**Parent Umbrella**: `impl-plans/active/p1-oauth-googleauth.md`
**Depends On**: `p1-01-workspace-sdk-scaffold`, `p1-03-noko-tool-kit`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1–1.2, 4.1, 6, 8.1–8.2); `design-docs/specs/dependencies.md`; `design-docs/specs/decisions.md` (`D1`–`D21`); `formal/NokoSpec/Common/WriteRetry.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/sdk/noko-oauth`, the provider-neutral Layer 1 OAuth 2.0 mechanism crate providing zero-unsafe `SecretString`, fallible CSPRNG PKCE (S256) & CSRF `state` generation (`rand_core::TryRngCore` + `os_rng` + `ring::digest::SHA256`), strict RFC 3986 form/query codecs, async loopback HTTP callback listener (`LoopbackListener`), fail-closed no-redirect token endpoint POST (`HttpTransport` + default `noko-httpx` adapter + `noko-redact` redaction before truncation), and platform `BrowserOpener` (argv-only with explicit `&EnvMap` and live `ProgressWriter`).

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p1-01-workspace-sdk-scaffold`), and `noko-tool-kit` (`EnvMap`, `ProgressWriter`) is landed in Wave 2 (`p1-03-noko-tool-kit`). This worker touches ONLY `crates/sdk/noko-oauth/{src,tests}` and its own progress log.

### Write Ownership

- **writePaths**: `crates/sdk/noko-oauth/src`, `crates/sdk/noko-oauth/tests`, `impl-plans/active/p1-04-noko-oauth.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-oauth/Cargo.toml`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT put any Google or provider-specific URLs, tool error codes, or `std::env::var*`/`vars*`/`set_var` reads anywhere in `crates/sdk/noko-oauth/src/`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`), `#[async_trait]`, `secrecy`, or `sha2`.
- Do NOT fall back to a weak PRNG or panic on OS entropy failure; propagate entropy failures as `Err(OAuthError::Entropy(_))`.
- Do NOT exceed 999 lines in any `.rs` file or include `"gateway"` in user-facing text (`D12`).

---

## 2. Repository Patterns to Follow

- Dyn-compatible boxed-future async traits & `Clock`: `crates/foundation/noko-clock/src/lib.rs:13-17` and `crates/foundation/noko-httpx/src/client.rs:31-37`.
- No-redirect bounded HTTP client & body reading: `crates/foundation/noko-httpx/src/client.rs:19-67` (`RedirectPolicy::RefuseRedirects`) and `crates/foundation/noko-httpx/src/body.rs`.
- Secret redaction: `crates/foundation/noko-redact/src/lib.rs:13-107`.
- Shared `EnvMap` and `ProgressWriter`: `crates/sdk/noko-tool-kit/src/runner.rs`.

---

## 3. Deliverables and Contracts

### Module Layout (Every `.rs` File Strictly `< 1000` Lines)

- `src/lib.rs`: public module exports and re-exports (including `SecretString`, `OAuthError`, `RequestError`, `PkceVerifier`, `PkceChallenge`, `generate_pkce`, `generate_pkce_os`, `generate_state`, `generate_state_os`, `encode_form`, `build_auth_code_grant`, `build_refresh_token_grant`, `parse_query`, `QueryItem`, `LoopbackConfig`, `LoopbackListener`, `CallbackConn`, `CallbackRequest`, `HttpTransport`, `HttpxOAuthTransport`, `TokenRequest`, `TokenResponse`, `post_form`, `ProcessSpawner`, `TokioProcessSpawner`, `BrowserOpener`, `PlatformBrowserOpener`).
- `src/secret.rs`:
  - `#[derive(Clone)] pub struct SecretString(zeroize::Zeroizing<String>);`
  - Methods: `new(impl Into<String>) -> Self`, `expose_secret(&self) -> &str`, `is_empty(&self) -> bool`, `len(&self) -> usize`, `From<String>`.
  - `Debug` and `Display` ALWAYS emit `"[REDACTED]"` (zero secret bytes exposed); `PartialEq`/`Eq` only if needed for tests or explicit comparison without leaking in errors.
- `src/error.rs`: `OAuthError` (`BrowserUnavailable`, `InvalidInput(String)`, `Entropy(String)`, `Transport(String)`, `RedirectRefused`, `ResponseTooLarge`, `Cancelled`, `Io(String)`) and `RequestError` (`MalformedRequestLine`, `UnsupportedMethod`, `UnsupportedVersion`, `InvalidTarget`, `MalformedPercentEncoding`, `InvalidUtf8`, `HeadTooLarge`, `IncompleteHead`, `Io(String)`).
- `src/pkce.rs` (resolving `IMPL01-DESIGN-03`):
  - `pub struct PkceVerifier(pub SecretString);`
  - `pub struct PkceChallenge(pub String);`
  - `pub struct CsrfState(pub SecretString);` (or `SecretString`)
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
  - Enforces `bytes` in `{32, 48}` (else `OAuthError::InvalidInput`); encodes verifier and 32-byte state with `base64::engine::general_purpose::URL_SAFE_NO_PAD`; computes `S256` challenge via `ring::digest::digest(&ring::digest::SHA256, verifier.expose_secret().as_bytes())` -> `URL_SAFE_NO_PAD`; `plain` is NEVER emitted; any `TryRngCore::try_fill_bytes` error returns `Err(OAuthError::Entropy(_))` before constructing/publishing verifier or state.
- `src/codec.rs`:
  - `percent_encode_rfc3986(&str) -> String`: strict unreserved `[A-Za-z0-9\-._~]`, space -> `%20` (never `+`), uppercase hex `%XX`.
  - `encode_form(items: &[(String, String)]) -> String`: deterministic sorted by `(key, value)` (stable key-sorted order) with strict RFC 3986 encoding.
  - `build_auth_code_grant` and `build_refresh_token_grant`: sorted deterministic form bodies omitting empty `client_secret`.
  - `parse_query(target: &str) -> Result<Vec<QueryItem>, RequestError>`: validates origin-form target starting with `/` (rejecting absolute URIs, authority-form, `#` fragment, spaces/controls), parses ordered `QueryItem { key, value: Option<String> }` preserving duplicates, bare keys (`?flag`), and literal `+` (NOT decoded as space), strictly rejecting malformed percent-escapes (`%`, `%2`, `%ZZ`) and invalid UTF-8 after percent-decoding.
- `src/listener.rs`:
  - `LoopbackConfig { host: String, port: u16, allow_non_loopback: bool, max_request_bytes: usize }`.
  - `LoopbackListener::bind(cfg)`: accepts ONLY literal IPv4 (`127.0.0.0/8` by default, or any literal IPv4 when `allow_non_loopback == true`) or literal `::1`; rejects hostnames and IPv6 zone IDs (`%`); binds via `tokio::net::TcpSocket` with `set_reuseaddr(true)`; `port == 0` binds ephemeral port and exposes `local_addr()`.
  - `accept_once(clock: &dyn Clock, timeout: Duration, cancel: CancellationToken) -> Result<(CallbackConn, Result<CallbackRequest, RequestError>), OAuthError>`: reads HTTP request head up to `max_request_bytes` (`16_384` Google / `8_192` Wrike) until `\r\n\r\n`, NEVER reads request body, validates UTF-8 and strictly 3 space-separated tokens (`GET`, origin-form `target`, `HTTP/1.1` or `HTTP/1.0`); `CallbackConn::respond(status, content_type, body)` writes HTTP response with `Connection: close` so callers can reply HTTP `400` on `Err(RequestError)` before closing.
- `src/token.rs`:
  - Dyn-compatible boxed-future `HttpTransport` trait (`post_form(&self, request: TokenRequest, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + '_>>`).
  - `HttpxOAuthTransport`: wraps `noko_httpx::HttpxClient` configured with `RedirectPolicy::RefuseRedirects`, enforces `Content-Type: application/x-www-form-urlencoded`, optional `Accept: application/json`, 1 MiB (`1_048_576`) response cap via `noko_httpx::read_body`, **explicitly checks `Ok(resp)` for `301 | 302 | 303 | 307 | 308` (or `resp.status().is_redirection()`) and returns `Err(OAuthError::RedirectRefused)`** (in addition to mapping `Err(HttpxError::RedirectRefused { .. })`, because `noko_httpx::HttpxClient` under `RedirectPolicy::RefuseRedirects` returns `Ok(resp)` without following), and scrubs `code`, `code_verifier`, `refresh_token`, `client_secret`, and `access_token` via `noko_redact::Redactor` on full error/body text BEFORE any truncation.
  - `post_form` helper applying redaction-before-truncation across any `HttpTransport`.
- `src/browser.rs`:
  - Dyn-compatible boxed-future `ProcessSpawner` and `BrowserOpener` traits (`present(&self, url: &str, env: &EnvMap, no_open: bool, progress: &mut dyn ProgressWriter, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + '_>>`).
  - `PlatformBrowserOpener<S: ProcessSpawner>`: validates `url` starts with `https://` or `http://` (and parses cleanly via `url::Url`); if `no_open`, writes `format!("{url}\n")` to `progress` without spawning; otherwise resolves `/usr/bin/open` on `#[cfg(target_os = "macos")]`, `xdg-open` on caller-supplied `env.get("PATH")` (ignoring empty segments, checking executable file, never `std::env`) on `#[cfg(target_os = "linux")]`, else `Err(OAuthError::BrowserUnavailable)`; launches argv-only with `env_clear()` + explicit `env`, waits `500ms` launch grace (via `Clock`) then detaches.
- `tests/`: `oauth_units.rs`, `oauth_listener_token.rs`, `oauth_proptest.rs`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - **`noko_httpx::RedirectPolicy::RefuseRedirects` returns `Ok(3xx)`**: `crates/foundation/noko-httpx/src/client.rs:87-97` prevents following redirects and returns `Ok(response)` (emitting `Err(HttpxError::RedirectRefused)` only under `Follow`/`AllowHosts`). `HttpxOAuthTransport` MUST explicitly reject `301 | 302 | 303 | 307 | 308` (or `resp.status().is_redirection()`) on `Ok(resp)` with `Err(OAuthError::RedirectRefused)` so 3xx token responses never return `Ok(TokenResponse)`.
  - **`rand_core` 0.9.5 `OsRng`**: `OsRng` implements `TryRngCore` (NOT `RngCore`). Accepting `R: TryRngCore + ?Sized` compiles cleanly with both `&mut rand_core::OsRng` (production) and any deterministic `RngCore` / failing `TryRngCore` mock (tests).
  - **Redaction before truncation**: ALWAYS pass full error text and response body through `noko_redact::Redactor` (registering `code`, `code_verifier`, `refresh_token`, `client_secret`, `access_token` plus any form secret fields) BEFORE slicing to an excerpt length so a secret straddling the truncation boundary can never leak a prefix.
  - **Literal `+` in query parsing**: `parse_query` preserves literal `+` (RFC 3986, not HTML form decoding) and preserves duplicate keys and bare keys in arrival order.
  - **No ambient env in `BrowserOpener`**: `TokioProcessSpawner` MUST call `cmd.env_clear().envs(env)` so parent process environment never leaks into the browser child.
  - **No `read_to_end` on loopback socket**: stop reading at `\r\n\r\n` or `max_request_bytes` so slow/keep-alive clients cannot hang or OOM the callback listener.
- **Unit & integration test cases (input -> expected)**:
  - `generate_pkce_os(32)` / `(48)` -> valid unpadded base64url lengths (`43` / `64` chars), S256 challenge length `43`; invalid byte sizes (`16`, `31`, `64`) -> `Err(OAuthError::InvalidInput)`.
  - RFC 7636 Appendix B S256 vector (deterministic `TryRngCore` yielding known 32 bytes) -> exact expected verifier and S256 challenge.
  - Failing `TryRngCore` mock -> `Err(OAuthError::Entropy(_))` for both `generate_pkce` and `generate_state` (no panic, no secret emitted).
  - `SecretString` `Debug` and `Display` -> `"[REDACTED]"` with zero secret characters.
  - `encode_form` -> space encoded as `%20`, sorted deterministic order, empty `client_secret` omitted from grant builders.
  - `parse_query` -> duplicate keys, bare keys, literal `+` preserved; malformed `%2`, `%ZZ`, absolute URL `http://x/`, missing leading `/` -> `Err(RequestError)`.
  - `LoopbackListener` -> rejects hostname `"localhost"`, non-loopback IPv4 when `allow_non_loopback = false`, IPv6 zone `::1%lo0`; accepts `127.0.0.1:0` and `::1`; oversized head `> max_request_bytes` or `POST` or `HTTP/2` -> returns `(conn, Err(RequestError))` allowing caller to reply `400 Connection: close`; respects `FakeClock` timeout and `CancellationToken`.
  - `HttpxOAuthTransport` with `wiremock`: `200 OK` returns body; `302` redirect refused with zero follow; `> 1 MiB` response fails closed; error body containing `code_verifier`/`refresh_token`/`client_secret`/`access_token` right at truncation boundary is completely scrubbed (`[REDACTED]`).
  - `PlatformBrowserOpener` -> `--no-open` writes `<url>\n` to `ProgressWriter` with zero spawn; `javascript:alert(1)` rejected; explicit `EnvMap` passed to mock `ProcessSpawner` (empty `EnvMap` yields empty child env).
- **Required `proptest` suites (generated-input invariants)**:
  - RFC 3986 percent-encode -> decode round-trip for arbitrary UTF-8 strings (output contains only unreserved or `%XX`, never `+` for spaces).
  - `encode_form` / `parse_query` round-trip across arbitrary ordered `(key, value)` lists including duplicate keys, bare keys, and literal `+`, plus arbitrary malformed `%` sequences always rejected.
  - `generate_pkce` with arbitrary deterministic 32- or 48-byte `TryRngCore` inputs always produces valid unpadded base64url verifier and 43-char S256 challenge matching `ring::digest::SHA256`.
  - Redaction-before-truncation: for arbitrary non-trivial secrets embedded at arbitrary offsets (including across the truncation index), scrubbed+truncated error text never contains the secret or any unredacted suffix >= secret length.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-oauth --lib --locked` -> library compiles cleanly without dev-dep unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-oauth -- --check` -> formatting clean.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-oauth --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-oauth --locked` -> all unit, mock-server, listener, and `proptest` suites execute and pass.

### Completion Criteria

- [ ] All modules (`secret`, `error`, `pkce`, `codec`, `listener`, `token`, `browser`) implemented under `crates/sdk/noko-oauth/src/`.
- [ ] Every `.rs` file is strictly `< 1000` lines; zero `unsafe`; zero `std::env::*`; zero provider URLs; D12 clean.
- [ ] `TryRngCore` + `os_rng` entropy error propagation, RFC 7636 S256 vector, redaction-before-truncation, and all `proptest` suites pass under locked `nextest`.
- [ ] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-28
- **Status**: Planned (Wave 3 child plan authored for `IMPL-01`).
- **Notes**: Ready for execution after `p1-01-workspace-sdk-scaffold` and `p1-03-noko-tool-kit`.
