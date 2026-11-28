# IMPL-01B Wave 2: crates/sdk/noko-google-auth Implementation Plan

**Plan ID**: `p1-05-noko-google-auth`
**Status**: Ready (Wave 2, depends on `p1-04a-noko-fsafe-acl` and `p1-04-noko-oauth`)
**Parent Umbrella**: `impl-plans/active/p1-oauth-googleauth.md`
**Depends On**: `p1-04a-noko-fsafe-acl`, `p1-04-noko-oauth` (`p1-01-workspace-sdk-scaffold` and `p1-03-noko-tool-kit` are already landed at HEAD `b481f5c`)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1–1.2, 4.2, 6, 7.1, 8.1–8.2 items 1, 6, 7); `design-docs/specs/decisions.md` (`D1`–`D21`); `formal/NokoSpec/Common/{GoogleTokenSource,WriteRetry}.lean`; `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean` (lines 6–61, 63–90, 105–132, 168–169)

---

## 1. Intent, Context, and Ownership

Implement `crates/sdk/noko-google-auth`, the Layer 1 shared Google authentication SDK crate providing:
- All 10 `GoogleProduct` profiles (`calendar`, `gmail`, `docs`, `sheets`, `drive`, `analytics`, `marketing` sub-products, `ocr`, `service`, `youtube`) with exact role scopes matching `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean`,
- Isolated `env.rs` canonical `NOKO_*` + legacy `*_GATEWAY_*` conflict-checking resolution strictly over `&EnvMap`,
- `GoogleTokenSource` precedence (`Explicit > Stored > !revoked Legacy > None`) and 60s proactive refresh margin with in-process singleflight + descriptor-pinned `<token_leaf>.lock` wrapped via `noko_flock::LockFile::from_file`,
- Zero-`unsafe` single-FD pinned-directory `FsafePrivateStorage` consuming `noko_fsafe::{check_owner_policy, has_extended_acl, staging_parent_acl_safe}` (separating staging-parent classification via `staging_parent_acl_safe` under Option 3A from strict ACL refusal via `has_extended_acl` under Option A, and failing closed on unverifiable ACL errors including Linux `EOPNOTSUPP`), staged `umask 0477`-safe fresh directory creation via `renameat_with(RenameFlags::NOREPLACE)`, `fchmod(0o600)`, `Read::take(1_048_577)`, and directory-identity checks,
- Dual full/minimal Google OAuth client and redirect validation,
- Hardened `CallbackServer` (strict ASCII `33..=126`, 32-probe cap),
- `gcloud` CLI runner (`TokioProcessRunner` using `Command::process_group(0)` + `rustix::process::kill_process_group`),
- Exact 17-step `Bootstrap` + `BootstrapMiddleware`,
- `WriteRetry`-compliant `AuthMiddleware` + buffered `HttpxAuthTransport` carrying `CancellationToken` across both dispatch and response-body buffering, with single eligible `401` reactive refresh.

`Cargo.toml` and `Cargo.lock` are frozen at HEAD `b481f5c`; `noko-tool-kit` is landed; `noko-fsafe` ACL helpers (`p1-04a-noko-fsafe-acl`) and `noko-oauth` (`p1-04-noko-oauth`) land in Wave 1. This worker touches ONLY `crates/sdk/noko-google-auth/{src,tests}` and its own progress log.

### Write Ownership

- **writePaths**: `crates/sdk/noko-google-auth/src`, `crates/sdk/noko-google-auth/tests`, `impl-plans/active/p1-05-noko-google-auth.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-google-auth/Cargo.toml`, `crates/foundation/noko-fsafe/*`, `crates/foundation/noko-flock/*`, sibling SDK crates (`noko-acp`, `noko-tool-kit`, `noko-oauth`), `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`), `std::env::var*`/`vars*`/`set_var` in `src/`, or `#[async_trait]`.
- Do NOT mutate process-wide `umask` anywhere in `src/` or `tests/` (test `umask 0477` exclusively in an isolated non-root child process).
- Do NOT emit `"gateway"` in user-facing help, errors, logs, or JSON envelopes (`D12`); legacy `*_GATEWAY_*` and `*-gateway` constants are confined strictly to `src/env.rs`.
- Do NOT implement Google Slides (`slides`) or downstream plugin crates.
- Do NOT exceed 999 lines in any `.rs` file (`noko-archtest` `FileLengthLimit`); split submodules cleanly (for example `src/storage/{mod,dir,lock}.rs` or `src/bootstrap/{mod,steps}.rs`) whenever a file approaches ~700 lines.

---

## 2. Repository Patterns to Follow

- Owner policy validation (`allowed_perm: None` -> `mode & 0o077 == 0`): `crates/foundation/noko-fsafe/src/path.rs:check_owner_policy` (lines 77–112).
- Descriptor-level ACL helpers (added in Wave 1 `p1-04a-noko-fsafe-acl`): `crates/foundation/noko-fsafe/src/lib.rs:{has_extended_acl, staging_parent_acl_safe}`.
- Safe descriptor `fchmod`: `crates/foundation/noko-fsafe/src/tree.rs:162`.
- Bounded stream cap (`take(max_bytes + 1)`): `crates/foundation/noko-fsafe/src/private.rs:read_private` (lines 126–141).
- Descriptor-based advisory flock (do NOT call `LockFile::open`): `crates/foundation/noko-flock/src/file_unix.rs:LockFile::from_file` and `LockFile::lock_async` (lines 41–89).
- Dispatch certainty, `RefuseRedirects`, and body buffering: `crates/foundation/noko-httpx/src/dispatch.rs:DispatchFailure` (lines 1–33), `crates/foundation/noko-httpx/src/stage.rs:Stage` (lines 1–24), `crates/foundation/noko-httpx/src/client.rs:HttpxClient::perform` (lines 87–97, 334–343), and `crates/foundation/noko-httpx/src/body.rs:read_body` (lines 7–29).
- Authoritative formal specs: `formal/NokoSpec/Common/GoogleTokenSource.lean:1-35`, `formal/NokoSpec/Common/WriteRetry.lean:1-33`, and `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean:6-61,63-90,105-132,168-169`.

---

## 3. Deliverables and Contracts

### Module Layout (Every `.rs` File Strictly `< 1000` Lines; Split Submodules as Needed)

- `src/lib.rs`: public module exports and re-exports (`SecretString` from `noko_oauth`).
- `src/error.rs`: `StorageError` (including `DirectoryIdentityChanged`, `PermissiveMode`, `TooLarge`, `Symlink`, `NotOwner`, `UnsafeAcl`, `AclUnverifiable`, `InvalidPath`, `NotFound`, `Io`), `ConfigError`, `CallbackError`, `ProcessError`, `BootstrapError`, `AuthError` (`Cancelled`, `AuthRequired`, `UnknownOutcome`, `Transport`, `RedirectRefused`, `Config`, `Storage`, `Io`) — all `thiserror`, D12-clean prose (`"Authentication configuration failed"`).
- `src/product.rs`: `#[non_exhaustive] pub enum GoogleProduct { Calendar, Gmail, Docs, Sheets, Drive, Analytics, Marketing, Ocr, Service, Youtube }`, `GoogleRole` (`Reader`, `Draft`, `Sender`, `Threads`, `MessageBox`, `Writer`, `Deleter`, `Admin`, `Auth`), `MarketingSubProduct` (`GoogleAds`, `AdSense`, `AdMob`, `AnalyticsData`, `SearchConsole`), `scopes_for(product, role, sub_product)` strictly matching `formal/NokoSpec/Plugins/Google/GoogleOAuthScope.lean:6-61,108-125` mapped to Google OAuth URIs (`https://www.googleapis.com/auth/<suffix>` plus `https://mail.google.com/` for `gmailFull`; `gcloud` login appends `https://www.googleapis.com/auth/cloud-platform` when missing), `requires_custom_gcloud_client(product)` (true for all except `Service` and `Ocr`), `is_guarded_revoke_product(product)` (`Gmail | Docs | Sheets | Drive | Ocr`), and `is_invalid_rapt(oauth_error, oauth_error_subtype)` (`invalid_grant` + `invalid_rapt` -> non-retried `AuthRequired`).
- `src/env.rs`: `ProfileName` (`1..=128` ASCII `[A-Za-z0-9_-]`, rejecting `.` and `..`), canonical `NOKO_*` + isolated legacy `*_GATEWAY_*` + legacy XDG dir lookup exclusively over `&EnvMap` (NEVER `std::env::*`), fail-closed conflict error when canonical and legacy alias hold distinct non-empty values, external-credential single-source conflict & profile-shadows-product selection matching `GoogleOAuthScope.lean:63-90,126-132`, absolute XDG path checks (`HOME`, `XDG_CONFIG_HOME`, `XDG_STATE_HOME`), `TokenSource::{Explicit, Stored, Legacy, None}` selection (`select_token_source(explicit, stored, legacy, revoked)` matching `GoogleTokenSource.lean`, counting empty-string explicit env vars as present, excluding legacy whenever `.migration-complete` / revocation sentinel exists), `refresh_due(now, expires_at, margin = 60)` (`expires_at <= now + 60`), and config resolution with callback isolation rule (product with its own `oauth-client.json` or env client NEVER falls back to shared `service` `oauth-callback.json`).
- `src/storage.rs` (or `src/storage/{mod,dir,lock}.rs` to stay well under 1000 lines):
  - `pub const MAX_PRIVATE_FILE_BYTES: u64 = 1_048_576;`
  - Injectable `AclProbe` seam (for deterministic unit/security tests) separating staging-parent classification from strict ACL absence:
    ```rust
    #[cfg(unix)]
    pub trait AclProbe: Send + Sync {
        fn has_extended_acl(&self, fd: std::os::fd::BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError>;
        fn staging_parent_acl_safe(&self, fd: std::os::fd::BorrowedFd<'_>) -> Result<bool, noko_fsafe::FsafeError>;
    }
    ```
    Default `FsafeAclProbe` delegates directly to `noko_fsafe::has_extended_acl(fd)` and `noko_fsafe::staging_parent_acl_safe(fd)`.
  - `PrivateStorage` trait (`read`, `write`, `delete`, `exists`) + `FsafePrivateStorage` (zero `unsafe`, consuming `rustix::fs::{openat, statat, mkdirat, chmod, fstat, fchmod, renameat, renameat_with, RenameFlags, unlinkat, fsync}`, `rustix::process::geteuid`, `uuid::Uuid`, `noko_fsafe::{check_owner_policy, has_extended_acl, staging_parent_acl_safe, OwnerCheck, FileInfo, FileKind, Identity, FsafeError, valid_component}`):
    - **Pinned directory traversal & staged `umask 0477`-safe fresh creation**:
      - Walk from `/` via `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`, traversing normal `0755` ancestors untouched and permitting ONLY root-owned `/var` and `/tmp` under a root-owned non-group/world-writable parent on `#[cfg(target_os = "macos")]`.
      - On `write` (and refresh-lock initialization), when a component `name` is missing (`ENOENT`), NEVER call `mkdirat`, `chmodat`, `chmod`, or `fchmod` on `name` directly and never mutate process `umask`:
        1. **Trusted staging-parent check BEFORE any mutation**: `fstat(&parent_fd)` MUST show `FileType::Directory`, `uid == euid`, `mode & 0o022 == 0` (foreign-owned sticky `01777` and group/world-writable parents are rejected fail-closed before any mutation), AND `acl_probe.staging_parent_acl_safe(parent_fd.as_fd()) == Ok(true)` (accepting clean ACL-free parents and stock macOS `$HOME` carrying only non-inheritable `0: group:everyone deny delete`; failing closed on `Ok(false)` or `Err(_)` including `EOPNOTSUPP` before any `mkdirat`).
        2. Stage hidden sibling `tmp_dir = format!(".noko-dir-{}.tmp", Uuid::new_v4().simple())` via `mkdirat(&parent_fd, &tmp_dir, Mode::from_raw_mode(0o700))`.
        3. Try `openat(&parent_fd, &tmp_dir, OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC, Mode::empty())` first: if `Ok(dir_fd)`, verify via `fstat` that `Directory`, `uid == euid`, `mode & 0o777 == 0o700` (NO fixed directory `st_nlink` check -> accepts `st_nlink == 1` on Linux Btrfs) with ZERO `fchmod`/`chmod` issued (if `mode & 0o777 != 0o700`, fail closed WITHOUT modifying mode or contents).
        4. ONLY on `Err(Errno::ACCES)` (inherited `umask 0477` yielding `0o300`): open `stage_fd` without following symlinks — macOS `OFlags::from_bits_retain(0x4010_0000) | OFlags::NOFOLLOW | OFlags::CLOEXEC` (`O_SEARCH`); Linux `OFlags::PATH | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC`; other Unix fail closed. Verify `fstat(&stage_fd)` BEFORE chmod (`Directory`, `uid == euid`, `mode & 0o077 == 0`, `mode & 0o400 == 0`; NO fixed `st_nlink` check), record `stage_identity = (dev, ino)`, restore `0o700` strictly on pinned fd/inode (macOS `rustix::fs::fchmod(&stage_fd, Mode::from_raw_mode(0o700))`; Linux `rustix::fs::chmod(format!("/proc/self/fd/{}", stage_fd.as_fd().as_raw_fd()), Mode::from_raw_mode(0o700))`, retrying `EINTR` and failing closed if `/proc/self/fd` unavailable), re-verify `fstat(&stage_fd)` (`mode & 0o777 == 0o700` and unchanged `stage_identity`), and open `dir_fd = openat(&parent_fd, &tmp_dir, OFlags::RDONLY | OFlags::DIRECTORY | OFlags::NOFOLLOW | OFlags::CLOEXEC, Mode::empty())` verifying `fstat(&dir_fd)` matches `stage_identity`, `uid == euid`, and `mode & 0o777 == 0o700`.
        5. Re-verify `parent_fd` still satisfies `uid == euid && mode & 0o022 == 0` and `acl_probe.staging_parent_acl_safe(parent_fd.as_fd()) == Ok(true)`, then publish via `rustix::fs::renameat_with(&parent_fd, &tmp_dir, &parent_fd, name, RenameFlags::NOREPLACE)` (EINTR retry). On `EEXIST`, leave `name` untouched, unlink `tmp_dir` ONLY after verifying `statat(&parent_fd, &tmp_dir, SYMLINK_NOFOLLOW)` still matches `stage_identity`, and return `StorageError::DirectoryIdentityChanged`. On `Ok(())`, `fsync(&parent_fd)`, verify `statat(&parent_fd, name, SYMLINK_NOFOLLOW)` matches `stage_identity`, and continue with `dir_fd`.
      - **Final credential directory validation (on EVERY `read`, `write`, and lock open, whether existing or freshly created)**: `fstat(&dir_fd)` + `check_owner_policy(..., &OwnerCheck { want_dir: true, require_single_link: false, allowed_perm: None }, euid)` AND strictly truthful `acl_probe.has_extended_acl(dir_fd.as_fd()) == Ok(false)` (refusing ANY extended ACL — including deny-delete-only — or `Err(_)` including `EOPNOTSUPP` before reading or mutating any entry). Capture `dir_identity = (dev, ino)`.
    - **`read`**: open `leaf` directly on THAT SAME `dir_fd` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`), validate via `fstat` + `check_owner_policy(..., &OwnerCheck { want_dir: false, require_single_link: false, allowed_perm: None }, euid)` + `info.size <= 1_048_576` AND `acl_probe.has_extended_acl(file_fd.as_fd()) == Ok(false)` BEFORE consuming bytes, then stream from THAT SAME FD via `Read::take(1_048_577)` rejecting `> 1_048_576` with `StorageError::TooLarge` (expose a testable stream-hook seam for post-`fstat` growth verification).
    - **`write`**: (1) reject `data.len() > 1_048_576` before touching disk (prior credential intact); (2) pin & validate `dir_fd`; (3) validate any pre-existing `leaf` on `dir_fd` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, ignore `ENOENT`, `OwnerCheck { want_dir: false, require_single_link: false, allowed_perm: None }`, `size <= 1_048_576`, AND `acl_probe.has_extended_acl(existing_fd.as_fd()) == Ok(false)`); (4) create temp file in `dir_fd` (`O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, `0o600`); (5) enforce `rustix::fs::fchmod(&temp_fd, Mode::from_raw_mode(0o600))` (EINTR retry; expose testable `fchmod`-fault seam); (6) verify `acl_probe.has_extended_acl(temp_fd.as_fd()) == Ok(false)` BEFORE writing any secret bytes; (7) write `data` + `fsync(&temp_fd)`; (8) re-verify live parent path resolves (without disallowed symlinks) to recorded `dir_identity` (`StorageError::DirectoryIdentityChanged`; expose testable pre-rename hook seam); (9) `renameat(&dir_fd, temp, &dir_fd, leaf)` + `fsync(&dir_fd)`. Any error before `renameat` unlinks `temp` and leaves prior credential intact.
    - **Descriptor-pinned refresh lock coordinator**: per-profile `tokio::sync::Mutex` + descriptor-pinned `<token_leaf>.lock` strictly relative to the validated pinned profile `dir_fd`/`dir_identity` (NEVER path-based `LockFile::open`, NEVER unlinking canonical `<token_leaf>.lock`):
      1. Pin & validate profile `dir_fd` + `dir_identity` (`uid == euid`, `mode & 0o077 == 0`, `has_extended_acl(&dir_fd) == Ok(false)` — failing closed on `Ok(true)` or `Err(_)` including `EOPNOTSUPP` BEFORE lock creation or open).
      2. Inside `dir_fd`, try `openat(&dir_fd, &lock_name, OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC, Mode::empty())`.
      3. On `ENOENT`, stage `.noko-lock-<uuid>.tmp` (`O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC`, `0o600`), `fchmod(&tmp_fd, 0o600)`, verify `fstat` (`Regular`, `uid == euid`, `mode & 0o777 == 0o600`, `nlink == 1`) and `acl_probe.has_extended_acl(tmp_fd.as_fd()) == Ok(false)`, re-verify live parent path matches `dir_identity`, publish via `renameat_with(&dir_fd, &tmp, &dir_fd, &lock_name, RenameFlags::NOREPLACE)`: winner `fsync`s `dir_fd` and proceeds with `tmp_fd`; contender getting `EEXIST` unlinks ONLY its own `tmp` (after verifying `statat` matches `tmp_fd`'s `(dev, ino)`), drops `tmp_fd`, and retries `openat(O_RDWR | O_NOFOLLOW | O_CLOEXEC)` (bounded retries, e.g. up to 4) to converge onto winner's single canonical `0600` inode.
      4. Validate every opened existing `<token_leaf>.lock` via `fstat` (`Regular`, `uid == euid`, `mode & 0o077 == 0`, `nlink == 1`), `acl_probe.has_extended_acl(lock_fd.as_fd()) == Ok(false)`, and `statat(&dir_fd, &lock_name, SYMLINK_NOFOLLOW)` matching `lock_fd`'s `(dev, ino)`.
      5. Wrap `std::fs::File::from(lock_fd)` via `noko_flock::LockFile::from_file` and call `lock_async(LockMode::Exclusive, poll_interval, cancel)`.
      6. While holding lock and THAT SAME `dir_fd`/`dir_identity`, re-read token through `dir_fd` (checking `!refresh_due`), refresh if still due, and publish through `dir_fd` (which re-verifies `dir_identity` before `renameat`).
- `src/client_config.rs`:
  - `ValidatedRedirectUri::{Https(Url), HttpLoopback(Url)}` (`<= 2048` bytes, no `%`, no userinfo, no query, no fragment, port `1..=65535`, printable ASCII path `33..=126`).
  - `OAuthClientConfig::{Installed { client_id, auth_uri, token_uri, redirects }, Web { client_id, client_secret: SecretString, auth_uri, token_uri, redirects }}`.
  - `validate_full_client(&[u8]) -> Result<OAuthClientConfig, ConfigError>`: root object with EXCLUSIVELY `"installed"` OR `"web"` (`null` counts as present -> error), non-empty `client_id`, `auth_uri` strictly `https://accounts.google.com/o/oauth2/auth` or `https://accounts.google.com/o/oauth2/v2/auth`, `token_uri` strictly `https://oauth2.googleapis.com/token`, non-empty `redirect_uris` all passing `ValidatedRedirectUri`.
  - `validate_desktop_gcloud_client(&[u8]) -> Result<DesktopClient, ConfigError>`: accepts full or minimal `{"installed": {"client_id": "<non-empty>"}}` (`<= 1 MiB`), rejects `"web"`-only / missing `"installed"` / empty `client_id` / oversized; explicit `auth_uri`/`token_uri` must satisfy the exact Google allowlist above; rejects simultaneous `OAUTH_CLIENT_JSON` and `OAUTH_CLIENT_PATH`.
- `src/callback.rs`: `CallbackServer` over `noko_oauth::LoopbackListener` (`max_request_bytes = 16_384`): validates exact path, non-duplicate query keys, exact `state`, XOR of `code` and `error`, Google `iss == "https://accounts.google.com"` when present, strict query-param allowlist, and strict printable ASCII `33..=126` (`0x21..=0x7E`, rejecting bytes `>= 128`!) `<= 8192` bytes BEFORE sending HTTP `200`; answers invalid/stray probes with HTTP `400` up to 32 rejections.
- `src/gcloud.rs`: dyn-compatible boxed-future `ProcessRunner` trait + `TokioProcessRunner` (argv-only, `env_clear()` + isolated env `CLOUDSDK_CONFIG=<profile-dir>/gcloud`, `CLOUDSDK_CORE_LOG_HTTP=false`, `CLOUDSDK_CORE_VERBOSITY=warning`, strips `GOOGLE_APPLICATION_CREDENTIALS` & `CLOUDSDK_AUTH_CREDENTIAL_FILE_OVERRIDE`; resolves canonical `NOKO_GOOGLE_GCLOUD_PATH` / legacy `GOOGLE_GATEWAY_GCLOUD_PATH` [must be absolute & executable] else `gcloud` on `EnvMap["PATH"]`; non-interactive `print-access-token`/`revoke`: 30s timeout, 8,192-byte stdout cap draining excess, Unix `Command::process_group(0)` + `rustix::process::kill_process_group` `SIGTERM` -> 2s -> `SIGKILL`, stdout never leaked in errors; interactive `login`: TTY/pipe routing to `stderr`).
- `src/bootstrap.rs` (or `src/bootstrap/{mod,steps}.rs`): exact 17-step `Bootstrap::prepare` + `BootstrapMiddleware<R: Runner>` implementing `noko_tool_kit::Runner`, propagating `cancel` and `stdin`, deferring obsolete-file cleanup until downstream exit `0`, enforcing step-13 revoke rules (single explicit `--credential`/`--profile`/`--oauth-profile`, exact `--confirm-credential <profile>` on `gmail`/`docs`/`sheets`/`drive`/`ocr`, zero `gcloud` spawn on invalid/missing/duplicate/mismatched flags, removing `provider.json` ONLY after `gcloud` exits `0`), writing revocation sentinel on `logout`/`revoke`, and emitting exit `4` + `AUTH_REQUIRED` JSON envelope on stderr (`"Authentication configuration failed"`).
- `src/http_auth.rs`: dyn-compatible boxed-future `TokenProvider`, buffered `AuthHttpTransport` trait, `AuthRequest`, `HttpxAuthTransport`, and `AuthMiddleware<T: AuthHttpTransport>` (zero direct `hyper` dependency):
  - `HttpxAuthTransport` wraps `noko_httpx::HttpxClient` (`RedirectPolicy::RefuseRedirects`) and buffers responses via `noko_httpx::read_body`: checks `cancel.is_cancelled()` before/after `execute` (mapping cancellation to `Err(HttpxError::Cancelled)`), and races `noko_httpx::read_body` against `cancel.cancelled()` via `tokio::select!` (returning `Err(HttpxError::Cancelled)` promptly on post-header stalled-body cancellation).
  - `AuthMiddleware<T>` injects `Authorization: Bearer <token>`, treats `HttpxError::Cancelled` as terminal `AuthError::Cancelled` (0 transport retries, 0 reactive `401` refreshes), obeys `WriteRetryDecision` (`bytes_written == true` -> `UnknownOutcome` with 0 retries; pre-dispatch retries only when `safe_method == true`), NEVER follows or retries `3xx` responses, and performs at most one reactive `401` force-refresh + replay iff (1) credential source is refreshable (never static explicit env token), (2) `replayable_body == true`, and (3) `allow_auth_replay == true`; a second `401` fails immediately with `AuthError::AuthRequired`.
- `tests/`: `storage_security.rs`, `client_callback.rs`, `bootstrap_gcloud.rs`, `http_auth.rs`, `google_auth_proptest.rs`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - **Staging-parent vs final-credential ACL split**: Call `acl_probe.staging_parent_acl_safe` ONLY on immediate staging parents during missing-directory creation; call strictly truthful `acl_probe.has_extended_acl` on final credential directories, existing credential files, newly created temp files (after `fchmod(0o600)` and BEFORE writing secret bytes), and refresh lock files. On ANY `Err(_)` (including `EOPNOTSUPP`), fail closed BEFORE `mkdirat`, secret I/O, or lock initialization.
  - **Never reopen parent path during `write` or refresh-lock**: All checks, temp creation, `fchmod`, `renameat`/`renameat_with(NOREPLACE)`, and `fsync` run against the SAME `dir_fd`, with live `(dev, ino)` identity re-verification before publication.
  - **No fixed `st_nlink == 2` check on staged directories**: Linux Btrfs reports `st_nlink == 1` for fresh directories; accept `nlink == 1` in both ordinary and `umask 0477` stage-open branches.
  - **No `LockFile::open` and never unlink canonical `<token_leaf>.lock`**: Converge contenders onto one persistent `0600` inode via hidden temp + `fchmod(0o600)` + `renameat_with(NOREPLACE)` + `LockFile::from_file`.
  - **Cancellation across dispatch AND body buffering**: `HttpxClient::execute` wraps pre/in-flight cancellation in `HttpxError::Transport`, and `noko_httpx::read_body` has no `CancellationToken`. Map cancellation in both phases to `HttpxError::Cancelled` -> terminal `AuthError::Cancelled` (0 retries, 0 refreshes).
  - **Strict ASCII `33..=126` in `CallbackServer`**: Reject bytes `>= 128` as well as `< 33` and `127` BEFORE sending HTTP `200`.
  - **Guarded revoke zero-spawn rule**: Missing, duplicate, or mismatched `--confirm-credential` MUST fail before spawning `gcloud`.
- **Unit, integration, & security-regression test cases (`input -> expected`)**:
  - **Product scopes (`GoogleOAuthScope.lean`)**: `reader_scopes_no_write` across `gmail`, `docs`, `sheets`, `drive`, `calendar`, `analytics`, `youtube`; `non_marketing_rejects_sub`; `marketing_readonly_subs_reject_non_reader`; `admob_rejects_deleter_admin`; `gcloud` appends `cloud-platform` when absent; external-source conflict & profile-shadows-product; `invalid_grant` + `invalid_rapt` -> non-retried `AuthRequired`.
  - **Mandatory storage & refresh-lock security regressions**:
    1. Directory replacement between validation and publication -> `DirectoryIdentityChanged`, zero write to replacement directory.
    2. Replacing clean existing `0400` regular credential in `0700` dir -> succeeds and publishes `0600`.
    3. Existing `0644` credential -> rejected (`PermissiveMode`), prior contents untouched.
    4. `1_048_576` bytes -> write + read round-trip succeeds; `1_048_577` bytes write -> rejected (`TooLarge`) before disk mutation, prior credential intact.
    5. Isolated non-root child process running with inherited `umask 0477`:
       - (a) initially missing profile directory path beneath a trusted `uid == euid && mode & 0o022 == 0` parent -> creates usable `0700`, publishes readable `0600`, read-back matches bytes (live on macOS — including under deny-delete-only `$HOME` fixture — and Linux).
       - (b) existing `0700` profile directory path -> publishes readable `0600`, read-back matches bytes.
       - Simulated pre-publication `fchmod` failure -> temp unlinked, prior credential intact.
    6. Controlled replacement substituting an existing same-owner `0500` directory with contents (at missing target name and/or via pre-open hook on `tmp_dir`) -> refused (`DirectoryIdentityChanged`), replacement retains exact mode `0500` and original contents with zero credential published.
    7. Foreign-owned sticky `01777` staging parent -> rejected fail-closed before any filesystem mutation (0 `mkdirat` calls / 0 entries created).
    8. Staging-parent ACL regressions:
       - (e1) granting/inheritable/other-right ACL on staging parent (live `chmod +a` on macOS / `setfacl` where available, plus mock `AclProbe` returning `Ok(false)`) -> refused before `mkdirat`.
       - (e2) deterministic injected `EOPNOTSUPP` (`FsafeError::Io { op: "fgetxattr", source: EOPNOTSUPP }`) / ACL-unverifiable probe error -> refused before `mkdirat`, before credential reads/writes, and before refresh-lock initialization.
       - (e3) clean trusted parent -> accepted.
       - (e4) live macOS deny-delete-only `$HOME` fixture (`chmod +a "everyone deny delete"`) -> ACCEPTED as a staging parent under Option 3A (including missing XDG creation under `umask 0477`), while the SAME deny-delete ACL on a final credential directory or credential file IS REFUSED before any read or mutation.
    9. Existing-credential & temp-file ACL regressions: existing `0700` profile directory with extended ACL, existing `0600`/`0400` credential file with extended ACL, and deterministic `AclProbe` errors (explicitly including injected `EOPNOTSUPP`) on final directory, existing file, and newly created temp file -> refused before reading or writing secret bytes (temp unlinked, prior credential intact).
    10. Valid staged-directory metadata with `nlink == 1` (Linux Btrfs) -> accepted in both ordinary and `0477` stage-open validation paths.
    11. Descriptor-pinned refresh-lock regressions:
       - Two sequential non-root child processes under inherited `umask 0477` acquire the same persistent `0600` `<token_leaf>.lock` inode (matching `(dev, ino)`).
       - Concurrent contenders racing lock creation converge onto one canonical `0600` inode with a single refresh call.
       - Ancestor substitution -> `DirectoryIdentityChanged`, zero lock or credential mutation in replacement directory.
       - Injected `EOPNOTSUPP` / ACL-unverifiable probe error -> refuses lock initialization before creating or opening `<token_leaf>.lock`.
    12. Controlled post-`fstat` growth fixture (`fstat.size = 1_048_576`, stream yields `1_048_577+` bytes) -> returns `TooLarge`, zero payload returned, reader stops after consuming at most `1_048_577` bytes.
    13. Disallowed symlink at ancestor or leaf -> rejected (`Symlink`); ordinary `0755` ancestors -> accepted untouched.
  - **Client & callback**: foreign `auth_uri`/`token_uri` rejected in both full and minimal desktop inputs; both `"installed"` and `"web"` or `null` rejected; minimal `{"installed":{"client_id":"abc"}}` accepted for `gcloud` login; non-ASCII byte `0x80` in callback rejected with HTTP `400` before `200`; 32 stray probes answered `400`, 33rd fails closed.
  - **Bootstrap & revoke**: all 17 steps exercised with mock `ProcessRunner` and mock `Runner`; invalid/missing/duplicate/mismatched revoke -> 0 `gcloud` calls; exit-0 revoke deletes `provider.json` and writes sentinel; non-zero downstream preserves obsolete files; explicit external credential untouched by `logout`.
  - **`http_auth`**: deterministic mock `AuthHttpTransport` tests (`bytes_written == true` -> `UnknownOutcome` with 0 retries; pre-dispatch `safe_method == true` retries, `safe_method == false` stops; `401` -> `200` eligible refresh + replay [1 refresh]; `401` -> `401` fails with `AuthRequired`; static explicit token / `replayable_body == false` / `allow_auth_replay == false` on `401` -> 0 refresh/replay); end-to-end `wiremock` tests through `HttpxAuthTransport` (bearer header injection, `302` non-follow/non-retry under `RefuseRedirects`, live `401` -> `200` replay); AND post-header stalled-body cancellation regression (server returns `200` headers with nonzero `Content-Length` and stalls before EOF; caller cancels once headers arrive -> returns `Err(AuthError::Cancelled)` promptly before test watchdog with 1 request, 0 retries, 0 refreshes).
- **Required `proptest` suites (generated-input invariants)**:
  - `select_token_source(explicit, stored, legacy, revoked)` matches `GoogleTokenSource.lean` theorems (`explicit_precedence`, `stored_precedence`, `revoked_excluded`) and `refresh_due(now, expires_at, 60)` holds iff `expires_at <= now + 60`.
  - `ProfileName::parse` accepts iff length `1..=128` and all bytes ASCII `[A-Za-z0-9_-]` (never `.` or `..`).
  - `ValidatedRedirectUri` rejects all URIs `> 2048` bytes or containing `%`, userinfo, query, fragment, port `0`, or non-`33..=126` path chars.
  - `WriteRetry` matrix over generated `(stage, bytes_written, safe_method)` never returns `Retry` when `bytes_written == true` or `safe_method == false` or `stage == Response`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-google-auth --lib --locked` -> library compiles cleanly without dev-dep unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-google-auth -- --check` -> formatting clean for owned crate.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-google-auth --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-google-auth --locked` -> all unit, storage-security, umask-child, ACL/`EOPNOTSUPP`, refresh-lock, bootstrap, `wiremock`, stalled-body cancel, and `proptest` suites pass.

### Completion Criteria

- [x] All modules (`error`, `product`, `env`, `storage`, `client_config`, `callback`, `gcloud`, `bootstrap`, `http_auth`) implemented under `crates/sdk/noko-google-auth/src/`.
- [x] Every `.rs` file is strictly `< 1000` lines; zero `unsafe`; zero `std::env::*` in `src/`; D12 clean.
- [x] All 13 storage & refresh-lock security regressions (including missing/existing profile under isolated `umask 0477`, `0500` replacement, foreign sticky `01777`, staging-parent vs credential/lock ACL split, live macOS deny-delete `$HOME` staging acceptance vs final-dir/file refusal, injected `EOPNOTSUPP` refusal before `mkdirat`/secret I/O/lock init, `nlink == 1` Btrfs, persistent `0600` lock convergence & ancestor swap, `0400`/`0644`, `1_048_576`/`1_048_577`, pre-publication `fchmod` failure, post-`fstat` growth stopping at `1_048_577`), 17-step bootstrap, `WriteRetry` + 401 refresh + stalled-body cancel, and `proptest` suites pass under locked `nextest`.
- [x] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-28
- **Status**: Planned (initial Wave 4 child plan authored for `IMPL-01`).
- **Notes**: Ready for execution after `p1-01-workspace-sdk-scaffold`, `p1-03-noko-tool-kit`, and `p1-04-noko-oauth`.

### Session: 2026-11-29
- **Status**: Normalized for `IMPL-01B` Wave 2 (depends on `p1-04a-noko-fsafe-acl` and `p1-04-noko-oauth`).
- **Notes**: Wired Option A (`has_extended_acl`) and Option 3A (`staging_parent_acl_safe`), fail-closed Linux `EOPNOTSUPP` refusal before `mkdirat`/secret I/O/lock init, staged `umask 0477` missing-directory creation, `nlink == 1` Btrfs compatibility, descriptor-pinned `<token_leaf>.lock` via `LockFile::from_file`, and post-header stalled-body cancellation in `HttpxAuthTransport`.

### Session: 2026-11-29 — implementation in progress
- **Status**: In Progress. Implemented initial product, environment, storage, client, callback, process, bootstrap, and HTTP authentication modules with focused tests, including descriptor-pinned refresh and ACL regressions.
- **Remaining**: Complete and verify the exact 17-step bootstrap and option matrix, resolve service-account HTTP token provider support and legacy path integration, and audit all required security and property cases. Linux-specific syscall paths require a Linux runner for live coverage. Completion criteria remain unchecked pending the full implementation and final verification.
- **Evidence**: Focused moving-tree logs are in `tmp/impl-01b-p1-sdk-oauth-googleauth/p1-05-noko-google-auth/`; final scoped checks are recorded separately.
- **Scoped verification**: Final source check, format, and all-target clippy each exited 0; locked nextest passed 69 tests with no failures or skips. Complete logs are `final-check-03.log`, `final-fmt-03.log`, `final-clippy-03.log`, and `final-nextest-03.log` in the evidence directory above.
- **Outstanding**: The complete bootstrap decision matrix and marketing sub-product default profile selection remain unverified or incomplete. Service-account HTTP token acquisition is unsupported. Live Linux syscall tests and live granting/inheritable/other-right staging ACL cases have not been run; post-metadata growth and the bounded-consumption limit are covered separately.

### Session: 2026-11-29 — continuation
- Added marketing sub-product default-profile selection, explicit-profile precedence, service-account bootstrap pass-through, isolated native logout, and a success-only native-login sentinel. Added bootstrap flow tests for guarded revoke, cleanup, token injection, and legacy binding handling.
- Added live macOS granting, inheritable, and other-right staging ACL refusal tests and a combined post-`fstat` growth and bounded-consumption regression. The earlier notes about those missing tests and service-account token exchange are superseded: the accepted bootstrap contract specifies explicit credential pass-through.
- Final scoped check, format, and all-target clippy exited 0; locked nextest passed 79 tests with no failures or skips. Logs: `final-check-04.log`, `final-fmt-04.log`, `final-clippy-04.log`, and `final-nextest-04.log` in the evidence directory above.
- **Remaining**: The complete 17-step option and profile matrix has not been established, and live Linux-specific syscalls require a Linux runner. Completion criteria remain unchecked pending verification of the complete assigned contract.

### Session: 2026-11-29 — bootstrap and transport verification
- Added targeted checks for the ordered bootstrap branches, corrected callback validation ordering and explicit-profile context, and added generated retry/redirect and wiremock replay/cancellation tests. These supersede the earlier bootstrap verification gap; the tests cover the required decision branches, not every possible option combination.
- Final scoped check, format, clippy and locked nextest exited 0; nextest passed 91 tests with no failures or skips. Evidence: `final-check-06.log`, `final-fmt-06.log`, `final-clippy-06.log`, `final-nextest-06.log` in the plan evidence directory.
- Live Linux-specific syscalls require a Linux runner, as recorded in the accepted design tradeoff. Formal reviews and workspace integration remain downstream.

### Session: 2026-11-29 — test-integrity revisions
- Added deterministic concurrent lock publication, complete product scope assertions, middleware failure/forwarding and custom-client tests, and a live invalid-then-valid callback regression for `IMPL01B-GAUTH-LOCK-RACE-TEST-01`, `IMPL01B-GAUTH-SCOPE-MATRIX-TEST-01`, `IMPL01B-GAUTH-BOOTSTRAP-MIDDLEWARE-TEST-01`, and `IMPL01B-GAUTH-CALLBACK-200-TEST-01`.
- Final scoped check, format, clippy and locked nextest exited 0; nextest passed 99 tests with no failures or skips. Complete logs: `review-final-check-01.log`, `review-final-fmt-01.log`, `review-final-clippy-03.log`, `review-final-nextest-01.log` under the plan evidence directory. Independent review remains pending.
