# Codex and Antigravity Drivers Implementation Plan (Umbrella)

**Status**: Ready (Authorized under `IMPL-02`; delegated to focused child plans `p2-06-cli-drivers` and `p2-09-codex-driver`)
**Design Reference**: [AI Agents design](../../design-docs/specs/design-aiagents-acp.md) sections 1.1, 1.2, 5.3, 5.4, 6, 7.2, 8.1 item 3, 8.2 items 2 & 8; [decisions](../../design-docs/specs/decisions.md) D1–D21; `formal/NokoSpec/Agents/{CodexIsolatedResume,AgentDriverPolicy}.lean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

## Design Document Reference

Implement Codex app-server (`src/driver/codex/`) and Antigravity `agy` (`src/driver/antigravity/`) drivers inside `crates/ai-agents/noko-ai-agents` (`package = "noko-ai-agents"`). No legacy `codex exec` runtime fallback. Bind directly to landed Phase 0/Phase 1 crates (`noko-acp`, `noko-fsafe`, `noko-flock`, `noko-clock`, `noko-redact`, `ring`, `rustix`) under `unsafe_code = "forbid"` while keeping consumer-side `PrivateStorage`, `AclProbe`, `HomeAuthHooks`, and `Clock` seams for deterministic testing. OpenCode is explicitly OUT OF SCOPE (`IMPL02-DESIGN-OPENCODE-SCOPE` resolved).

- **Child Plan Delegation** (`artifactRoots: ["target", ".mise/cache"]`, disjoint `writePaths`):
  - Wave 3: `impl-plans/completed/p2-09-codex-driver.md` (`crates/ai-agents/noko-ai-agents/src/driver/codex/` and `tests/codex_driver/`).
  - Wave 3 (parallel): `impl-plans/active/p2-06-cli-drivers.md` (`crates/ai-agents/noko-ai-agents/src/driver/antigravity/` alongside `cliturn`/`claudecode`/`cursor`).
  - Wave 4: `impl-plans/completed/p2-10-usage-dispatch-cli-bin.md` (wires `CodexDriver`/`AntigravityDriver` into `MultiVendorExecutor` and reuses `codex::appserver::read_rate_limits` in `utilities::usage`).

## Modules

### 1. App-server transport and mapping: `crates/ai-agents/noko-ai-agents/src/driver/codex/appserver.rs` (`p2-09`)
- [ ] Spawn one long-lived `codex app-server` per session via `driver::proc::spawn_piped_group` (`codex-cli >= 0.172.0`). Attach `ChildStdout`/`ChildStdin` directly to `noko_acp::StreamTransport::new(..., 32 * 1024 * 1024)` (NO lower `16 MiB` framer ahead of Codex decoding!) with `Dialect::codex_app_server()`; bound `stderr` independently at `16 MiB` with `2 KiB` redacted tail. Drop non-JSON-RPC ingress lines unanswered (logging redacted prefix).
- [ ] Handshake `initialize { clientInfo }` -> `initialized` -> `thread/start` (`-32601` -> `-32012`) or `thread/resume { threadId, excludeTurns: true }`; `turn/start` with system prompt + `\n\n`, images, optional model/effort/outputSchema; `turn/interrupt`; inline `Mapper::observe` (`64 KiB` command delta cap, reasoning snapshot dedup).

### 2. Total argument translation: `crates/ai-agents/noko-ai-agents/src/driver/codex/translate.rs` (`p2-09`)
- [ ] Translate all documented flags; reject `on-failure`, unknown flags, and positionals with `-32602` naming ONLY the flag (never its value); explicit no-ops `--skip-git-repo-check`, `--json`, `--color`; `--ignore-user-config`/`--ignore-rules` -> `private_home = true`; `--ephemeral` + resume -> `-32602`; default `approvalPolicy = "never"` when unset and `permissions != Ask`.

### 3. Private home, pinned-FD ACLs, and staging-time identity: `crates/ai-agents/noko-ai-agents/src/driver/codex/home.rs` (`p2-09`)
- [ ] Resolve `user_home` from `EnvMap["CODEX_HOME"]` else `<HOME>/.codex`; enforce explicit pinned-FD `AclProbe` (`noko_fsafe::staging_parent_acl_safe` on staging parents, `noko_fsafe::has_extended_acl == Ok(false)` on `private_home_fd`, `user_home_fd`, `shared_auth_fd`, temp `auth.json` FD, failing closed on `Ok(true)` or `Err(EOPNOTSUPP)`).
- [ ] Stage private `0600` regular `auth.json` copy (NEVER symlinked); retain ONLY `AuthBaseline { user_home_path, staged_user_home_identity: (dev, ino), baseline_digest: b }` via `ring::digest::SHA256` (zero plaintext retained).
- [ ] Non-ephemeral links ONLY `sessions` (+ existing `session_index.jsonl`, `thread-writer-locks`); `--ephemeral` omits all thread links; strictly excludes `auth.json`, `.noko-auth.lock`, `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, and all SQLite state files.

### 4. Coordinated publication and cleanup: `crates/ai-agents/noko-ai-agents/src/driver/codex/homeauth.rs` (`p2-09`)
- [ ] Validate `private_home_fd` and staged `auth.json` (`O_NOFOLLOW`, regular, owner, private, `nlink == 1`, `<= 1 MiB`, `has_extended_acl == Ok(false)`, non-empty JSON object; else `HomeKept(UntrustedSource)`). `r == b` -> `noWriteRemove` even when shared digest is externally refreshed `E != b`.
- [ ] For `r != b`: enforce `AuthCoordinationPolicy` (`SharedWriterUnverified` [default] fails closed immediately with `HomeKept(CoordinationUnavailable)` without creating any lock). Re-pin `user_home_fd`, validate owner/mode/ACL, AND compare `(dev, ino)` against `staged_user_home_identity` **BEFORE opening or creating `.noko-auth.lock`** (mismatch -> `HomeKept(WriteFailed)`, zero lock created, both directories untouched, covering both digest `b` and digest `r` replacements!).
- [ ] Acquire persistent destination-bound `<pinned_user_home_fd>/.noko-auth.lock` (`0600`, converged via `renameat_with(RenameFlags::NOREPLACE)` + `noko_flock::LockFile::from_file`, independent of caller `XDG_STATE_HOME`; plus lexicographically ordered `lock_rel_path` under `VerifiedVendorLock`). Under lock, verify `live_digest` (`FailedBeforePublish` -> `WriteFailed`, `PublishedUnconfirmed` -> `DurabilityUnconfirmed`, `Durable` -> remove, `live == r` -> live identity check + locked `fsync` -> `confirmAndRemove`, else `DestinationConflict`). Unlink each session symlink individually before removing `private_home`; propagate `HomeKept` unwrapped.
- [ ] Execute full deterministic 10-case + ACL + cross-`XDG_STATE_HOME` + `32 MiB` framing regression matrix in `tests/codex_driver.rs`.

### 5. Approvals and session lifecycle: `crates/ai-agents/noko-ai-agents/src/driver/codex/{approvals,session}.rs` (`p2-09`)
- [ ] Handle concurrent server requests cancelled by `serverRequest/resolved`; denied-before-abort; `strictAutoReview: true`; MCP form elicitation gate; legacy approvals; cancel/unknown/`PermissionMode::None` never accept. Mid-turn crash -> `-32012` (respawn + `thread/resume` for non-ephemeral; permanently `Dead` for `--ephemeral`).

### 6. Antigravity driver: `crates/ai-agents/noko-ai-agents/src/driver/antigravity/` (`p2-06`)
- [ ] `Vendor::Antigravity` (`agy`), `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` / `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`, `agy --output-format stream-json [--resume <id>] [--model <m>] <args...> -p=<prompt>` with empty stdin, `step_update`/`result`/`conversation_id`/tool status & kind mapping, Gemini pricing key order (`gemini/<model>`, `<model>`).

## Completion Criteria

- [ ] Child plans `p2-06-cli-drivers` and `p2-09-codex-driver` completed and verified deterministically under `--locked` (unset `NOKO_TEST_LIVE_CODEX` does NOT block `IMPL-02` completion).
- [ ] Behavior traced to `formal/NokoSpec/Agents/{CodexIsolatedResume,AgentDriverPolicy}.lean`; `noko-archtest` passes with zero violations.
- [ ] Opt-in live Codex sign-off checks (`design-aiagents-acp.md` §8.2 item 2) remain gated behind `NOKO_TEST_LIVE_CODEX=1` under `kinko exec` and recorded inline when executed.

## Progress Log

### Session: 2026-11-28
- **Tasks Completed**: Umbrella plan authored.

### Session: 2026-11-29
- **Tasks Completed**: Normalized umbrella to `crates/ai-agents/noko-ai-agents`, staging-time `staged_user_home_identity`, destination-bound `<pinned_user_home_fd>/.noko-auth.lock`, explicit pinned-FD `AclProbe`, `32 MiB` Codex stdout framing, 10-case regression matrix, and child plans `p2-06` and `p2-09`.
