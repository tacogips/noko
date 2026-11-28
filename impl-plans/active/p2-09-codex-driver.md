# IMPL-02 Wave 3: Codex App-Server Driver, Isolated Home, Pinned-FD ACLs, and Guarded Auth Write-Back

**Plan ID**: `p2-09-codex-driver`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p2-aiagents-codex-antigravity.md`
**Depends On**: `p2-01-workspace-core-contracts`, `p2-02-routing-policy`, `p2-03-proc-lineexchange`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1 item 3, 5.3, 6, 7.2, 8.1 item 3, 8.2 item 2); `formal/NokoSpec/Agents/CodexIsolatedResume.lean`

---

## 1. Intent, Context, and Ownership

Implement the complete Codex app-server driver (`src/driver/codex/`) inside `crates/ai-agents/noko-ai-agents`: total flag translation (`translate.rs`), isolated private `CODEX_HOME` provisioning with staging-time `staged_user_home_identity` and pinned-FD `AclProbe` (`home.rs`), fail-closed coordinated auth write-back with destination-bound `.noko-auth.lock` (`homeauth.rs`), long-lived `codex app-server` transport with direct `32 MiB` `noko_acp::StreamTransport` stdout framing (`appserver.rs`), concurrent approval handling (`approvals.rs`), and session/crash-recovery lifecycle (`session.rs`). Runs in parallel with `p2-06`, `p2-07`, and `p2-08` in Wave 3 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/driver/codex`, `crates/ai-agents/noko-ai-agents/tests/codex_driver.rs`, `impl-plans/active/p2-09-codex-driver.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT implement any legacy `codex exec` fallback path.
- Do NOT symlink `auth.json` into `private_home`; do NOT derive the coordination lock from `XDG_STATE_HOME` (`codex-auth-<sha256>.lock` is superseded by `<pinned_user_home_fd>/.noko-auth.lock`).
- Do NOT link `auth.json`, `.noko-auth.lock`, `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, or any SQLite state files (`state_*.sqlite`, `thread_history_*.sqlite`, `sqlite/`) into `private_home`.
- Do NOT place a `16 MiB` framer ahead of `codex app-server` stdout (attach stdout/stdin directly to `noko_acp::StreamTransport::new(..., 32 * 1024 * 1024)`).
- Do NOT edit `crates/foundation/noko-fsafe/*`, `crates/foundation/noko-flock/*`, `crates/sdk/noko-acp/*`, `formal/NokoSpec/*`, or sibling Wave 3 modules.
- Do NOT require `NOKO_TEST_LIVE_CODEX=1` for CI/plan completion; keep all tests in `tests/codex_driver.rs` 100% deterministic and offline.
- Do NOT use `unsafe` or `std::env::*` under `src/`; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Pinned-FD `openat`/`fstat`/`fchmod`/`renameat_with(RenameFlags::NOREPLACE)`/`fsync` + `AclProbe` + `LockFile::from_file`: `crates/sdk/noko-google-auth/src/storage/unix.rs:1-120` and `crates/sdk/noko-google-auth/src/storage/mod.rs:41-92`.
- `noko_acp::StreamTransport::new(reader, writer, 32 * 1024 * 1024)` + `noko_acp::Conn::new(..., Dialect::codex_app_server(), ...)`: `crates/sdk/noko-acp/src/{transport,conn}.rs`.
- Process-group spawn & teardown: `crates/ai-agents/noko-ai-agents/src/driver/proc/` (`spawn_piped_group`, `terminate_process_group`, `BoundedLineFramer`, `StderrTail`).
- Formal proofs: `formal/NokoSpec/Agents/CodexIsolatedResume.lean:1-213`.

---

## 3. Deliverables and Pinned Contracts

Split cleanly across `src/driver/codex/{mod,translate,home,homeauth,appserver,approvals,session}.rs` (each `< 1000` lines):

### 3.1 `translate.rs` — Total Argument Translation

- `pub struct Translation { pub launch_args: Vec<String>, pub thread: ThreadStartParams, pub turn: TurnDefaults, pub private_home: bool, pub ephemeral: bool }`.
- `pub fn translate(argv: &[String], has_resume_id: bool, permissions: PermissionMode, env: &EnvMap) -> Result<Translation, CodexError>`:
  - Translates provider/MCP overrides, `-c`/`--config` (extracting `model_reasoning_effort` into `turn.effort`), `--enable`/`--disable`/`--strict-config`, `-s`/`--sandbox`, `-a`/`--ask-for-approval` (`on-failure` -> `-32602`), `--full-auto`, `--dangerously-bypass-approvals-and-sandbox`, `-p`/`--profile`, `-i`/`--image`, `-m`/`--model`, `-C`/`--cd`, `--output-schema <file>` (read & validate JSON).
  - `--ignore-user-config` or `--ignore-rules` sets `private_home = true`.
  - `--ephemeral` sets `ephemeral = true`; combined with `has_resume_id == true` -> `-32602` (`ephemeral_resume_rejected`).
  - Explicit no-ops: `--skip-git-repo-check`, `--json`, `--color`.
  - Every other flag or positional -> `-32602` naming ONLY the flag (never its value).
  - When no approval flag/config was supplied and `permissions != PermissionMode::Ask`, defaults `approvalPolicy = "never"`.

### 3.2 `home.rs` — Isolated `CODEX_HOME`, Pinned-FD ACLs, & Staging-Time Identity Binding

- `pub enum AuthMode { Required, Optional }`.
- `pub struct AuthBaseline { pub user_home_path: PathBuf, pub staged_user_home_identity: (u64, u64), pub baseline_digest: [u8; 32] }`.
- `pub struct IsolatedHome { pub private_dir: PathBuf, pub linked_entries: Vec<String>, pub baseline: Option<AuthBaseline>, pub coordination: AuthCoordinationPolicy, ... }`.
- `pub fn provision(env: &EnvMap, mode: AuthMode, ephemeral: bool, coordination: AuthCoordinationPolicy, acl_probe: Arc<dyn AclProbe>) -> Result<IsolatedHome, CodexError>`:
  - Resolves `user_home` from `env["CODEX_HOME"]` else `<env["HOME"]>/.codex`.
  - Enforces explicit pinned-FD `AclProbe`: `staging_parent_acl_safe(&parent_fd) == Ok(true)` + `uid == euid && mode & 0o022 == 0` BEFORE any `mkdirat`; `has_extended_acl(&fd) == Ok(false)` on `private_home_fd`, `user_home_fd`, `shared_auth_fd`, and temp `auth.json` FD BEFORE writing secret bytes (treating `Ok(true)` or ANY `Err(_)` including `EOPNOTSUPP` as fail-closed refusal).
  - Creates `0700` `noko-codex-home-*` inside a pinned private container.
  - When `user_home/auth.json` exists: pins `user_home_fd`, **records `staged_user_home_identity = (st_dev, st_ino)` from `fstat(&user_home_fd)`**, validates `shared_auth_fd` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, regular, `uid == euid`, `mode & 0o077 == 0`, `<= 1 MiB`, `has_extended_acl == Ok(false)`), copies atomically (`O_CREAT | O_EXCL` -> `fchmod(0600)` -> `has_extended_acl == Ok(false)` -> write -> `fsync` -> `renameat` -> `fsync`) to `<private_home>/auth.json`, computes SHA-256 `b` via `ring::digest::SHA256`, and retains ONLY `AuthBaseline` (zero plaintext retained).
  - `AuthRequired` with missing `user_home/auth.json` -> `CodexError::AuthFileNotFound` (`-32602`).
  - Links: non-ephemeral links ONLY `sessions` (creating `0700` under `user_home` after staging-parent check if absent) plus existing `session_index.jsonl` and `thread-writer-locks`; `--ephemeral` omits all thread links; strictly excludes `auth.json`, `.noko-auth.lock`, `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, and all SQLite files.

### 3.3 `homeauth.rs` — Fail-Closed Coordinated Auth Write-Back & Cleanup

- Injectable fault hooks (`HomeAuthHooks`) for deterministic testing of `FailedBeforePublish`, `PublishedUnconfirmed` (post-rename `fsync` fail), retry durability `fsync` fail/ok, lock timeout, and ACL probe errors.
- `pub async fn close_home(home: &mut IsolatedHome, acl_probe: &dyn AclProbe, hooks: &dyn HomeAuthHooks, clock: &dyn Clock) -> Result<(), CodexError>`:
  1. Validates `private_home_fd` (`uid == euid`, `mode & 0o077 == 0`, `has_extended_acl == Ok(false)`, else `HomeKept(UntrustedSource)`).
  2. Inspects `<private_home>/auth.json`: absent/`ENOENT` or `baseline.is_none()` -> no write, proceed to teardown. Otherwise opens via `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, verifies regular, `uid == euid`, `mode & 0o077 == 0`, `nlink == 1`, `<= 1 MiB`, `has_extended_acl == Ok(false)`, valid non-empty JSON object (any violation -> `HomeKept(UntrustedSource)`).
  3. Computes SHA-256 `r`: if `r == b` -> `noWriteRemove` (leaving shared auth untouched even if externally refreshed to `E != b`).
  4. If `r != b`:
     - Checks `home.coordination`: `SharedWriterUnverified` -> **fail closed immediately** with `HomeKept(CoordinationUnavailable)` (ZERO lock created, ZERO `user_home` mutation).
     - Re-pins `user_home_fd` (`O_DIRECTORY | O_NOFOLLOW`), validates `uid == euid`, `mode & 0o077 == 0`, `has_extended_acl == Ok(false)`, AND **compares `fstat(&user_home_fd)`'s `(dev, ino)` against `baseline.staged_user_home_identity` BEFORE opening or creating `.noko-auth.lock`**: on mismatch -> **fail closed immediately** with `HomeKept(WriteFailed)` (ZERO lock file created in replacement dir, both original and replacement untouched, `private_home` retained — whether replacement holds `b` or `r`!).
     - Acquires exclusive `flock` (5s timeout via `noko_flock::LockFile::from_file`) on `<pinned_user_home_fd>/.noko-auth.lock` (created/converged via hidden `.noko-lock-<uuid>.tmp` + `fchmod(0600)` + `fstat` + `has_extended_acl == Ok(false)` + live path identity recheck against `staged_user_home_identity` + `renameat_with(NOREPLACE)` + `fsync`, never unlinked; under `VerifiedVendorLock`, acquires both `.noko-auth.lock` and `lock_rel_path` in lexicographical order). Any lock error -> `HomeKept(LockFailed)`.
     - Under lock, opens & validates live `user_home/auth.json` (`O_NOFOLLOW`, regular, owner, private, `<= 1 MiB`, `has_extended_acl == Ok(false)`) and computes `live_digest`:
       - `live_digest == b`: temp `0600` -> `fchmod(0600)` -> `has_extended_acl == Ok(false)` -> write -> `fsync(temp)` -> live path matches `staged_user_home_identity` -> `renameat` -> `fsync(user_home_fd)`. Distinguishes `FailedBeforePublish` -> `HomeKept(WriteFailed)`, `PublishedUnconfirmed` -> `HomeKept(DurabilityUnconfirmed)`, `Durable` -> remove home.
       - `live_digest == r`: re-verify live path matches `staged_user_home_identity` (`HomeKept(WriteFailed)` on mismatch), then `fsync(live_fd)` + `fsync(user_home_fd)`: `Ok` -> `confirmAndRemove`; `Failed` -> `HomeKept(DurabilityUnconfirmed)`.
       - Otherwise (`live_digest != b && live_digest != r`): refuse overwrite, return `HomeKept(DestinationConflict)`.
  5. Teardown unlinks every symlink in `home.linked_entries` individually (`unlinkat` without following) BEFORE removing `private_home`. Cleanup is idempotent and retryable.

### 3.4 `appserver.rs`, `approvals.rs`, `session.rs`, & `mod.rs`

- **`appserver.rs`**:
  - Spawns one long-lived `codex app-server` via `driver::proc::spawn_piped_group`; wraps `noko_acp::StreamTransport::new(stdout, stdin, 32 * 1024 * 1024)` (NO `16 MiB` framer ahead of Codex decoding!) inside a thin `CodexIngressFilterTransport` implementing `noko_acp::transport::Transport` passed to `noko_acp::Conn::new(..., Dialect::codex_app_server(), ...)`:
    - `CodexIngressFilterTransport::read_line()` loops over `inner.read_line().await`:
      - On `Err(err)` with `err.kind() == std::io::ErrorKind::InvalidData` (`FrameTooLarge`): sets `overflow: Arc<AtomicBool>` (`Release`) and returns `Err(err)` so `appserver.rs` immediately terminates the child process group and maps the turn/transport failure cleanly to `-32012` (instead of letting `Conn` collapse it to generic `-32603`).
      - On `Ok(Some(line))`: inspects `noko_acp::wire::parse_message(Dialect::codex_app_server(), &line)`; if `WireMessage::ReplyError { .. } | WireMessage::DropUnaddressedError`, logs ONLY a redacted prefix and continues the loop (dropping non-JSON-RPC banner/log lines unanswered so `noko_acp::Conn::read_loop` NEVER writes `-32700`/`-32600` `ReplyError` frames back to `codex app-server` stdin); otherwise returns `Ok(Some(line))`.
    - `write_line` and `close` delegate directly to `inner`.
  - Drains `ChildStderr` with independent `16 MiB` `BoundedLineFramer` + `2 KiB` `StderrTail`.
  - Handshake `initialize { clientInfo }` -> `initialized` (verifying `codexHome` matches `private_home` when isolated) -> `thread/start` (`-32601` -> `-32012`) or `thread/resume { threadId, excludeTurns: true }`.
  - Exports `pub async fn read_rate_limits(...)` helper for `p2-10`'s `utilities::usage` (`account/rateLimits/read` over stdio).
  - Inline `Mapper::observe` in wire arrival order (`64 KiB` command output delta cap; reasoning snapshot suppressed if deltas seen).
- **`approvals.rs`**:
  - Concurrent server-request dispatch cancelled cleanly on `serverRequest/resolved`: `item/commandExecution/requestApproval` (`denied` before `abort`), `item/fileChange/requestApproval`, `item/permissions/requestApproval` (`strictAutoReview: true` on refusal), `mcpServer/elicitation/request` (only `mode == "form" && _meta.codex_approval_kind == "mcp_tool_call"` prompts; others declined), legacy `execCommandApproval`/`applyPatchApproval`, `item/tool/requestUserInput` (`{answers:{}}`), `item/tool/call` (`{success:false, contentItems:[]}`), unknown (`-32601`). Cancelled / unknown option / error / `PermissionMode::None` NEVER accepts (`approval_cancel_never_accepts`).
- **`session.rs` & `mod.rs`**:
  - `pub struct CodexDriver`: implements `Executor`.
  - `CodexSession`: `prompt` (`turn/start` with system prompt + `\n\n` + images + optional `outputSchema`), `interrupt` (`turn/interrupt`), mid-turn crash -> `-32012` (next `prompt()` respawns + `thread/resume` unless `--ephemeral`, which transitions permanently to `Dead`), `close()` terminates child group and runs `close_home` surfacing `CodexError::HomeKept` unwrapped!

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Recording destination `(dev, ino)` at close instead of staging lets a replaced directory `B` receive `r` or delete `private_home`! ALWAYS bind `staged_user_home_identity` at staging and compare BEFORE opening/creating `.noko-auth.lock`.
  - Treating `AclProbe` `Err(EOPNOTSUPP)` as `Ok(false)` violates fail-closed ACL enforcement; ANY `Err(_)` must refuse before secret I/O.
  - Using `std::fs::remove_dir_all` before unlinking `sessions` symlink or following symlinks risks deleting user session data; unlink each symlink individually first (`symlinks_unlinked_before_destroy`).
  - Putting a `16 MiB` framer in front of `codex app-server` stdout rejects valid `20 MiB` JSON-RPC frames; attach directly via `CodexIngressFilterTransport` wrapping `noko_acp::StreamTransport::new(..., 32 MiB)`.
  - Passing raw `StreamTransport` directly to `noko_acp::Conn::new(..., Dialect::codex_app_server(), ...)` causes `Conn::read_loop` (`crates/sdk/noko-acp/src/conn.rs:273`) to write `-32700`/`-32600` `ReplyError` frames to child stdin on non-JSON-RPC lines and collapses `FrameTooLarge` into generic `-32603`; `CodexIngressFilterTransport` MUST filter non-JSON-RPC lines and flag `FrameTooLarge` before `Conn` sees them.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/codex_driver.rs`)**:
  - `translate` unit + `proptest` -> total flag coverage (`CodexIsolatedResume.lean`), unknown flag/positional -> `-32602` omitting value, `--ephemeral` + resume -> `-32602`, `--ignore-user-config`/`--ignore-rules` -> `private_home = true`, default `approvalPolicy = "never"`.
  - **All 10 `homeauth` regression cases + ACL + cross-`XDG_STATE_HOME`**:
    1. Unchanged `r == b` (with live `b` and externally refreshed `E != b`) -> `noWriteRemove`, `E` untouched.
    2. Absent staged `auth.json` / `AuthOptional` -> `noWriteRemove`.
    3. Valid `0600` in-place rewrite AND atomic rename under `NokoExclusive` -> durable write-back, home removed.
    4. Untrusted symlink / non-private / invalid JSON / oversize source AND `AclProbe` `Ok(true)` / `Err(EOPNOTSUPP)` at every boundary (staging parent, `private_home_fd`, staged `auth.json`, `user_home_fd`, `.noko-auth.lock`, live `auth.json`, publication temp FD) -> refused before secret I/O, `HomeKept` preserved; stock macOS deny-delete-only staging parent accepted via `staging_parent_acl_safe`.
    5. External destination modification -> `HomeKept(DestinationConflict)` for both in-place and rename writes.
    6. Simultaneous two-process `NokoExclusive` close with **distinct `XDG_STATE_HOME` values** converging on `<user_home>/.noko-auth.lock` -> Close 1 publishes `R1` durably, Close 2 returns `HomeKept(DestinationConflict)` preserving `R1`.
    7. `PublishedUnconfirmed` (post-rename `fsync` fail) -> keeps home (`DurabilityUnconfirmed`), retry with failing `fsync` keeps home, retry with succeeding `fsync` removes home (`confirmAndRemove`), competing `R2 != R1` returns `DestinationConflict`.
    8. `FailedBeforePublish` -> keeps home (`WriteFailed`), baseline `b` preserved for subsequent close.
    9. `SharedWriterUnverified` -> `HomeKept(CoordinationUnavailable)` with zero lock created in `user_home`; `VerifiedVendorLock` serializes external writer before/after cleanly.
    10. **Replaced destination directory (`staged_user_home_identity` mismatch)** moving `A` aside and placing valid `B` with digest `b` OR digest `r` -> fails closed with `HomeKept(WriteFailed)`, zero `.noko-auth.lock` created in `B`, `A` and `B` untouched, `private_home` retained; unchanged `A` control succeeds for both `b` and `r`.
  - **`32 MiB` Codex stdout framing & non-JSON-RPC ingress regressions**: valid newline-terminated `20 MiB` notification delivered cleanly; `> 32 MiB` unterminated stdout line sets `CodexIngressFilterTransport` overflow flag, fails closed (`-32012`), and cleans up the process group; non-JSON-RPC stdout banner/log lines emitted by a mock `codex app-server` are dropped unanswered with **zero** JSON-RPC error frames written to child stdin while subsequent JSON-RPC responses complete normally; `stderr` capped at `16 MiB` with `2 KiB` tail.
  - Approvals (all request methods, `serverRequest/resolved` cancel, cancel/unknown/`PermissionMode::None` never accept) + crash recovery (non-ephemeral respawns & resumes; `--ephemeral` crash permanently dead; unwrapped `HomeKept` on `close()`).

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/driver/codex/*.rs crates/ai-agents/noko-ai-agents/tests/codex_driver.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test codex_driver --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test codex_driver --locked`

### Completion Criteria

- [ ] `src/driver/codex/` implements all 6 submodules with zero `unsafe`, zero `std::env`, and every `.rs` file `< 1000` lines.
- [ ] All 10 `homeauth` cases, ACL/EOPNOTSUPP boundary checks, `32 MiB` framing tests, approval tests, crash recovery tests, and `proptest` suites in `tests/codex_driver.rs` pass deterministically under `--locked` with unset `NOKO_TEST_LIVE_CODEX`.
- [ ] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 3 parallel child plan authored for `IMPL-02`).
- **Notes**: Disjoint from Wave 3 siblings `p2-06`, `p2-07`, `p2-08`.

### Session: 2026-11-29 (partial implementation)
- **Status**: In Progress. Added preliminary ingress filtering, argument translation, pinned-descriptor validation helpers, and focused tests.
- **Remaining**: Complete isolated home provisioning and guarded auth write-back, app-server lifecycle, approvals, crash recovery, full translation coverage, and the required regression matrix. All completion criteria remain open.
- **Evidence**: Per-edit intentions and verification logs are under `tmp/impl-02-p2-aiagents/p2-09-codex-driver/`.

### Session: 2026-11-29 (continuation 1)
- **Status**: In Progress. Added bounded ACL-checked credential candidate validation, zeroized bytes, SHA-256 digest classification, and focused tests.
- **Remaining**: Isolated home provisioning, coordinated publication and cleanup, approvals, app-server/session lifecycle, crash recovery, and the full required regression matrix. Completion criteria remain open.

### Session: 2026-11-29 (continuation 2)
- **Status**: In Progress. Added preliminary fail-closed approval response mapping and focused tests.
- **Remaining**: Concurrent approval dispatch and elicitation, secure home provisioning and guarded write-back, app-server/session lifecycle, crash recovery, and the required full regression matrix. Completion criteria remain open.

### Session: 2026-11-29 (translation revision)
- **Status**: In Progress. Reject inline values on no-value switches without exposing those values; added a regression covering bare and invalid inline forms.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 8 tests with `NOKO_TEST_LIVE_CODEX` unset. Complete logs are under `tmp/impl-02-p2-aiagents/p2-09-codex-driver/translation-revision-*-20261129.log`.
- **Remaining**: Secure home provisioning and guarded write-back, app-server and session lifecycle, concurrent approvals, crash recovery, remaining translation behavior, and the full required regression matrix. All completion criteria remain open.
