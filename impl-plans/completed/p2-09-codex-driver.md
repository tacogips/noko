# IMPL-02-CONT-v2 Wave 1: Codex App-Server Driver, Isolated Home, Guarded Auth Write-Back, and Stdio Rate-Limits Helper

**Plan ID**: `p2-09-codex-driver`
**Status**: Completed
**Parent Umbrella**: `impl-plans/active/p2-aiagents-codex-antigravity.md`
**Depends On**: `[]` (`p2-01-workspace-core-contracts`, `p2-02-routing-policy`, and `p2-03-proc-lineexchange` are already landed in HEAD)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1 item 3, 5.3, 6, 7.2, 8.1 item 3, 8.2 item 2); `formal/NokoSpec/Agents/CodexIsolatedResume.lean`

---

## 1. Intent, Context, and Ownership

Complete the Codex app-server driver (`crates/ai-agents/noko-ai-agents/src/driver/codex/`) and its deterministic offline test suite. Current HEAD already contains preliminary `CodexIngressFilterTransport` (`appserver.rs`), `translate` (`translate.rs`), descriptor validators (`home.rs`), `read_candidate`/`decide_digest` (`homeauth.rs`), `approval_response` (`approvals.rs`), and 8 focused tests in `tests/codex_driver.rs` (275 lines). This plan completes all remaining modules and contracts:

1. **Isolated `CODEX_HOME` provisioning (`home.rs`)**: Full `provision(...)` with pinned-FD `AclProbe`, `staged_user_home_identity = (dev, ino)` capture, atomic `0600` private copy of `auth.json`, SHA-256 baseline, `AuthMode::{Required, Optional}`, and non-ephemeral vs `--ephemeral` symlink allowlist.
2. **Fail-closed guarded auth write-back & cleanup (`homeauth.rs`)**: `HomeAuthHooks` + `close_home(...)` covering `SharedWriterUnverified` -> `CoordinationUnavailable`, staging-time `(dev, ino)` verification BEFORE `.noko-auth.lock`, destination-bound `<pinned_user_home_fd>/.noko-auth.lock` via `renameat_with(NOREPLACE)` + `noko_flock::LockFile::from_file` (5s timeout), `VerifiedVendorLock` lexicographical dual lock, `FailedBeforePublish` / `PublishedUnconfirmed` / `Durable`, equal-candidate `fsync` durability confirmation, `DestinationConflict`, and symlink-before-remove teardown.
3. **Long-lived `codex app-server` transport & stdio `read_rate_limits` (`appserver.rs`)**: Complete process-group spawn (`32 MiB` `CodexIngressFilterTransport` stdout, `16 MiB` / `2 KiB`-tail stderr), handshake (`initialize` -> `initialized` verifying `codexHome` -> `thread/start` / `thread/resume`), inline `Mapper::observe`, and exported stdio-only `pub async fn read_rate_limits(...)` with owner-boundary cancellation outside `noko_acp::Conn::call` (`IMPL02-DES-P209-RATE-LIMITS-CANCEL`).
4. **Concurrent approvals (`approvals.rs`) & `CodexDriver` Executor/session lifecycle (`session.rs`, `mod.rs`)**: Concurrent server-request dispatch cancelled on `serverRequest/resolved`, `mcpServer/elicitation/request`, `CodexDriver` implementing `Executor`, `CodexSession` (`turn/start`, `turn/interrupt`, crash recovery vs `--ephemeral` permanent `Dead`, unwrapped `CodexError::HomeKept` on `close()`).
5. **Standard Cargo multi-file test split**: Replace `tests/codex_driver.rs` with `tests/codex_driver/main.rs` + focused submodules (deleting `tests/codex_driver.rs`) so `--test codex_driver` runs the complete deterministic offline regression matrix while every `.rs` file stays strictly `< 1000` lines.

Runs in parallel with `p2-05-agent-inproc` in Wave 1 with strictly disjoint source `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/driver/codex`, `crates/ai-agents/noko-ai-agents/tests/codex_driver.rs`, `crates/ai-agents/noko-ai-agents/tests/codex_driver`, `impl-plans/active/p2-09-codex-driver.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT implement any legacy `codex exec` fallback path; do NOT implement usage window normalization (owned by `p2-10` `utilities::usage`).
- Do NOT symlink `auth.json` into `private_home`; do NOT derive the coordination lock from `XDG_STATE_HOME` (`<pinned_user_home_fd>/.noko-auth.lock` only).
- Do NOT link `auth.json`, `.noko-auth.lock`, `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, or any SQLite state files (`state_*.sqlite`, `thread_history_*.sqlite`, `sqlite/`) into `private_home`.
- Do NOT place a `16 MiB` framer ahead of `codex app-server` stdout (attach directly via `CodexIngressFilterTransport` wrapping `noko_acp::StreamTransport::new(..., 32 * 1024 * 1024)`).
- Do NOT edit `crates/foundation/noko-fsafe/*`, `crates/foundation/noko-flock/*`, `crates/sdk/noko-acp/*`, `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/core/`, `src/agent/`, `src/inproc/`, `src/utilities/`, `src/cli/`, `bins/`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT require `NOKO_TEST_LIVE_CODEX=1` for CI/plan completion; keep all tests 100% deterministic and offline.
- Do NOT use `unsafe` or `std::env::*` under `src/`; keep every `.rs` file strictly `< 1000` lines; do NOT use worktrees, branch switches, or concurrent git commands.
- Perform fresh reads before editing any file, verify pre/post changes cleanly, and edit only this plan's Progress Log.

---

## 2. Repository Patterns to Follow

- Pinned-FD `openat`/`fstat`/`fchmod`/`renameat_with(RenameFlags::NOREPLACE)`/`fsync` + `AclProbe` + `LockFile::from_file`: `crates/sdk/noko-google-auth/src/storage/unix.rs:1-120` and `crates/sdk/noko-google-auth/src/storage/mod.rs:41-92`.
- `noko_acp::StreamTransport::new(reader, writer, 32 * 1024 * 1024)` + `noko_acp::Conn::new(..., Dialect::codex_app_server(), ...)`: `crates/sdk/noko-acp/src/{transport,conn,wire}.rs` (note `conn.rs:159-167` awaits reply/closure after cancel and `wire.rs:74-78` sets `supports_cancel: false` for Codex).
- Process-group spawn & teardown: `crates/ai-agents/noko-ai-agents/src/driver/proc/` (`spawn_piped_group`, `terminate_process_group`, `BoundedLineFramer`, `StderrTail`).
- Formal proofs: `formal/NokoSpec/Agents/CodexIsolatedResume.lean:1-213`.

---

## 3. Deliverables and Pinned Contracts

Split cleanly across `src/driver/codex/{mod,translate,home,homeauth,appserver,approvals,session}.rs` (each strictly `< 1000` lines):

### 3.1 `translate.rs` — Total Argument Translation

- Retain and complete `Translation { launch_args, thread, turn, private_home, ephemeral }` and `pub fn translate(argv: &[String], has_resume_id: bool, permissions: PermissionMode, env: &EnvMap) -> Result<Translation, CodexError>`:
  - Provider/MCP overrides, `-c`/`--config` (extracting `model_reasoning_effort` -> `turn.effort`, rejecting `approval_policy=on-failure`), `--enable`/`--disable`/`--strict-config`, `-s`/`--sandbox`, `-a`/`--ask-for-approval` (`on-failure` -> `-32602`), `--full-auto`, `--dangerously-bypass-approvals-and-sandbox`, `-p`/`--profile`, `-i`/`--image`, `-m`/`--model`, `-C`/`--cd`, `--output-schema <file>` (read & validate JSON object).
  - `--ignore-user-config` or `--ignore-rules` -> `private_home = true`; `--ephemeral` -> `ephemeral = true`, combined with `has_resume_id == true` -> `-32602`.
  - Explicit no-ops: `--skip-git-repo-check`, `--json`, `--color`. Reject inline values on no-value switches without echoing the value.
  - Every other flag or positional -> `-32602` naming ONLY the flag (never its value).
  - Default `approvalPolicy = "never"` when no approval flag/config was supplied and `permissions != PermissionMode::Ask`.

### 3.2 `home.rs` — Isolated `CODEX_HOME`, Pinned-FD ACLs, & Staging-Time Identity Binding

- Retain `AuthMode`, `AuthBaseline`, `IsolatedHome`, `validate_staging_parent`, `validate_private_directory`, `validate_auth_file` and implement:
  - `pub fn provision(env: &EnvMap, mode: AuthMode, ephemeral: bool, coordination: AuthCoordinationPolicy, acl_probe: Arc<dyn AclProbe>) -> Result<IsolatedHome, CodexError>` (plus testable base-dir override helper if needed).
  - Resolves `user_home` from `env["CODEX_HOME"]` else `<env["HOME"]>/.codex`.
  - Enforces explicit pinned-FD `AclProbe`: `staging_parent_acl_safe(&parent_fd) == Ok(true)` + `uid == euid && mode & 0o022 == 0` BEFORE any `mkdirat`; `has_extended_acl(&fd) == Ok(false)` on `private_home_fd`, `user_home_fd`, `shared_auth_fd`, and temp `auth.json` FD BEFORE writing secret bytes (ANY `Ok(true)` or `Err(_)` including `EOPNOTSUPP` fails closed).
  - Creates `0700` `noko-codex-home-*` inside a pinned private container.
  - When `user_home/auth.json` exists: pins `user_home_fd`, **records `staged_user_home_identity = (st_dev, st_ino)` from `fstat(&user_home_fd)`**, validates `shared_auth_fd` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC`, regular, `uid == euid`, `mode & 0o077 == 0`, `<= 1 MiB`, `has_extended_acl == Ok(false)`), copies atomically (`O_CREAT | O_EXCL` -> `fchmod(0600)` -> `has_extended_acl == Ok(false)` -> write -> `fsync` -> `renameat` -> `fsync`) to `<private_home>/auth.json`, computes SHA-256 `b` via `ring::digest::SHA256`, and retains ONLY `AuthBaseline` (zero plaintext retained).
  - `AuthMode::Required` with missing `user_home/auth.json` -> `CodexError::AuthFileNotFound` (`-32602`).
  - Links: non-ephemeral links ONLY `sessions` (creating `0700` under `user_home` after staging-parent check if absent) plus existing `session_index.jsonl` and `thread-writer-locks`; `--ephemeral` omits all thread links; strictly excludes `auth.json`, `.noko-auth.lock`, `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, and all SQLite files.

### 3.3 `homeauth.rs` — Fail-Closed Coordinated Auth Write-Back & Cleanup

- Retain `AuthCandidate`, `read_candidate`, `DigestDecision`, `decide_digest` and implement:
  - `pub trait HomeAuthHooks: Send + Sync` (with `pub struct NoopHomeAuthHooks;`) for deterministic fault injection of `FailedBeforePublish`, `PublishedUnconfirmed` (post-rename `fsync` fail), retry durability `fsync` fail/ok, lock timeout, and ACL probe errors.
  - `pub async fn close_home(home: &mut IsolatedHome, acl_probe: &dyn AclProbe, hooks: &dyn HomeAuthHooks, clock: &dyn Clock) -> Result<(), CodexError>`:
    1. Validates `private_home_fd` (`uid == euid`, `mode & 0o077 == 0`, `has_extended_acl == Ok(false)`, else `HomeKept(UntrustedSource)`).
    2. Inspects `<private_home>/auth.json`: absent/`ENOENT` or `baseline.is_none()` -> no write, proceed to teardown. Otherwise opens via `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and validates via `read_candidate` (any violation -> `HomeKept(UntrustedSource)`).
    3. If `r == b` -> `noWriteRemove` (leaving shared auth untouched even if externally refreshed to `E != b`).
    4. If `r != b`:
       - `AuthCoordinationPolicy::SharedWriterUnverified` -> **fail closed immediately** with `HomeKept(CoordinationUnavailable)` (ZERO lock created, ZERO `user_home` mutation).
       - Re-pins `user_home_fd` (`O_DIRECTORY | O_NOFOLLOW`), validates `uid == euid`, `mode & 0o077 == 0`, `has_extended_acl == Ok(false)`, AND **compares `fstat(&user_home_fd)`'s `(dev, ino)` against `baseline.staged_user_home_identity` BEFORE opening or creating `.noko-auth.lock`**: on mismatch -> **fail closed immediately** with `HomeKept(WriteFailed)` (ZERO lock created in replacement dir, both original and replacement untouched, `private_home` retained — whether replacement holds `b` or `r`!).
       - Acquires exclusive `flock` (5s timeout via `noko_flock::LockFile::from_file`) on `<pinned_user_home_fd>/.noko-auth.lock` (staged via `.noko-lock-<uuid>.tmp` + `fchmod(0600)` + `fstat` + `has_extended_acl == Ok(false)` + live path identity recheck against `staged_user_home_identity` + `renameat_with(NOREPLACE)` + `fsync`, never unlinked; under `VerifiedVendorLock`, acquires both `.noko-auth.lock` and `lock_rel_path` in lexicographical order). Any lock error -> `HomeKept(LockFailed)`.
       - Under lock, opens & validates live `user_home/auth.json` (`O_NOFOLLOW`, regular, owner, private, `<= 1 MiB`, `has_extended_acl == Ok(false)`) and computes `live_digest`:
         - `live_digest == b`: temp `0600` -> `fchmod(0600)` -> `has_extended_acl == Ok(false)` -> write -> `fsync(temp)` -> live path matches `staged_user_home_identity` -> `renameat` -> `fsync(user_home_fd)`. Distinguishes `FailedBeforePublish` -> `HomeKept(WriteFailed)`, `PublishedUnconfirmed` -> `HomeKept(DurabilityUnconfirmed)`, `Durable` -> remove home.
         - `live_digest == r`: re-verify live path matches `staged_user_home_identity` (`HomeKept(WriteFailed)` on mismatch), then `fsync(live_fd)` + `fsync(user_home_fd)`: `Ok` -> `confirmAndRemove`; `Failed` -> `HomeKept(DurabilityUnconfirmed)`.
         - Otherwise (`live_digest != b && live_digest != r`): refuse overwrite, return `HomeKept(DestinationConflict)`.
    5. Teardown unlinks every symlink in `home.linked_entries` individually (`unlinkat` without following) BEFORE removing `private_home`. Cleanup is idempotent and retryable.

### 3.4 `appserver.rs`, `approvals.rs`, `session.rs`, & `mod.rs`

- **`appserver.rs`**:
  - Retain `MAX_CODEX_FRAME_BYTES` and `CodexIngressFilterTransport` (`32 MiB` `StreamTransport`, non-JSON-RPC banner drop without writing error replies, `overflow` flag on `InvalidData` -> terminate child group and map to `-32012`).
  - Drain `ChildStderr` with independent `16 MiB` `BoundedLineFramer` + `2 KiB` `StderrTail`.
  - Handshake: `initialize { clientInfo }` -> `initialized` (verifying `codexHome` matches `private_home` when isolated) -> `thread/start` (`-32601` -> `-32012`) or `thread/resume { threadId, excludeTurns: true }`.
  - Inline `Mapper::observe` in wire arrival order (`64 KiB` command output delta cap; reasoning snapshot suppressed if deltas seen).
  - **Pinned cross-plan stdio helper (`IMPL02-DES-P209-RATE-LIMITS-CANCEL`)**:
    ```rust
    pub async fn read_rate_limits(
        executable: &str,
        env: &EnvMap,
        clock: Arc<dyn Clock>,
        cancel: CancellationToken,
    ) -> Result<serde_json::Value, AgentError>
    ```
    - Stdio-only (zero Noko credential-file reads, zero HTTP calls; raw JSON result returned to `p2-10`'s `utilities::usage` for normalization).
    - Spawns `codex app-server` via `driver::proc::spawn_piped_group` with `env`, `CodexIngressFilterTransport` (`32 MiB` stdout), and `16 MiB` / `2 KiB`-tail stderr drain.
    - **Owner-boundary cancellation**: Because `Conn::call` awaits reply/closure and `Dialect::codex_app_server()` disables `$/cancel_request`, race BOTH `conn.call(&req_cancel, "initialize", ...)` AND `conn.call(&req_cancel, "account/rateLimits/read", ...)` against `cancel.cancelled()` via `tokio::select!`. On cancellation at either stage, immediately drop the pending call without waiting for a peer reply, run bounded teardown (`conn.close()` bounded by `clock`, `terminate_process_group`, and `child.wait()` reaping without waiting for a peer reply), and return `Err(AgentError::Cancelled)`. Run the same bounded teardown on normal completion or error.
- **`approvals.rs`**:
  - Concurrent server-request dispatch cancelled cleanly on `serverRequest/resolved`: `item/commandExecution/requestApproval` (`denied` before `abort`), `item/fileChange/requestApproval`, `item/permissions/requestApproval` (`strictAutoReview: true` on refusal), `mcpServer/elicitation/request` (only `mode == "form" && _meta.codex_approval_kind == "mcp_tool_call"` prompts; others declined), legacy `execCommandApproval`/`applyPatchApproval`, `item/tool/requestUserInput` (`{answers:{}}`), `item/tool/call` (`{success:false, contentItems:[]}`), unknown (`-32601`). Cancelled / unknown option / error / `PermissionMode::None` NEVER accepts (`approval_cancel_never_accepts`).
- **`session.rs` & `mod.rs`**:
  - Re-export `pub use session::CodexDriver;` from `src/driver/codex/mod.rs`.
  - Pinned cross-plan constructor for `p2-10` `MultiVendorExecutor`:
    ```rust
    pub struct CodexDriver { /* clock, acl_probe, homeauth hooks */ }
    impl CodexDriver {
        pub fn new(clock: Arc<dyn Clock>) -> Self;
    }
    ```
    (plus injectable test constructor accepting custom `Arc<dyn AclProbe>` / `Arc<dyn HomeAuthHooks>`).
  - `CodexDriver` implements `Executor`; `CodexSession` implements `Session`: `prompt` (`turn/start` with system prompt + `\n\n` + images + optional `outputSchema`), `interrupt` (`turn/interrupt`), mid-turn crash -> `-32012` (next `prompt()` respawns + `thread/resume` unless `--ephemeral`, which transitions permanently to `Dead`), `close()` terminates child group and runs `close_home` surfacing `CodexError::HomeKept` unwrapped.

### 3.5 Multi-File Integration Test Target (`crates/ai-agents/noko-ai-agents/tests/codex_driver/`)

- Delete `crates/ai-agents/noko-ai-agents/tests/codex_driver.rs` and replace with `crates/ai-agents/noko-ai-agents/tests/codex_driver/main.rs` + focused submodules (e.g., `mod translate; mod homeauth; mod appserver; mod session;`) preserving `--test codex_driver` and keeping every `.rs` file strictly `< 1000` lines.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Awaiting `conn.call(&cancel, ...)` directly in `read_rate_limits` hangs forever against a silent `codex app-server` because `Conn::call` awaits reply/closure and `Dialect::codex_app_server()` disables `$/cancel_request`; ALWAYS race `conn.call` against `cancel.cancelled()` via `tokio::select!` at BOTH `initialize` and `account/rateLimits/read`, then drop the call and run bounded `conn.close()` + `terminate_process_group` + child reaping without waiting for a peer reply.
  - Recording destination `(dev, ino)` at close instead of staging lets a replaced directory `B` receive `r` or delete `private_home`; ALWAYS bind `staged_user_home_identity` at staging and compare BEFORE opening/creating `.noko-auth.lock`.
  - Treating `AclProbe` `Err(EOPNOTSUPP)` as `Ok(false)` violates fail-closed ACL enforcement; ANY `Err(_)` must refuse before secret I/O.
  - Using `remove_dir_all` before unlinking each symlink individually risks deleting user session data (`symlinks_unlinked_before_destroy`).
  - Keeping both `tests/codex_driver.rs` and `tests/codex_driver/main.rs` breaks Cargo with a duplicate target; delete `tests/codex_driver.rs` when converting to `tests/codex_driver/main.rs`.
- **Required Test Cases (`crates/ai-agents/noko-ai-agents/tests/codex_driver/*.rs`)**:
  - `translate` unit + `proptest` -> total flag coverage (`CodexIsolatedResume.lean`), unknown flag/positional -> `-32602` omitting value, no-value switch inline rejection, `--ephemeral` + resume -> `-32602`, `--ignore-user-config`/`--ignore-rules` -> `private_home = true`, default `approvalPolicy = "never"`.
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
  - **`32 MiB` Codex stdout framing, non-JSON-RPC ingress, & `read_rate_limits` silent-peer cancellation regressions**:
    - Valid newline-terminated `20 MiB` notification delivered cleanly; `> 32 MiB` unterminated stdout line sets overflow flag, fails closed (`-32012`), and cleans up the process group; non-JSON-RPC banner lines dropped unanswered with zero JSON-RPC error replies to child stdin; `stderr` capped at `16 MiB` with `2 KiB` tail.
    - **`appserver::read_rate_limits` responsive control**: mock stdio `codex app-server` answers `initialize` -> receives `initialized` -> answers `account/rateLimits/read`; helper returns JSON payload cleanly and reaps child with zero credential-file reads or HTTP calls.
    - **`appserver::read_rate_limits` silent-peer cancellation at `initialize`**: mock accepts `initialize` and never replies -> cancelling caller token returns `AgentError::Cancelled` within bounded teardown budget and verifies child reaping and process-group cleanup.
    - **`appserver::read_rate_limits` silent-peer cancellation at `account/rateLimits/read`**: mock completes `initialize`+`initialized` and accepts `account/rateLimits/read` without replying -> cancelling caller token returns `AgentError::Cancelled` within bounded teardown budget and verifies child reaping and process-group cleanup.
  - Approvals (all request methods, `mcpServer/elicitation/request`, `serverRequest/resolved` cancel, cancel/unknown/`PermissionMode::None` never accept) + `CodexDriver` session lifecycle & crash recovery (non-ephemeral respawns & resumes; `--ephemeral` crash permanently dead; unwrapped `HomeKept` on `close()`).

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/driver/codex/*.rs crates/ai-agents/noko-ai-agents/tests/codex_driver/*.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test codex_driver --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test codex_driver --locked`

### Completion Criteria

- [x] `src/driver/codex/` implements all submodules (`translate`, `home`, `homeauth`, `appserver` including `read_rate_limits`, `approvals`, `session`, `mod` re-exporting `CodexDriver`) with zero `unsafe`, zero `std::env`, and every `.rs` file `< 1000` lines.
- [x] `tests/codex_driver.rs` is migrated to `tests/codex_driver/main.rs` + submodules (every file `< 1000` lines, `--test codex_driver` preserved), and all 10 `homeauth` cases, ACL/EOPNOTSUPP checks, `32 MiB` framing tests, `read_rate_limits` responsive + 2 silent-peer cancellation tests, approval tests, crash recovery tests, and `proptest` suites pass deterministically under `--locked` with unset `NOKO_TEST_LIVE_CODEX`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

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
- **Remaining**: Concurrent approval dispatch and elicitation, secure home provisioning and guarded write-back, app-server/session lifecycle, crash recovery, and the full required regression matrix. Completion criteria remain open.

### Session: 2026-11-29 (translation revision)
- **Status**: In Progress. Reject inline values on no-value switches without exposing those values; added a regression covering bare and invalid inline forms.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 8 tests with `NOKO_TEST_LIVE_CODEX` unset. Complete logs are under `tmp/impl-02-p2-aiagents/p2-09-codex-driver/translation-revision-*-20261129.log`.
- **Remaining**: Secure home provisioning and guarded write-back, app-server and session lifecycle, concurrent approvals, crash recovery, remaining translation behavior, and the full required regression matrix. All completion criteria remain open.

### Session: 2026-11-29 — Step 4 plan normalization (`IMPL-02-CONT-v2`)
- **Status**: Ready (Wave 1 parallel with `p2-05-agent-inproc`).
- **Notes**: Normalized against accepted `design-docs/specs/design-aiagents-acp.md` §§5.3 and 8.1 (`IMPL02-DES-P209-RATE-LIMITS-CANCEL`), pinned cross-plan signatures for `CodexDriver::new` and `appserver::read_rate_limits` with owner-boundary cancellation across both `initialize` and `account/rateLimits/read`, added silent-peer cancellation regressions at both stages, and added `crates/ai-agents/noko-ai-agents/tests/codex_driver` to `writePaths` for `< 1000`-line multi-file test organization preserving `--test codex_driver`.

### Session: 2026-11-29 — Step 6 partial implementation
- **Status**: In Progress. Added the stdio `read_rate_limits` helper with cancellation races around both RPC calls and bounded connection/process teardown; migrated the integration target to `tests/codex_driver/main.rs` and added responsive and silent-peer regressions.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 11 tests with `NOKO_TEST_LIVE_CODEX` unset. Logs and per-edit intentions are in `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/`. These checks cover the current partial implementation only.
- **Remaining**: Secure home provisioning and guarded auth publication, concurrent approvals, the CodexDriver session lifecycle and recovery, and the remaining regression matrix. All completion criteria remain open; formal review and finalization are downstream.

### Session: 2026-11-29 — Step 6 continuation 1
- **Status**: In Progress. Added isolated-home provisioning, guarded authentication close with post-acquisition lock identity validation, and a cancellable approval dispatcher, with focused offline regressions. The session executor remains unimplemented, so these components are not yet integrated into a Codex session.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 26 tests with `NOKO_TEST_LIVE_CODEX` unset on the moving shared tree. Logs and per-edit intentions are under `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/`.
- **Remaining**: Complete and integrate `CodexDriver`, the session mapper, lifecycle and crash recovery; finish the required authentication, ACL, two-process and approval regression matrix; verify security-sensitive cleanup and locking behavior. All completion criteria remain open.

### Session: 2026-11-29 — Step 6 continuation 2
- **Status**: In Progress. Added `CodexDriver`, session lifecycle, notification mapping, bounded startup and cancellation cleanup, and local mock regressions, plus additional ACL and write-back tests.
- **Verification**: Scoped rustfmt and offline locked clippy passed; nextest passed 36 tests and mapper unit tests passed 2 tests with live Codex unset. Logs and edit intentions are in `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/`; the shared tree was moving during verification.
- **Remaining**: Complete and verify the full session and authentication contracts, including session approval/overflow/HomeKept behavior, full ACL boundaries and the required two-process coordination test. All completion criteria remain open.

### Session: 2026-11-29 — Step 6 continuation 3
- **Status**: In Progress. Added a session-level regression confirming unwrapped `HomeKept(CoordinationUnavailable)`, retained recovery home, unchanged shared credentials, and no destination lock.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 37 tests with live Codex unset. Complete logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/cont3-{rustfmt,clippy,nextest}.log`.
- **Remaining**: Required two-process cross-XDG lock coordination, complete ACL boundary matrix, session approval dispatch and overflow cleanup, and remaining auth publication and durability controls need implementation or behavioral verification. Completion criteria remain open.

### Session: 2026-11-29 — Step 6 continuation 4
- **Status**: In Progress. Added two-process cross-XDG and external vendor-lock coordination, ACL boundary, publication and destination replacement regressions, plus session approval and overflow cleanup checks.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 48 tests with live Codex unset. Complete logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/cont4-final2-{rustfmt,clippy,nextest}.log`.
- **Remaining**: Verify the required translation property suite, invalid credential boundary matrix, stderr cap and complete approval method coverage. Completion criteria remain open pending this work and subsequent review.

### Session: 2026-11-29 — Step 6 continuation 5
- **Status**: Implementation complete; formal review remains downstream. Added translation properties, invalid credential and approval matrices, stderr limits, and both destination-conflict update forms.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 56 tests with live Codex unset. Complete logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/cont5-final2-{rustfmt,clippy,nextest}.log`.

### Session: 2026-11-29 — Test-integrity repairs
- **Status**: Implemented P209-TI-001 through P209-TI-004: optional/sign-out and linked teardown, live-grandchild cleanup, ACL boundary assertions, and isolated session handshake/mapper/stderr regressions. Independent re-review remains pending.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 62 tests with live Codex unset. Complete logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/ti-repair-final-{rustfmt,clippy,nextest}.log`.

### Session: 2026-11-29 — Adversarial review repairs
- **Status**: Implemented P209-ADV-001 through P209-ADV-004: MCP policy gating, bounded clean interrupt settlement, EOF notification ownership, and implicit provider/model routing. Independent re-review remains pending.
- **Verification**: Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 66 tests with live Codex unset. Complete logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-09-codex-driver/adv-repair-final-{rustfmt,clippy,nextest}.log`.

### Session: 2026-11-29 — Step 8 completion alignment (`IMPL-02-CONT-v2`)
- **Status**: Completed. Accepted through test-integrity, adversarial, and combined-tree integration review (`wave-009`; full-workspace verification logs in `tmp/impl-02-cont-v2-p2-aiagents/reconcile-wave-009/{fmt-workspace,clippy-workspace,nextest-workspace,nextest-noko-archtest}.log`). Ready for archive to `impl-plans/completed/p2-09-codex-driver.md`.
