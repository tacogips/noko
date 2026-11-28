# IMPL-01 Wave 4: crates/sdk/noko-google-auth Implementation Plan

**Plan ID**: `p1-05-noko-google-auth`
**Status**: Ready (Wave 4)
**Parent Umbrella**: `impl-plans/active/p1-oauth-googleauth.md`
**Depends On**: `p1-01-workspace-sdk-scaffold`, `p1-03-noko-tool-kit`, `p1-04-noko-oauth`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1–1.2, 4.2, 6, 7.1, 8.1–8.2); `design-docs/specs/decisions.md` (`D1`–`D21`); `formal/NokoSpec/Common/{GoogleTokenSource,WriteRetry}.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean` (lines 6–61, 108–125)

---

## 1. Intent, Context, and Ownership

Implement `crates/sdk/noko-google-auth`, the Layer 1 shared Google authentication SDK crate providing: all 10 `GoogleProduct` profiles (`calendar`, `gmail`, `docs`, `sheets`, `drive`, `analytics`, `marketing` sub-products, `ocr`, `service`, `youtube`) with exact role scopes, isolated `env.rs` canonical `NOKO_*` + legacy `*_GATEWAY_*` conflict-checking resolution over `&EnvMap`, `GoogleTokenSource` precedence (`Explicit > Stored > !revoked Legacy > None`) & 60s refresh margin with singleflight + `noko-flock`, zero-unsafe single-FD pinned-directory `FsafePrivateStorage` (`rustix::fs` + `fchmod(0600)` + `Read::take(1_048_577)` + directory-identity fail-closed check), dual full/minimal Google OAuth client & redirect validation, hardened `CallbackServer`, `gcloud` CLI runner, exact 17-step `Bootstrap` + `BootstrapMiddleware`, and `WriteRetry`-compliant `AuthMiddleware` with single eligible 401 reactive refresh.

`Cargo.toml` and `Cargo.lock` are frozen by Wave 1 (`p1-01-workspace-sdk-scaffold`); `noko-tool-kit` and `noko-oauth` are landed in Waves 2–3. This worker touches ONLY `crates/sdk/noko-google-auth/{src,tests}` and its own progress log.

### Write Ownership

- **writePaths**: `crates/sdk/noko-google-auth/src`, `crates/sdk/noko-google-auth/tests`, `impl-plans/active/p1-05-noko-google-auth.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-google-auth/Cargo.toml`, `crates/foundation/noko-fsafe/*`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`), `std::env::var*`/`vars*`/`set_var` in `src/`, or `#[async_trait]`.
- Do NOT mutate process-wide `umask` anywhere in `src/` or `tests/` (test `umask 0477` in an isolated child process!).
- Do NOT emit `"gateway"` in user-facing help, errors, logs, or JSON envelopes (`D12`); legacy `*_GATEWAY_*` and `*-gateway` constants are confined strictly to `src/env.rs`.
- Do NOT implement Google Slides (`slides`) or downstream plugin crates.
- Do NOT exceed 999 lines in any `.rs` file; split submodules cleanly (e.g., `storage/` or `bootstrap/` if needed).

---

## 2. Repository Patterns to Follow

- Owner policy validation (exact `allowed_perm: None` -> `mode & 0o077 == 0`): `crates/foundation/noko-fsafe/src/path.rs:77-112`.
- Safe descriptor `fchmod`: `crates/foundation/noko-fsafe/src/tree.rs:162`.
- Bounded stream cap (`take(max_bytes + 1)`): `crates/foundation/noko-fsafe/src/private.rs:126-141`.
- Cross-process advisory flock: `crates/foundation/noko-flock/src/file_unix.rs:18-94`.
- Dispatch certainty & `WriteRetryDecision`: `crates/foundation/noko-httpx/src/dispatch.rs:1-112`, `crates/foundation/noko-httpx/src/stage.rs:1-24`, and `crates/foundation/noko-httpx/src/client.rs:87-97` (`RefuseRedirects` returns `Ok(3xx)` without following).
- Formal specs (authoritative in-workspace sources of truth): `formal/NokoSpec/Common/GoogleTokenSource.lean:1-35`, `formal/NokoSpec/Common/WriteRetry.lean:1-33`, and `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean:6-61,108-125` (exact 10-product / 9-role / 5-marketing-subproduct scope matrix and least-privilege/role-rejection theorems).

---

## 3. Deliverables and Contracts

### Module Layout (Every `.rs` File Strictly `< 1000` Lines)

- `src/lib.rs`: public module exports & re-exports (`SecretString` from `noko_oauth`).
- `src/error.rs`: `StorageError`, `ConfigError`, `CallbackError`, `ProcessError`, `BootstrapError`, `AuthError` (`thiserror`, D12-clean prose, e.g., `"Authentication configuration failed"`).
- `src/product.rs`: `#[non_exhaustive] pub enum GoogleProduct { Calendar, Gmail, Docs, Sheets, Drive, Analytics, Marketing, Ocr, Service, Youtube }`, `GoogleRole` (`Reader`, `Draft`, `Sender`, `Threads`, `MessageBox`, `Writer`, `Deleter`, `Admin`, `Auth`), `MarketingSubProduct` (`GoogleAds`, `AdSense`, `AdMob`, `AnalyticsData`, `SearchConsole`), `scopes_for(product, role, sub_product)` strictly matching the authoritative in-workspace scope matrix in `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean:6-61,108-125` mapped to Google OAuth scope URIs (`https://www.googleapis.com/auth/<suffix>` such as `calendar.events.readonly`, `calendar.events`, `calendar.calendarlist.readonly`, `calendar.freebusy`, `gmail.readonly`, `gmail.compose`, `gmail.send`, `gmail.modify`, `gmail.insert`, `documents.readonly`, `documents`, `spreadsheets.readonly`, `spreadsheets`, `drive.readonly`, `drive.file`, `analytics.readonly`, `tagmanager.readonly`, `analytics`, `analytics.edit`, `analytics.manage.users`, `analytics.manage.users.readonly`, `tagmanager.edit.containers`, `tagmanager.edit.containerversions`, `tagmanager.publish`, `tagmanager.delete.containers`, `tagmanager.manage.accounts`, `tagmanager.manage.users`, `adwords`, `adsense.readonly`, `admob.readonly`, `admob.report`, `admob.monetization`, `webmasters.readonly`, `cloud-platform`, `youtube.readonly`, `youtube.force-ssl`, plus `https://mail.google.com/` for `gmailFull`; `gcloud` login appends `https://www.googleapis.com/auth/cloud-platform` when missing), `requires_custom_gcloud_client(product)` (true for all except `Service` and `Ocr`), `is_guarded_revoke_product(product)` (`Gmail | Docs | Sheets | Drive | Ocr`).
- `src/env.rs`: `ProfileName` (`1..=128` ASCII `[A-Za-z0-9_-]`, rejecting `.` and `..`), canonical `NOKO_*` + isolated legacy `*_GATEWAY_*` + legacy XDG dir lookup exclusively over `&EnvMap` (NEVER `std::env::*`), fail-closed conflict error when canonical and legacy alias hold distinct non-empty values, absolute XDG path checks (`HOME`, `XDG_CONFIG_HOME`, `XDG_STATE_HOME`), `TokenSource::{Explicit, Stored, Legacy, None}` selection (`select_token_source(explicit, stored, legacy, revoked)` matching `GoogleTokenSource.lean`, counting empty-string explicit env vars as present, excluding legacy whenever `.migration-complete` / revocation sentinel exists), `refresh_due(now, expires_at, margin = 60)` (`expires_at <= now + 60`), config resolution with callback isolation rule (product with its own `oauth-client.json` or env client NEVER falls back to shared `service` `oauth-callback.json`).
- `src/storage.rs` (resolving `IMPL01-DESIGN-01`, `-02`, `-05`, `-06`):
  - `pub const MAX_PRIVATE_FILE_BYTES: u64 = 1_048_576;`
  - `PrivateStorage` trait (`read`, `write`, `delete`, `exists`) + default `FsafePrivateStorage` (zero `unsafe`, zero Foundation API changes) using `rustix::fs::{openat, statat, mkdirat, fstat, fchmod, renameat, unlinkat, fsync}`, `rustix::process::geteuid`, `uuid::Uuid`, and `noko_fsafe::{check_owner_policy, OwnerCheck, FileInfo, FileKind, Identity, FsafeError, valid_component}`:
    - **Single pinned final directory FD**: walk from `/` via `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)` (creating missing segments with `0700` on write; traversing normal `0755` ancestors untouched; tolerating ONLY root-owned `/var` and `/tmp` under root-owned non-group/world-writable parent on `#[cfg(target_os = "macos")]`), validate final `dir_fd` via `fstat` + `check_owner_policy(..., &OwnerCheck { want_dir: true, require_single_link: false, allowed_perm: None }, euid)` (`uid == euid`, `mode & 0o077 == 0`), and capture `(dev, ino)` `Identity`.
    - **`read`**: open `leaf` directly on THAT SAME `dir_fd` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`), validate via `fstat` + `check_owner_policy(..., &OwnerCheck { want_dir: false, require_single_link: false, allowed_perm: None }, euid)` (accepting readable owner-only `0400`/`0600`, rejecting `0644`, foreign owner, symlinks, non-regular files) + `info.size <= 1_048_576`, then stream from that SAME verified FD via `Read::take(1_048_577)` rejecting `bytes.len() > 1_048_576` with `StorageError::TooLarge` before returning or parsing. Provide an internal/testable stream-hook seam so deterministic tests can simulate post-`fstat` growth to `1_048_577+` bytes and assert consumption stops at `1_048_577`.
    - **`write`**: (1) reject `data.len() > 1_048_576` BEFORE touching disk (prior credential intact); (2) pin & validate final `dir_fd` once; (3) validate any pre-existing `leaf` directly on `dir_fd` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, ignoring only `ENOENT`, `OwnerCheck { want_dir: false, require_single_link: false, allowed_perm: None }`, `size <= 1_048_576`); (4) create temp file directly in `dir_fd` (`O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600`); (5) enforce exact `0600` on `&temp_fd` via `rustix::fs::fchmod(&temp_fd, Mode::from_raw_mode(0o600))` (EINTR retry; independent of inherited `umask`, never touching process `umask`); (6) write `data` + `fsync(&temp_fd)`; (7) re-verify live parent path (without disallowed symlinks) still resolves to recorded `dir_fd` `(dev, ino)` `Identity` (failing closed with `StorageError::DirectoryIdentityChanged` if replaced; expose a testable hook seam between validation and publication); (8) `renameat(&dir_fd, temp, &dir_fd, leaf)` + `fsync(&dir_fd)`. Any error before `renameat` (including `fchmod`, write, `fsync`, or directory-identity mismatch) runs best-effort `unlinkat(&dir_fd, temp)` and preserves the prior credential intact.
  - Token-file singleflight refresh coordinator: per-profile `tokio::sync::Mutex` + cross-process `noko_flock::LockFile::open(<token_path>.lock)` (`LockMode::Exclusive`, `lock_async`) with post-lock freshness re-check (`!refresh_due`).
- `src/client_config.rs`:
  - `ValidatedRedirectUri::{Https(Url), HttpLoopback(Url)}` (`<= 2048` bytes, no `%`, no userinfo, no query, no fragment, port `1..=65535`, printable ASCII path `33..=126`).
  - `OAuthClientConfig::{Installed { client_id, auth_uri, token_uri, redirects }, Web { client_id, client_secret: SecretString, auth_uri, token_uri, redirects }}` (Installed requires `HttpLoopback`; Web requires non-empty `client_secret` and exact match in `redirects`).
  - `validate_full_client(&[u8]) -> Result<OAuthClientConfig, ConfigError>`: root object with EXCLUSIVELY `"installed"` OR `"web"` (`null` counts as present -> error), non-empty `client_id`, `auth_uri` strictly `https://accounts.google.com/o/oauth2/auth` or `https://accounts.google.com/o/oauth2/v2/auth`, `token_uri` strictly `https://oauth2.googleapis.com/token`, non-empty `redirect_uris` all passing `ValidatedRedirectUri`.
  - `validate_desktop_gcloud_client(&[u8]) -> Result<DesktopClient, ConfigError>`: accepts full or minimal `{"installed": {"client_id": "<non-empty>"}}` (`<= 1 MiB`), rejects `"web"`-only / missing `"installed"` / empty `client_id` / oversized; if `auth_uri` or `token_uri` is explicitly present, still enforces the exact Google allowlist above. Rejects simultaneous `OAUTH_CLIENT_JSON` and `OAUTH_CLIENT_PATH`.
- `src/callback.rs`: `CallbackServer` over `noko_oauth::LoopbackListener` (`max_request_bytes = 16_384`): validates exact path, non-duplicate query keys, exact `state`, XOR of `code` and `error`, Google `iss == "https://accounts.google.com"` when present, strict query-param allowlist, and strict printable ASCII `33..=126` (`0x21..=0x7E`, rejecting bytes `128..=255`!) `<= 8192` bytes BEFORE sending HTTP `200`; answers invalid/stray probes with HTTP `400` up to 32 rejections.
- `src/gcloud.rs`: dyn-compatible boxed-future `ProcessRunner` trait + default `TokioProcessRunner` (argv-only, `env_clear()` + isolated env `CLOUDSDK_CONFIG=<profile-dir>/gcloud`, `CLOUDSDK_CORE_LOG_HTTP=false`, `CLOUDSDK_CORE_VERBOSITY=warning`, strips `GOOGLE_APPLICATION_CREDENTIALS` & `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`; resolves canonical `NOKO_GOOGLE_GCLOUD_PATH` / legacy `GOOGLE_GATEWAY_GCLOUD_PATH` [must be absolute & executable] else `gcloud` on `EnvMap["PATH"]`; non-interactive `print-access-token`/`revoke`: 30s timeout, 8,192-byte stdout cap draining excess, Unix `Command::process_group(0)` + `rustix::process::kill_process_group` `SIGTERM` -> 2s -> `SIGKILL`, stdout never leaked in errors; interactive `login`: TTY/pipe routing to `stderr`).
- `src/bootstrap.rs`: exact 17-step `Bootstrap::prepare` (`design-aiagents-acp.md` §4.2 & `p1-oauth-googleauth.md` Ordered Bootstrap Decision Tree) + `BootstrapMiddleware<R: Runner>` implementing `noko_tool_kit::Runner`, propagating `cancel` and `stdin`, deferring obsolete-file cleanup until downstream exit `0`, enforcing step-13 revoke rules (single explicit `--credential`/`--profile`/`--oauth-profile`, exact `--confirm-credential <profile>` on `gmail`/`docs`/`sheets`/`drive`/`ocr`, zero `gcloud` spawn on invalid/missing/duplicate/mismatched flags, removing `provider.json` ONLY after `gcloud` exits `0`), writing revocation sentinel on `logout`/`revoke`, and emitting exit `4` + `AUTH_REQUIRED` JSON envelope on stderr (`"Authentication configuration failed"`).
- `src/http_auth.rs`: dyn-compatible boxed-future `TokenProvider`, consumer-side buffered `AuthHttpTransport` trait, `AuthRequest`, default `HttpxAuthTransport`, and `AuthMiddleware<T: AuthHttpTransport>` (zero direct `hyper` dependency required; `noko-google-auth` never names `hyper::body::Incoming`):
  ```rust
  pub struct AuthRequest {
      pub request: http::Request<bytes::Bytes>,
      pub safe_method: bool,
      pub replayable_body: bool,
      pub allow_auth_replay: bool,
  }
  pub trait AuthHttpTransport: Send + Sync {
      fn send<'a>(&'a self, req: AuthRequest, cancel: &'a CancellationToken)
          -> Pin<Box<dyn Future<Output = Result<http::Response<bytes::Bytes>, noko_httpx::HttpxError>> + Send + 'a>>;
  }
  ```
  `HttpxAuthTransport` wraps `noko_httpx::HttpxClient` (`RedirectPolicy::RefuseRedirects`) and buffers the response via `noko_httpx::read_body(resp, max_response_bytes)` so `hyper::body::Incoming` is inferred internally without adding `hyper` to `Cargo.toml`. `AuthMiddleware<T: AuthHttpTransport>` injects `Authorization: Bearer <token>`, strictly obeys `WriteRetryDecision` (`bytes_written == true` -> `Unknown`, never retry; pre-dispatch retries only when `safe_method == true`), never follows or retries `3xx` responses, and performs at most one reactive `401` force-refresh + replay iff (1) credential source is refreshable (never static explicit env token), (2) `replayable_body == true`, and (3) `allow_auth_replay == true`; a second `401` fails immediately with `AuthError::AuthRequired`.
- `tests/`: `storage_security.rs`, `client_callback.rs`, `bootstrap_gcloud.rs`, `http_auth.rs`, `google_auth_proptest.rs`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - **Never reopen parent path during `write` (`IMPL01-DESIGN-01`)**: `fstat` validation, existing-leaf check, temp creation, `fchmod`, `renameat`, and dir `fsync` MUST all run against the SAME `dir_fd`, plus explicit live `(dev, ino)` identity check before `renameat`.
  - **`allowed_perm: None` vs emitted `0600` (`IMPL01-DESIGN-02`, `-05`)**: `OwnerCheck { allowed_perm: Some(0o600) }` rejects valid `0400` credentials! Use `allowed_perm: None` (`mode & 0o077 == 0`) for reading/checking existing credentials and `fchmod(&temp_fd, Mode::from_raw_mode(0o600))` before `fsync`/`renameat` so inherited `umask 0477` still publishes readable `0600`.
  - **Streamed read cap (`IMPL01-DESIGN-06`)**: enforce BOTH `fstat` `size <= 1_048_576` AND `Read::take(1_048_577)` rejecting `> 1_048_576` bytes.
  - **`noko_httpx::RedirectPolicy::RefuseRedirects` returns `Ok(3xx)`**: `crates/foundation/noko-httpx/src/client.rs:87-97` returns `Ok(response)` on `301`/`302`/`303`/`307`/`308` rather than following or returning an error. `HttpxAuthTransport` and `AuthMiddleware` MUST NEVER follow or retry `3xx` responses.
  - **Strict ASCII `33..=126` in `CallbackServer`**: reject bytes `>= 128` as well as `< 33` and `127` BEFORE sending HTTP `200`.
  - **Guarded revoke zero-spawn rule**: missing, duplicate, or mismatched `--confirm-credential` MUST fail before spawning `gcloud`.
- **Unit & integration test cases (input -> expected)**:
  - **Product scopes (`GoogleOAuthScope.lean:6-61,108-125`)**: `reader_scopes_no_write` across `gmail`, `docs`, `sheets`, `drive`, `calendar`, `analytics`, `youtube`; `non_marketing_rejects_sub` (supplying `MarketingSubProduct` for any non-`Marketing` product -> `None`/error); `marketing_readonly_subs_reject_non_reader` (`adsense`, `analyticsData`, `searchConsole` reject non-`Reader`); `admob_rejects_deleter_admin` (`AdMob` accepts `Reader`/`Writer`, rejects `Deleter`/`Admin`); `gcloud` appends `cloud-platform` when absent.
  - **Storage security regressions (all mandatory)**:
    1. Directory replacement between validation and publication -> fails closed (`DirectoryIdentityChanged`), zero credential written to replacement directory.
    2. Replacing existing owner-owned `0400` regular credential in `0700` dir -> succeeds and publishes `0600`.
    3. Existing `0644` (or group/other-accessible) credential -> rejected (`PermissiveMode`), prior contents untouched.
    4. `1_048_576` bytes -> write + read round-trip succeeds.
    5. `1_048_577` bytes write -> rejected (`TooLarge`) before disk mutation, prior credential intact.
    6. Isolated child process running with `umask 0477` -> `write` publishes readable `0600` credential; simulated pre-publication `fchmod` failure -> temp unlinked, prior credential intact.
    7. Controlled post-`fstat` growth fixture (`fstat.size = 1_048_576`, stream yields `1_048_577+` bytes) -> returns `TooLarge`, zero payload returned, reader stops after consuming at most `1_048_577` bytes.
    8. Disallowed symlink at ancestor or leaf -> rejected (`Symlink`); ordinary `0755` ancestors -> accepted untouched; cross-process `flock` + singleflight refresh -> single token refresh call.
  - **Client & callback**: foreign `auth_uri`/`token_uri` rejected in both full and minimal desktop inputs; both `"installed"` and `"web"` or `null` rejected; minimal `{"installed":{"client_id":"abc"}}` accepted for `gcloud` login; non-ASCII byte `0x80` in callback rejected with HTTP `400` before `200`; 32 stray probes answered `400`, 33rd fails closed.
  - **Bootstrap & revoke**: all 17 steps exercised with mock `ProcessRunner` and mock `Runner`; invalid/missing/duplicate/mismatched revoke -> 0 `gcloud` calls; exit-0 revoke deletes `provider.json` and writes sentinel; non-zero downstream preserves obsolete files; explicit external credential untouched by `logout`.
  - **`http_auth`**: deterministic mock `AuthHttpTransport` tests injecting `HttpxError::Transport { failure: DispatchFailure { bytes_written: true/false, .. } }` (`bytes_written == true` -> `Unknown` with 0 retries; pre-dispatch `safe_method == true` retries, `safe_method == false` stops), `401` -> `200` eligible refresh + replay (1 refresh), `401` -> `401` fails immediately with `AuthRequired`, static explicit token or `replayable_body == false` or `allow_auth_replay == false` on `401` -> 0 refresh/replay; plus end-to-end `wiremock` tests through `HttpxAuthTransport` covering bearer header injection, 302 non-follow/non-retry under `RedirectPolicy::RefuseRedirects`, and live `401` -> `200` replay.
- **Required `proptest` suites (generated-input invariants)**:
  - `select_token_source(explicit, stored, legacy, revoked)` matches `GoogleTokenSource.lean` theorems (`explicit_precedence`, `stored_precedence`, `revoked_excluded`) and `refresh_due(now, expires_at, 60)` holds iff `expires_at <= now + 60`.
  - `ProfileName::parse` accepts iff length `1..=128` and all bytes ASCII `[A-Za-z0-9_-]` (never `.` or `..`).
  - `ValidatedRedirectUri` rejects all URIs `> 2048` bytes or containing `%`, userinfo, query, fragment, port `0`, or non-`33..=126` path chars.
  - `WriteRetry` matrix over generated `(stage, bytes_written, safe_method)` never returns `Retry` when `bytes_written == true` or `safe_method == false` or `stage == Response`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-google-auth --lib --locked` -> library compiles cleanly without dev-dep unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-google-auth -- --check` -> formatting clean.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-google-auth --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-google-auth --locked` -> all unit, storage-security, umask-child, bootstrap, `wiremock`, and `proptest` suites execute and pass.

### Completion Criteria

- [ ] All modules (`error`, `product`, `env`, `storage`, `client_config`, `callback`, `gcloud`, `bootstrap`, `http_auth`) implemented under `crates/sdk/noko-google-auth/src/`.
- [ ] Every `.rs` file is strictly `< 1000` lines; zero `unsafe`; zero `std::env::*` in `src/`; D12 clean.
- [ ] All 8 storage security regressions (including directory swap, `0400`/`0644`, `1_048_576`/`1_048_577`, isolated `umask 0477` + `fchmod` failure, post-metadata growth stopping at `1_048_577`), 17-step bootstrap, `WriteRetry` + 401 refresh, and `proptest` suites pass under locked `nextest`.
- [ ] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-28
- **Status**: Planned (Wave 4 child plan authored for `IMPL-01`).
- **Notes**: Ready for execution after `p1-01-workspace-sdk-scaffold`, `p1-03-noko-tool-kit`, and `p1-04-noko-oauth`.
