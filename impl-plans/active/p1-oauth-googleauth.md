# OAuth and Google Authentication Implementation Plan

**Status**: Ready (Owner-Authorized for `IMPL-01B`; executable child plans: `p1-04a-noko-fsafe-acl`, `p1-04-noko-oauth`, `p1-05-noko-google-auth`; `p1-01-workspace-sdk-scaffold`, `p1-02-noko-acp`, `p1-03-noko-tool-kit` landed at HEAD `b481f5c`)
**Design Reference**: [OAuth and Google Authentication](../../design-docs/specs/design-aiagents-acp.md#4-subsystem-3-oauth-20-and-google-authentication-noko-oauth-noko-google-auth), sections 1.1, 6, 7.1, 8.1, and 8.2
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

## Design Document Reference

### Summary
Implement the two owner-approved Unix ACL helpers in `crates/foundation/noko-fsafe` (`has_extended_acl` under Option A and `staging_parent_acl_safe` under Option 3A, zero manifest/lockfile changes), provider-neutral OAuth mechanisms (`crates/sdk/noko-oauth`), and Google authentication (`crates/sdk/noko-google-auth`) as independent shared kits under `crates/sdk/*`. Execution is delegated to Wave 1 parallel plans `impl-plans/active/p1-04a-noko-fsafe-acl.md` and `impl-plans/active/p1-04-noko-oauth.md`, followed by Wave 2 `impl-plans/active/p1-05-noko-google-auth.md`.

### Scope
Included: `crates/foundation/noko-fsafe` (Option A + Option 3A ACL helpers only, zero `Cargo.toml`/`Cargo.lock` changes), `crates/sdk/noko-oauth`, `crates/sdk/noko-google-auth`, and their unit, integration, security-regression, and `proptest` suites. Excluded: `noko-acp`/`noko-tool-kit` rewrites (already passing 79/79 tests at HEAD `b481f5c`), host integration, Google Slides, Phase 0 Part B `noko-procrun`, and downstream plugin implementations.

## Modules

Six implementation groups below contain the named Rust modules; split source files by domain and keep every source file below 1,000 lines. Dyn-compatible async traits use boxed futures (`Pin<Box<dyn Future<...> + Send + '_>>`, no `async-trait`), `SecretString` wraps `zeroize::Zeroizing<String>` (no `secrecy`), PKCE S256 uses `ring::digest::SHA256` (no `sha2`), and default adapters bind directly to landed Phase 0 Part A foundation crates (`noko-clock`, `noko-redact`, `noko-fsafe`, `noko-flock`, `noko-httpx`).

### 1. OAuth primitives: `crates/sdk/noko-oauth/src/{secret,pkce,codec}.rs`
**Status**: NOT_STARTED
```rust
pub struct SecretString(zeroize::Zeroizing<String>);
pub struct PkceVerifier(pub SecretString);
pub struct PkceChallenge(pub String);
pub fn generate_pkce<R: rand_core::TryRngCore + ?Sized>(rng: &mut R, bytes: usize) -> Result<(PkceVerifier, PkceChallenge), OAuthError>;
pub fn generate_pkce_os(bytes: usize) -> Result<(PkceVerifier, PkceChallenge), OAuthError>;
pub fn encode_form(items: &[(String, String)]) -> String;
pub fn parse_query(target: &str) -> Result<Vec<QueryItem>, RequestError>;
```
- [ ] Implement S256 (`ring::digest::SHA256`), fallible `TryRngCore` (`rand_core` `=0.9.5` `os_rng` + `OsRng`), and strict RFC 3986 codecs; test entropy-error propagation, deterministic injection, 32/48-byte verifier & 32-byte state lengths, RFC 7636 S256 vector, ordering, escapes, invalid targets, and `proptest` round-trips.

### 2. OAuth I/O: `crates/sdk/noko-oauth/src/{listener,token,browser}.rs`
**Status**: NOT_STARTED
```rust
pub trait HttpTransport: Send + Sync { fn post_form<'a>(&'a self, request: TokenRequest, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<TokenResponse, OAuthError>> + Send + 'a>>; }
pub trait BrowserOpener: Send + Sync { fn present<'a>(&'a self, url: &'a str, env: &'a EnvMap, no_open: bool, progress: &'a mut dyn ProgressWriter, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<(), OAuthError>> + Send + 'a>>; }
pub struct LoopbackListener;
pub struct CallbackRequest;
pub enum OAuthError { BrowserUnavailable, InvalidInput(String), Entropy(String), Transport(String), RedirectRefused, ResponseTooLarge, Cancelled, Io(String) }
```
- [ ] Implement bounded listener, `noko-httpx` no-redirect transport, and argv-only browser opener using injected `Clock`, `ProcessSpawner`, `ProgressWriter`, and `&EnvMap`; test cancellation, redaction before truncation, and `proptest` invariants.

### 3. Google products and storage: `crates/sdk/noko-google-auth/src/{product,env,storage}.rs`
**Status**: NOT_STARTED
```rust
#[non_exhaustive]
pub enum GoogleProduct { Calendar, Gmail, Docs, Sheets, Drive, Analytics, Marketing, Ocr, Service, Youtube }
pub struct ProfileName(String);
pub trait PrivateStorage: Send + Sync { fn read(&self, path: &Path) -> Result<Vec<u8>, StorageError>; fn write(&self, path: &Path, data: &[u8]) -> Result<(), StorageError>; }
pub enum TokenSource { Explicit, Stored, Legacy, None }
```
- [ ] Implement registry, exact upstream product/role scopes, isolated `env.rs` over `&EnvMap`, and zero-unsafe single-FD pinned-directory `FsafePrivateStorage` (`rustix::fs` including `fchmod(0o600)` + `noko_fsafe::check_owner_policy` with `OwnerCheck { allowed_perm: None }` + `Read::take(1_048_577)` + pre-write `1_048_576`-byte cap + directory-identity fail-closed check); test all products, precedence, revoked legacy, `proptest` laws, and all storage regressions (directory swap, `0400` replacement, `0644` refusal, `1_048_576` round-trip, `1_048_577` write rejection, isolated `umask 0477` + pre-publication `fchmod` failure, and post-metadata read growth stopping at `1_048_577` bytes).

### 4. Client and callback validation: `crates/sdk/noko-google-auth/src/{client_config,callback}.rs`
**Status**: NOT_STARTED
```rust
pub enum ValidatedRedirectUri { Https(Url), HttpLoopback(Url) }
pub enum OAuthClientConfig { Installed { client_id: String, auth_uri: Url, token_uri: Url, redirects: Vec<ValidatedRedirectUri> }, Web { client_id: String, client_secret: SecretString, auth_uri: Url, token_uri: Url, redirects: Vec<ValidatedRedirectUri> } }
pub struct CallbackServer;
pub fn validate_full_client(input: &[u8]) -> Result<OAuthClientConfig, ConfigError>;
pub fn validate_desktop_gcloud_client(input: &[u8]) -> Result<DesktopClient, ConfigError>;
```
- [ ] Validate both distinct client contracts and all callback data before responding; test malicious endpoints, redirects, ASCII `33..=126` bounds, duplicate keys, 32 stray probes, and `proptest` invariants.

### 5. Google process and bootstrap: `crates/sdk/noko-google-auth/src/{gcloud,bootstrap}.rs`
**Status**: NOT_STARTED
```rust
pub trait ProcessRunner: Send + Sync { fn run<'a>(&'a self, request: ProcessRequest, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<ProcessResult, ProcessError>> + Send + 'a>>; }
pub struct Bootstrap;
pub struct BootstrapMiddleware<R>;
pub enum Preparation { Handled(RunResult), Invoke { args: Vec<String>, env: EnvMap, cleanup_on_success: Vec<PathBuf> } }
pub trait BootstrapPrepare: Send + Sync { fn prepare<'a>(&'a self, args: &'a [String], env: &'a EnvMap, product: GoogleProduct, role: &'a str, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<Preparation, BootstrapError>> + Send + 'a>>; }
```
- [ ] Implement the exact 17-step decision tree and guarded isolated revoke; test calls and cleanup on both success and failure.

### 6. Google HTTP authentication: `crates/sdk/noko-google-auth/src/http_auth.rs`
**Status**: NOT_STARTED
```rust
pub struct AuthRequest { pub request: http::Request<bytes::Bytes>, pub safe_method: bool, pub replayable_body: bool, pub allow_auth_replay: bool }
pub trait AuthHttpTransport: Send + Sync { fn send<'a>(&'a self, req: AuthRequest, cancel: &'a CancellationToken) -> Pin<Box<dyn Future<Output = Result<http::Response<bytes::Bytes>, noko_httpx::HttpxError>> + Send + 'a>>; }
pub struct HttpxAuthTransport;
pub struct AuthMiddleware<T: AuthHttpTransport> { pub transport: T }
pub trait TokenProvider: Send + Sync { fn token<'a>(&'a self, force_refresh: bool, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<SecretString, AuthError>> + Send + 'a>>; }
```
- [ ] Implement refresh locking (`tokio::sync::Mutex` + `noko-flock`), buffered `AuthHttpTransport`/`HttpxAuthTransport` (no `hyper` dependency), and `WriteRetry` separation; test transmission certainty, 3xx non-follow/non-retry, single eligible 401 refresh, non-replayable bodies, and `proptest` `WriteRetry` matrix.

## Binding Design Contracts

### 4.1 Pure OAuth 2.0 Mechanisms (`noko-oauth`)

Holds zero provider URLs, zero tool error codes, and zero process-environment reads:

- **PKCE (RFC 7636 S256) & CSRF `state`**: Fallible CSPRNG via `rand_core` `=0.9.5` (`os_rng` feature) through `&mut impl rand_core::TryRngCore` (production `&mut rand_core::OsRng`; tests inject deterministic `RngCore`/`TryRngCore` or failing `TryRngCore` doubles). Generates unpadded base64url verifiers (32 or 48 bytes) and 32-byte CSRF state; `S256` challenge only via `ring::digest::SHA256` (`plain` never emitted); entropy failure returns `Err(OAuthError::Entropy(_))` before publication.
- **Form & Query Codecs**: Strict RFC 3986 percent-encoding (`%20` for space, never `+`), sorted deterministic form bodies (`authorization_code` and `refresh_token` grant builders omitting empty `client_secret`), ordered query items preserving duplicates, bare keys, and literal `+`, while strictly rejecting malformed percent-escapes and non-origin-form request targets (dropping Foundation `URLComponents` quirks under D15/D19).
- **Async Loopback Callback Listener (`LoopbackListener`)**:
  - Accepts only literal IPv4 (default restricted to `127.0.0.0/8`, opt-in `allow_non_loopback` for reverse-proxy listeners) or `::1`; rejects hostnames and IPv6 zones; `port: 0` binds ephemeral port; sets `SO_REUSEADDR`.
  - Reads HTTP request head up to `max_request_bytes` (`16_384` for Google tools, `8_192` for Wrike) until `\r\n\r\n`, never reading request body; validates UTF-8, strictly 3 tokens (`GET`, target, `HTTP/1.1` or `HTTP/1.0`).
  - Returns `(CallbackConn, Result<CallbackRequest, RequestError>)` so callers can answer HTTP `400` (`Connection: close`) before closing on malformed requests. Bounded by monotonic `Clock` + `CancellationToken`.
- **Token Endpoint POST (`post_form`)**: `application/x-www-form-urlencoded`, optional `Accept: application/json`, bounded response body (1 MiB via `noko_httpx::read_body`), MUST use an `HttpTransport` with redirects strictly refused (`noko_httpx::RedirectPolicy::RefuseRedirects`, with `HttpxOAuthTransport` rejecting the full `3xx` status class `resp.status().is_redirection()` / `300..=399` BEFORE body processing because `HttpxClient` returns `Ok(response)` without following). Caller `CancellationToken` covers BOTH dispatch and response-body buffering (`tokio::select!` against `cancel.cancelled()`). Scrubs `code`, `code_verifier`, `refresh_token`, `client_secret`, and `access_token` via `noko_redact::Redactor` on full error/body text BEFORE truncation.
- **Platform Browser Opener (`BrowserOpener`)**:
  - Validates URL starts with `https://` or `http://`.
  - macOS: `/usr/bin/open`; Linux: `xdg-open` resolved on caller-supplied `EnvMap["PATH"]` (never `std::env`); other platforms: `OAuthError::BrowserUnavailable`.
  - Argv-only launch via `TokioProcessSpawner` using frozen `tokio::process::Command` alone (zero `rustix` dependency; `env_clear().envs(env)` with explicit desktop `EnvMap`; `kill_on_drop(false)`), racing a `500ms` launch grace window against `child.wait()` and `cancel.cancelled()` (killing launcher child on cancel during grace, detaching cleanly on exit `0` or elapsed grace). `present()` opens browser or writes `<url>\n` to live `ProgressWriter` when `--no-open` is set.

### 4.2 Google Authentication (`noko-google-auth`)

- **Product & Scope Registry (`GoogleProduct`, `#[non_exhaustive]`)**:
  - Covers all 9 shared bootstrap products (`calendar`, `gmail`, `docs`, `sheets`, `drive`, `analytics`, `marketing` [sub-products `google-ads`, `adsense`, `admob`, `analytics-data`, `search-console` with exact role restrictions], `ocr`, `service`) plus `youtube` (uses shared callback/OAuth primitives without `gcloud` bootstrap).
  - Exact per-role OAuth scopes defined in the authoritative in-workspace formal specification `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean:6-61,108-125` (all 10 products, 9 roles, 5 marketing sub-products, and reader least-privilege / role-rejection theorems). `gcloud` login always appends `https://www.googleapis.com/auth/cloud-platform` when missing.
  - `GoogleProduct` maps both canonical `NOKO_*` env prefixes and legacy `*_GATEWAY_*` fallbacks + legacy XDG directory names strictly inside `env.rs`.
- **Credential Precedence, Revocation Sentinel & Refresh Margin**:
  - Directly implements `NokoSpec.Common.GoogleTokenSource`:
    1. **`Explicit`**: any external env var present (`ACCESS_TOKEN`, `TOKEN_STORE_JSON`, `TOKEN_STORE_PATH`, `SERVICE_ACCOUNT_JSON`, `SERVICE_ACCOUNT_PATH` at product or `CREDENTIAL_<PROFILE>_` scope, including legacy `GOOGLE_DOCUMENTS_GATEWAY_` for docs/sheets/drive; presence counts even when empty). External credentials are NEVER modified or deleted by `logout`.
    2. **`Stored`**: active `gcloud` provider binding (`provider.json`) or native XDG state vault token.
    3. **`Legacy` guarded by `!revoked`**: pre-XDG legacy token path, permanently excluded once the sibling `.migration-complete` / revocation sentinel exists (written on migration AND on `Delete`/`logout`/`revoke`, proving logout never resurrects stale legacy tokens).
    4. **`None`**: returns `AUTH_REQUIRED` (exit code `4`).
  - **Proactive refresh margin & descriptor-pinned lock**: `60` seconds (`expires_at <= now + 60`), protected by in-process singleflight (`tokio::sync::Mutex` per profile) + descriptor-pinned cross-process advisory `flock` on `<token_leaf>.lock` wrapped via `noko_flock::LockFile::from_file` (never path-based `LockFile::open`, never unlinking canonical `<token_leaf>.lock`, `umask 0477`-safe hidden-temp `fchmod(0600)` + `has_extended_acl == Ok(false)` + `renameat_with(NOREPLACE)` convergence onto one canonical `0600` inode) with post-lock freshness re-check on the same pinned `dir_fd`/`dir_identity`.
- **Private XDG Storage Security**:
  - `ProfileName` newtype: `1..=128` ASCII `[A-Za-z0-9_-]`, rejecting `.` and `..`.
  - XDG paths require absolute `HOME` / `XDG_CONFIG_HOME` / `XDG_STATE_HOME`.
  - `create_private_dir` (matching `design-aiagents-acp.md` §§1.1, 4.2, 8.2 items 6–7):
    - **Ancestor traversal**: walks component-by-component from `/` using `openat(O_DIRECTORY | O_NOFOLLOW)`, tolerating ONLY root-owned `/var` and `/tmp` platform symlinks on macOS and refusing all other symlinks or non-directories along the walk. Existing ancestor directories above the first missing component are traversed untouched.
    - **Staged creation**: any missing component requires a trusted pinned staging parent (`uid == euid && mode & 0o022 == 0` AND `noko_fsafe::staging_parent_acl_safe(&parent_fd) == Ok(true)` under approved Option 3A, accepting clean ACL-free parents and stock macOS deny-delete-only `$HOME` while failing closed on foreign sticky `01777`, granting/inheritable/other-right/truncated ACLs, or unverifiable probe errors including Linux `EOPNOTSUPP` before any `mkdirat`), stages a hidden `.noko-dir-<uuid>.tmp`, restores `0700` strictly on the pinned descriptor/inode on `EACCES` under inherited `umask 0477` (accepting `nlink == 1` on Linux Btrfs), and publishes atomically via `renameat_with(RenameFlags::NOREPLACE)`.
    - **Final credential directory check**: ownership (`uid == euid`), strict privacy (`mode & 0o077 == 0`), AND strictly truthful `noko_fsafe::has_extended_acl(&dir_fd) == Ok(false)` (under approved Option A, refusing any extended ACL including deny-only or any error including Linux `EOPNOTSUPP`) are enforced on the **final credential directory descriptor** on every `read`, `write`, and lock open.
  - `private_read`: pinned-directory `openat(O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)`, verifies regular file, `uid == euid`, `mode & 0o077 == 0` (`OwnerCheck { allowed_perm: None }`, accepting `0400`/`0600` while rejecting `0644`), metadata `size <= 1_048_576`, AND `noko_fsafe::has_extended_acl(&file_fd) == Ok(false)` BEFORE consuming bytes, and streams from that SAME verified FD via `Read::take(1_048_577)` rejecting `> 1_048_576` bytes before returning or parsing credentials.
  - `private_write`: rejects outgoing payloads `> 1_048_576` bytes before touching disk (prior credential intact); pins and validates the final private directory once via `fstat` (`uid == euid`, `mode & 0o077 == 0`, `has_extended_acl == Ok(false)`), validates any existing target on that SAME pinned `dir_fd` (`OwnerCheck { allowed_perm: None }`, `has_extended_acl == Ok(false)`), creates a temp file in that SAME `dir_fd` (`O_CREAT | O_EXCL | O_NOFOLLOW`, `0600`), enforces exact `0600` via `rustix::fs::fchmod(&temp_fd, Mode::from_raw_mode(0o600))` (never mutating process `umask`), verifies `has_extended_acl(&temp_fd) == Ok(false)` BEFORE writing secret bytes, writes + `fsync`s temp, fails closed on directory-identity `(dev, ino)` replacement without publishing, then runs atomic `renameat` + `fsync(&dir_fd)` (unlinking temp and preserving prior credential on any pre-publication failure).
  - Config resolution: product XDG config dir first, then shared `service` dir, preserving the callback isolation rule (non-`service` product with its own `oauth-client.json` or env client NEVER falls back to shared `service` `oauth-callback.json`).
- **Fail-Closed Client Endpoint, Redirect, & Callback Validation**:
  - **Two Distinct Google OAuth Client Input Contracts** (keeping `noko-oauth` provider-neutral):
    1. **Full Client Schema (`clients register` before persistence AND native OAuth flows before any network I/O)**:
       - Root JSON must be an object containing **exclusively** either `"installed"` or `"web"` (never both, never neither; `null` counts as present and fails).
       - Non-empty `"client_id"`.
       - **`"auth_uri"`** MUST strictly equal one of the two Google authorization URLs: `https://accounts.google.com/o/oauth2/auth` or `https://accounts.google.com/o/oauth2/v2/auth`.
       - **`"token_uri"`** MUST strictly equal `https://oauth2.googleapis.com/token`.
       - Missing, empty, or foreign `"auth_uri"` / `"token_uri"` (including any other HTTPS host or path) MUST be rejected with a configuration error before saving configuration or passing endpoints to `noko-oauth`.
       - Non-empty `"redirect_uris"` array where every entry passes `ValidatedRedirectUri`.
    2. **Desktop Client Input for `gcloud` Login (`auth login --provider gcloud` on products requiring a custom client, i.e., all products except `service` and `ocr`)**:
       - Accepts either a full registered Desktop (`"installed"`) client OR a minimal Desktop client document `{"installed": {"client_id": "<non-empty>"}}` (from product/profile `OAUTH_CLIENT_JSON` or `OAUTH_CLIENT_PATH`, never both simultaneously, `<= 1 MiB`), matching `vemna/internal/googleauth/env.go:119-160` and `upstream_test.go:277-299`.
       - Rejects non-Desktop (`"web"`-only or missing `"installed"`), empty/missing `"client_id"`, or oversized (`> 1 MiB`) inputs before writing `--client-id-file` or invoking `gcloud`.
       - If `"auth_uri"` or `"token_uri"` is explicitly supplied in the Desktop JSON, it MUST still satisfy the exact Google endpoint allowlist above (`auth_uri` in the two Google authorization URLs; `token_uri == https://oauth2.googleapis.com/token`); any foreign or non-string explicit endpoint is rejected before persistence or subprocess launch.
  - `ValidatedRedirectUri`: `Https(Url) | HttpLoopback(Url)` — `<= 2048` bytes, no `%`, no userinfo, no query, no fragment, valid port `1..=65535`, printable ASCII path `33..=126`.
  - `OAuthClientConfig`: `Installed { .. }` (requires `HttpLoopback` redirect) | `Web { client_secret: SecretString, .. }` (requires non-empty `client_secret` and exact match in registered `redirect_uris`, making missing web secret unrepresentable).
  - `CallbackServer`: validates path, non-duplicate query keys, exact `state`, XOR of `code` and `error`, Google issuer `https://accounts.google.com` when `iss` present, strict allowlist of query params, and strict printable ASCII result (`33..=126` / `0x21..=0x7E`, fixing `vemna/internal/googleauth/callback.go:65` which admitted bytes `128..=255`) `<= 8192` bytes BEFORE sending HTTP `200`; answers invalid/stray probes with HTTP `400` up to 32 rejections (unified for both `CallbackServer` and plain loopback flows under D15/D19/D21).
- **`gcloud` CLI Runner & 17-Step CLI Bootstrap**:
  - Executable: canonical `NOKO_GOOGLE_GCLOUD_PATH` (fallback `GOOGLE_GATEWAY_GCLOUD_PATH`, must be absolute and executable) else `gcloud` on `EnvMap["PATH"]`, argv-only.
  - Isolated env sets `CLOUDSDK_CONFIG=<profile-dir>/gcloud`, `CLOUDSDK_CORE_LOG_HTTP=false`, `CLOUDSDK_CORE_VERBOSITY=warning`, and removes `GOOGLE_APPLICATION_CREDENTIALS` and `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`.
  - Non-interactive (`print-access-token`, `revoke`): 30s timeout, 8,192-byte stdout cap (draining excess), process-group `SIGTERM` -> 2s -> `SIGKILL`, captured stdout never included in errors.
  - Interactive (`login`): inherits real TTY FDs (`stdout` & `stderr` routed to host `stderr`, preserving structured JSON on host `stdout`) in foreground process group to avoid `SIGTTIN`, or mutex-serialized pipes when hosted in-process.
  - `Bootstrap::prepare` preserves the exact 17-step decision order anchored to `vemna/internal/googleauth/bootstrap.go:72-194` (`clients register`, `--provider` help/options, early callback validation, `gcloud` login/revoke/status/refresh/token injection, local-only `logout` preserving external credentials, obsolete-file deferred cleanup on exit 0 only). Specifically, on the stored `gcloud` revoke path (step 13, reached only when a stored `provider.json` binding exists and no explicit external credential takes precedence):
    - Requires an explicitly selected profile via one of the accepted profile aliases (`--credential`, `--profile`, or `--oauth-profile`; repeating profile flags fails with `"Select one credential/profile"`). Omitting explicit profile selection fails closed before spawning `gcloud` (`"auth revoke requires an explicit --credential or --profile"`, zero `gcloud` calls).
    - For the five guarded products (`gmail`, `docs`, `sheets`, `drive`, `ocr`), ALSO requires an exact `--confirm-credential <profile>` matching the selected profile before spawning `gcloud` (`"auth revoke requires an exact --confirm-credential"`, zero `gcloud` calls).
    - Runs `gcloud auth application-default revoke --quiet` exclusively against the selected profile's isolated `CLOUDSDK_CONFIG` store (`<profile-dir>/gcloud`, never the user's ambient gcloud config or external credentials) and removes `provider.json` ONLY after `gcloud` revoke exits `0`.
  - `BootstrapMiddleware` wraps any `Runner`, propagating caller `cancel` and optional pull-based `stdin` through `Bootstrap::prepare` and `next.run(...)`, and emits `exit 4` + `AUTH_REQUIRED` JSON envelope on stderr using clean D12 prose (`"Authentication configuration failed"`).
- **HTTP Auth & `WriteRetry`-Compliant Refresh Middleware**:
  - Injects `Authorization: Bearer <token>`, disables redirects (`noko_httpx::RedirectPolicy::RefuseRedirects`, never following or retrying `3xx`), carries `CancellationToken` across both dispatch and response-body buffering (terminal `AuthError::Cancelled` with zero retries/refreshes), and tracks dispatch stage (`beforeSend | sending | response` + `bytes_written`) per `NokoSpec.Common.WriteRetry`:
    - Any transport error with `bytes_written == true` returns `.unknown` and **never retries** (`written_never_retries`).
    - Pre-connection transport errors retry only when `safe_method == true` (or explicit pre-dispatch policy).
    - HTTP `401 Unauthorized` (server rejected auth before handler execution) allows at most **one** reactive force-refresh + replay iff: (1) credential source is refreshable (never static explicit env token), (2) request body is replayable, and (3) policy allows auth-rejection replay. A second `401` fails immediately with `AuthRequired`.

---


## Ordered Bootstrap Decision Tree

Preserve this exact order from `vemna/internal/googleauth/bootstrap.go:72-194`, with the stricter revoke rules above:
1. Service `clients register` and its help are handled immediately.
2. Provider login help is handled.
3. Bare groups, help and version pass through.
4. Parse provider options and reject duplicate profile aliases.
5. Validate configured login callback early.
6. Permit `--provider gcloud` only on auth login.
7. Select and validate role and profile; resolve isolated directory and binding.
8. Prepare default client environment using the explicitly selected profile.
9. Handle gcloud login.
10. Native logout invokes downstream with isolated ADC and binding cleanup deferred until success; preserve external credentials.
11. If no binding exists or any explicit external credential is present, pass through.
12. Validate binding and construct isolated gcloud environment.
13. Revoke requires one explicit `--credential`, `--profile` or `--oauth-profile`; gmail, docs, sheets, drive and ocr also require exact `--confirm-credential`. Reject missing, duplicate or mismatched selection before spawning. Revoke only selected `CLOUDSDK_CONFIG`; remove `provider.json` only on exit 0.
14. Native login invokes downstream with binding cleanup deferred until success.
15. Obtain isolated gcloud access token.
16. Return READY metadata for status or refresh.
17. Inject token into the correct product/profile environment and invoke downstream.

## Cross-Cutting Constraints and Traceability

D12 forbids user-facing gateway terminology; D14 uses `noko`/`noko-*` and `NOKO_*`, with legacy resolution isolated in `env.rs` and conflicting aliases rejected. D15/D19 use Rust-native typed errors and structured concurrency rather than Swift/Go quirks. D20 keeps both shared kits independent of core internals; official plugins support `noko-plugin.toml` subprocess actions and standalone `noko-*` CLIs. D21 fixes upstream defects. Libraries require `EnvMap`, including empty maps, and never read `std::env`; only composition roots snapshot it. Secrets use `SecretString` and are redacted before truncation. Reject `--permissions` with `--agent` as exit 2 at the downstream CLI boundary in either order.

Trace token precedence and refresh to `formal/NokoSpec/Common/GoogleTokenSource.lean`; trace transport retry to `formal/NokoSpec/Common/WriteRetry.lean`, including `written_never_retries`. Reactive 401 refresh is a separate policy, permitted once only for refreshable credentials and replayable request bodies.

## Module Status

| Module group | File paths | Status | Tests |
|---|---|---|---|
| OAuth primitives | `crates/sdk/noko-oauth/src/{secret,pkce,codec}.rs` | NOT_STARTED | Unit + `proptest` |
| OAuth I/O | `crates/sdk/noko-oauth/src/{listener,token,browser}.rs` | NOT_STARTED | Unit + `wiremock` + `proptest` |
| Products and storage | `crates/sdk/noko-google-auth/src/{product,env,storage}.rs` | NOT_STARTED | Unit + security + `proptest` |
| Client and callback | `crates/sdk/noko-google-auth/src/{client_config,callback}.rs` | NOT_STARTED | Unit + `proptest` |
| Bootstrap | `crates/sdk/noko-google-auth/src/{gcloud,bootstrap}.rs` | NOT_STARTED | Unit + mock runner |
| HTTP auth | `crates/sdk/noko-google-auth/src/http_auth.rs` | NOT_STARTED | Unit + `wiremock` + `proptest` |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| Google authentication | OAuth primitives, tool kit and consumer traits | Planned |
| Plugin composition | These kits and foundation adapters | Downstream |

## Tasks

1. **TASK-001**: OAuth primitives and I/O (parallelizable with TASK-002); verify PKCE, codecs, loopback framing, browser environment, bounded response and redaction.
2. **TASK-002**: Product registry, private storage and source selection; test all roles and token precedence including sentinel and concurrent refresh.
3. **TASK-003**: Client and callback validation (depends on TASK-001/002); test full/minimal schemas, endpoint allowlists, redirect rules, ASCII bounds, duplicate keys and 32 probes.
4. **TASK-004**: gcloud and bootstrap (depends on TASK-002/003); exercise all 17 decisions and assert zero process spawns for invalid revoke selections, scoped environment and success-only cleanup.
5. **TASK-005**: HTTP authentication (depends on TASK-002); test `WriteRetry` matrix and single eligible 401 refresh separately, including non-replayable bodies.
6. **TASK-006**: Integration and quality gates (depends on TASK-001 through TASK-005); verify kit independence and both plugin execution modes.

## Completion Criteria

- [ ] Option A (`has_extended_acl`) and Option 3A (`staging_parent_acl_safe`) implemented in `crates/foundation/noko-fsafe` via `p1-04a-noko-fsafe-acl` (zero `Cargo.toml`/`Cargo.lock` changes; Linux `EOPNOTSUPP` fails closed).
- [ ] All six SDK module groups implemented under `crates/sdk/{noko-oauth,noko-google-auth}` via child plans `p1-04-noko-oauth` and `p1-05-noko-google-auth`.
- [ ] Unit, integration, adversarial filesystem/ACL/refresh-lock/callback regressions (including missing & existing profile under isolated `umask 0477`, `0500` replacement, foreign sticky `01777`, staging-parent vs credential/lock ACL split, macOS deny-delete `$HOME` staging acceptance vs final-dir/file refusal, injected `EOPNOTSUPP` refusal before `mkdirat`/secret I/O/lock init, `nlink == 1` Btrfs, persistent `0600` lock convergence & ancestor swap, `0400`/`0644`, `1_048_576`/`1_048_577`, pre-publication `fchmod` failure, post-metadata growth stopping at `1_048_577` bytes, full-class `3xx` `300`/`302`/`304`, and post-header stalled-body cancellation), and `proptest` suites pass under locked `nextest`.
- [ ] Workspace verification passes: `CARGO_TERM_QUIET=true cargo fmt -- --check && CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings && CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked`.
- [ ] Environment isolation, plugin boundary, `unsafe_code = "forbid"` (SDK crates) / audited `deny` (`noko-fsafe`), `< 1000` line limit, D12/D14/D15/D19/D20/D21, and Lean traceability verified.

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; Rust implementation remains pending.
**Blockers**: None.

### Session: 2026-11-29
**Tasks Completed**: Normalized umbrella and child plans (`p1-04a-noko-fsafe-acl`, `p1-04-noko-oauth`, `p1-05-noko-google-auth`) for `IMPL-01B` with Option A + Option 3A, fail-closed Linux `EOPNOTSUPP`, full-class `3xx`, stalled-body cancellation, `TokioProcessSpawner` without `rustix`, and descriptor-pinned refresh lock.
**Blockers**: None.

## Related Plans

- **Depends On**: Wave 1 foundation capabilities through consumer-side interfaces; `p1-gatewaykit-graphql.md` for the tool kit.
- **Next**: Official plugin and composition-root implementations.
