# Codex and Antigravity Drivers Implementation Plan

**Status**: Ready  
**Design Reference**: [AI Agents design](../../design-docs/specs/design-aiagents-acp.md) sections 1, 5.3, 5.4, 6, 7.2, 8.2; [decisions](../../design-docs/specs/decisions.md) D1-D21  
**Created**: 2026-11-28  
**Last Updated**: 2026-11-28

## Design Document Reference

Implement Codex app-server and Antigravity drivers in `crates/noko-ai-agents`; Phase 6 owns the workflow adapter. No legacy Codex exec runtime fallback. Shared foundation names are not assumed: inject consumer-side `ProcessRunner`, `ProcessSpawner`, `PrivateStorage`, and `Clock` capabilities. ACP and core driver interfaces are supplied by the related plans.

D12 forbids gateway in user-facing names, help, logs and errors; compatibility wire keys remain confined to codecs. D14 uses `noko-*` and `NOKO_*`, with legacy fallbacks only in `env.rs`, conflicting nonempty values rejected. D15/D19 require idiomatic Rust and no Swift/Go quirks; D20 requires loosely coupled official plugin crates and standalone `noko-*` CLIs, using plugin terminology; D21 fixes upstream defects. Libraries require an explicit `EnvMap`, never ambient `std::env`; redact secrets before truncation. Keep Rust source files below 1,000 lines.

## Modules

### 1. App-server transport and mapping

`crates/noko-ai-agents/src/driver/codex/appserver.rs`

```rust
pub struct AppServer;
pub struct Mapper;
pub enum CodexError { HomeKept { dir: std::path::PathBuf, reason: HomeKeptReason }, Transport, InvalidInput }
pub enum HomeKeptReason { UntrustedSource, CoordinationUnavailable, LockFailed, WriteFailed, DurabilityUnconfirmed, DestinationConflict }
```

- [ ] Spawn one long-lived `codex app-server` per executor session, requiring codex-cli >= 0.172.0. Use `noko_acp::Conn` with `Dialect::codex_app_server()`, 32 MiB line limit, drop non-JSON-RPC lines without replying and log only a redacted prefix.
- [ ] Handshake `initialize {clientInfo}` then `initialized`; `thread/start` or `thread/resume {threadId, excludeTurns:true}`; map `thread/start` method-not-found to `-32012`. Send `turn/start` with thread, input, optional model, effort and output schema; prepend system prompt separated by two newlines and support localImage and image data URLs. Interrupt using thread and turn IDs.
- [ ] Observe notifications inline in wire order so approvals see prior items; cap streamed command deltas at 64 KiB and suppress reasoning snapshots after deltas.

### 2. Total argument translation

`crates/noko-ai-agents/src/driver/codex/translate.rs`

```rust
pub struct Launch;
pub struct ThreadStartParams;
pub struct TurnDefaults;
pub struct Translation { pub launch: Launch, pub thread: ThreadStartParams, pub turn: TurnDefaults, pub private_home: bool }
pub fn translate(argv: &[String], env: &EnvMap) -> Result<Translation, CodexError>;
```

- [ ] Translate provider and MCP overrides, `-c`/`--config` including `model_reasoning_effort`, `--enable`, `--disable`, `--strict-config`, `-s`/`--sandbox`, `-a`/`--ask-for-approval`, `--full-auto`, `--dangerously-bypass-approvals-and-sandbox`, `-p`/`--profile`, `-i`/`--image`, `-m`/`--model`, `-C`/`--cd`, and read/validate `--output-schema` JSON.
- [ ] Reject `on-failure`, unknown flags and positionals as `-32602`, identifying only the flag, never its value. Explicit no-ops: `--skip-git-repo-check`, `--json`, `--color`. `--ignore-user-config` or `--ignore-rules` selects private home; `--ephemeral` plus resume is `-32602`. Default approvalPolicy to `never` when no approval flag/config and permissions are not Ask.

### 3. Private home and credential staging

`crates/noko-ai-agents/src/driver/codex/home.rs`

```rust
pub enum AuthMode { Required, Optional }
pub struct IsolatedHome;
pub fn provision(env: &EnvMap, mode: AuthMode, ephemeral: bool) -> Result<IsolatedHome, CodexError>;
```

- [ ] Resolve user home from `CODEX_HOME` or `HOME/.codex`; create pinned private container and `0700` `noko-codex-home-*`, verify `initialize.codexHome` matches. Required missing auth returns `-32602 ErrAuthFileNotFound`; custom provider base URL uses optional auth and `env_key`.
- [ ] Open shared credential with `O_RDONLY|O_NOFOLLOW|O_NONBLOCK`, check regular file, effective owner, private mode and <= 1 MiB. Stage a private `0600` regular `auth.json` copy, never a symlink; record only SHA-256 baseline `b`, not retained plaintext. Both in-place and rename child writes remain private.
- [ ] Non-ephemeral: verify every target inside user home and link only `sessions` (create `0700` if absent), plus existing `session_index.jsonl` and `thread-writer-locks` via `lstat`. Ephemeral omits all thread links. Never link auth, `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, `state_*.sqlite`, `thread_history_*.sqlite`, or `sqlite/`.

### 4. Coordinated publication and cleanup

`crates/noko-ai-agents/src/driver/codex/homeauth.rs`

```rust
pub enum WriteBackResult { FailedBeforePublish, PublishedUnconfirmed, Durable }
pub enum SyncResult { Ok, Failed }
pub fn close_home(home: &mut IsolatedHome) -> Result<(), CodexError>;
```

- [ ] `lstat` staged source; absent/sign-out or optional absent credential means no write. Accept only a no-follow, nonblocking opened regular file verified by `fstat`: owner, private mode, `nlink == 1`, <= 1 MiB, valid nonempty JSON object. Refuse all untrusted sources with `HomeKept(UntrustedSource)` and retain home. If candidate digest `r == b`, `noWriteRemove` even when shared digest is externally refreshed `E != b`; leave E intact.
- [ ] For changed `r`, pin canonical user home and acquire stable `0600` `codex-auth-<sha256(canonical_user_home)>.lock` under Noko's `0700` state lock directory, exclusive flock with 5s timeout. Also hold verified stable vendor synchronization lock in deterministic order or require explicitly Noko-exclusive home. Hold coordination continuously from inspection through digest comparison, publication and durability confirmation. Unverified/unavailable/untrusted external coordination fails closed with `HomeKept(CoordinationUnavailable)`; lock failure retains home.
- [ ] If live digest equals baseline, publish using `0600` exclusive no-follow temp, `fsync(temp)`, `renameat`, `fsync(user_home_dir)`. `FailedBeforePublish` removes temp, preserves baseline and recovery home, returns `WriteFailed`; `PublishedUnconfirmed` preserves home and returns `DurabilityUnconfirmed`; only `Durable` removes home. If live equals candidate, locked `fsync` of pinned destination and directory is mandatory before `confirmAndRemove`; failure retains home. Otherwise preserve both versions and return `DestinationConflict`. All errors are retryable/idempotent and never log credentials; unlink each session symlink without following it before deleting container. Propagate `HomeKept` unwrapped through session, agent, host and CLI.
- [ ] Regression matrix: (1) unchanged r=b with live b and refreshed E; (2) absent/sign-out; (3) in-place and rename updates with durable publication; (4) symlink, wrong owner/mode, invalid/oversize source; (5) external destination conflict for both update styles; (6) simultaneous Noko-exclusive closes, distinct candidates and both write styles; (7) post-rename fsync failure, failed and successful equal-candidate retries, conflicting competitor; (8) pre-rename failure preserves baseline eligibility for retry/second close; (9) unavailable coordination retains E and R, verified external writer serializes before or after publication. Verify exact outcomes and preservation, not merely success.

### 5. Approvals and session lifecycle

`crates/noko-ai-agents/src/driver/codex/approvals.rs`, `session.rs`

```rust
pub struct ApprovalHandler;
pub struct CodexSession;
```

- [ ] Handle server requests concurrently and cancel on `serverRequest/resolved`. Command approval chooses denied before abort; file and permissions approvals handle refusal with `strictAutoReview:true`. MCP elicitation prompts only form mode with `_meta.codex_approval_kind == mcp_tool_call`; decline others. Support legacy execCommandApproval/applyPatchApproval; user input returns empty answers, tool call returns unsuccessful empty content, unknown method `-32601`. Cancellation, unknown option, errors and PermissionNone never accept.
- [ ] Mid-turn crash returns `-32012`; next prompt respawns and resumes thread for non-ephemeral sessions, while ephemeral crash is permanently dead. Closed sessions start no turn; close serializes and surfaces HomeKept.

### 6. Antigravity driver and adapter contract

`crates/noko-ai-agents/src/driver/antigravity.rs`

```rust
pub struct AntigravityDriver;
pub fn executable(env: &EnvMap) -> Result<String, EnvError>;
```

- [ ] Add `Vendor::Antigravity` immediately after Cursor, CLI readiness by executable lookup, default `agy`; resolve `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` with legacy `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`. Construct `agy --output-format stream-json [--resume <id>] [--model <m>] <args...> -p=<prompt>` with empty stdin and env additions. No MCP or policy presets; model listing `-32020`, subscription usage `-32040`; Gemini pricing order `gemini/<model>`, then `<model>`.
- [ ] Parse event (fallback type), conversation_id, step_update agent_response text_delta, reasoning thinking_delta/thought_delta, usage, and tool ID or `step-<index>`, parameters/output, title/location from Path/path or CommandLine/command, kinds read/edit/execute/search/fetch/other, statuses DONE/COMPLETED completed, ERROR/FAILED failed, ACTIVE/RUNNING in_progress, otherwise pending. Result emits response snapshot unless ERROR and emits usage.
- [ ] Phase 6 handoff: backend `antigravity-agent`; keys `antigravityExecutable`, `antigravityArguments` (omit empty), `antigravityAdditionalArgs`; pass `--disable-slash-commands`, `--effort <e>`, `--add-dir <dir>` per image directory. Read-only sandbox `--sandbox --dangerously-skip-permissions`, workspace-write `--mode accept-edits --dangerously-skip-permissions`, full/unset `--dangerously-skip-permissions`. Manifest reasoning models: `gemini-4-neon`, `gemini-4-carbon`, `gemini-4-argon`, `gemini-4-hydrogen`, `gemini-3.8-flash`, `claude-opus-5-5`, `claude-sonnet-5-5`. Recheck the uncommitted Riela delta when committed.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| App-server | driver/codex/appserver.rs | NOT_STARTED | protocol, ordering |
| Translation | driver/codex/translate.rs | NOT_STARTED | flag matrix |
| Home | driver/codex/home.rs | NOT_STARTED | isolation |
| Publication | driver/codex/homeauth.rs | NOT_STARTED | nine-case matrix |
| Approvals/session | driver/codex/approvals.rs, session.rs | NOT_STARTED | cancellation, crash |
| Antigravity | driver/antigravity.rs | NOT_STARTED | argv, events |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| Codex | ACP connection and core driver contracts | Future implementation |
| Antigravity | Core driver and pricing contracts | Future implementation |
| Workflow adapter | This driver contract | Phase 6 handoff |

## Tasks

1. Implement app-server protocol and total translation; test handshake, flags, wire ordering and input bounds.
2. Implement private home provisioning and coordinated publication; execute all nine regression cases with failure injection and concurrent processes.
3. Implement approvals and session recovery; test every refusal/cancellation and ephemeral versus resumable crash.
4. Implement Antigravity, test argv, parsing, readiness, pricing and adapter handoff.
5. Verify formal traceability and owner-gated live checks before runtime sign-off.

## Completion Criteria

- [ ] All modules and tests above implemented; D12, D14, D15, D19, D20 and D21 enforced.
- [ ] `CARGO_TERM_QUIET=true cargo test`, `CARGO_TERM_QUIET=true cargo build`, and `CARGO_TERM_QUIET=true cargo clippy` pass in the future implementation workspace.
- [ ] Trace behavior against `formal/NokoSpec/Agents/CodexIsolatedResume.lean` (translation, links, isolation, coordination, durability, serialization, crashes and approval theorems) and `formal/NokoSpec/Agents/AgentDriverPolicy.lean` (dispatch, readiness, env, permissions and presets).
- [ ] Owner opt-in live gate in design section 8.2 items 2(a)-(c): `NOKO_TEST_LIVE_CODEX=1` under `kinko exec`; check resume without SQLite, vendor lock lifetime and skip-git behavior. Reopen storage design for owner approval if SQLite is needed; absent verified stable vendor coordination keep shared-writer publication disabled. Record results inline as specified there.

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; runtime implementation not started.  
**Blockers**: None for planning.

## Related Plans

- **Depends On**: `p1-acp-protocol.md`, `p2-aiagents-core-drivers.md`.
- **Next**: `p2-aiagents-agent-cli-embed.md` and Phase 6 adapter implementation.
