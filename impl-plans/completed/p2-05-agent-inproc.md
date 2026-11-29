# IMPL-02-CONT-v2 Wave 1: Dual-Stack ACP Agent, Unified v2 Settlement & Error Frames, and In-Process Host

**Plan ID**: `p2-05-agent-inproc`
**Status**: Completed
**Parent Umbrella**: `impl-plans/active/p2-aiagents-agent-cli-embed.md`
**Depends On**: `[]` (`p2-01-workspace-core-contracts` and `p2-02-routing-policy` are already landed in HEAD)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1 item 3, 2.2, 2.5, 5.1, 5.5, 7.2, 8.1 item 3); `formal/NokoSpec/Protocol/AcpStateMachine.lean`; `formal/NokoSpec/Agents/AgentDriverPolicy.lean`

---

## 1. Intent, Context, and Ownership

Complete the vendor-agnostic dual-stack ACP v1/v2 `Agent`, `StreamBridge`, connection-bounded `PermissionBridge` (`crates/ai-agents/noko-ai-agents/src/agent/`), and embeddable `inproc::Host` with `CancellingClientHandler` (`crates/ai-agents/noko-ai-agents/src/inproc/`). Current HEAD already implements the core host, `CancellingClientHandler`, `StreamBridge`, `PermissionBridge`, and 13 integration tests in `tests/agent_inproc.rs` (990 lines). This plan completes the remaining contracts:

1. **Unified v2 turn outcome classification, tool-call settlement, and embedded error frame (`IMPL02-CONT-P205-V2-ERROR-STOP-REASON`, `IMPL02-DES-P205-CANCEL-SETTLEMENT`)**: Fix `Agent::run_turn` (`src/agent/session.rs:466-480`) and `map_error` (`src/agent/session.rs:76-89`) so one v2 outcome drives both `StreamBridge::settle` and `state_update(idle)`, preserving structured `AgentError`/`CodexError` codes and omitting `_meta` on error/cancel while preserving v1 behavior unchanged.
2. **Remaining session lifecycle & concurrency contracts**: Concurrent v1 `session/prompt` rejection (`-32600`), idempotent `session/close` / `session/delete` (keeping closed sessions listed/resumable; v2 close waiting for active turn cancellation + final updates + `state_update(idle, cancelled)`), `session/list` `cwd` filter + opaque base64 cursor pagination (`noko_acp::types::shared::{encode_list_cursor, decode_list_cursor}`), and `session/resume` with v2 `replayFrom: {"type":"start"}`.
3. **Standard Cargo multi-file test split under `< 1000` lines**: Replace the 990-line `tests/agent_inproc.rs` with `tests/agent_inproc/main.rs` + focused submodules (deleting `tests/agent_inproc.rs`) so `--test agent_inproc` remains intact and every `.rs` file stays strictly `< 1000` lines under `noko-archtest`.

Runs in parallel with `p2-09-codex-driver` in Wave 1 with strictly disjoint source `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/agent`, `crates/ai-agents/noko-ai-agents/src/inproc`, `crates/ai-agents/noko-ai-agents/tests/agent_inproc.rs`, `crates/ai-agents/noko-ai-agents/tests/agent_inproc`, `impl-plans/active/p2-05-agent-inproc.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `crates/sdk/noko-acp/*`, `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/core/`, `src/driver/`, `src/utilities/`, `src/cli/`, `bins/`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT import any `driver::*` module from `src/agent/` or `src/inproc/` (acyclic layering rule in `design-aiagents-acp.md` §1.1).
- Do NOT change v1 `session/prompt` error/cancel/success wire behavior, existing tool-call monotonicity/ordering, or `inproc::Host` non-auto-close semantics.
- Do NOT call `std::env::*` anywhere under `src/`; keep every `.rs` file strictly `< 1000` lines; do NOT use worktrees, branch switches, or concurrent git commands.
- Perform fresh reads before editing any file, verify pre/post changes cleanly, and edit only this plan's Progress Log.

---

## 2. Repository Patterns to Follow

- `noko_acp::types::v2::V2StateUpdate` (`state`, `stop_reason`, `error: Option<Value>`, `extra_fields`): `crates/sdk/noko-acp/src/types/v2.rs:55-65`.
- `noko_acp::wire::AcpError` (`code: i64`, `message: String`, `data: Option<Value>`): `crates/sdk/noko-acp/src/wire.rs:108-123`.
- `noko_acp::types::shared::{encode_list_cursor, decode_list_cursor}`: `crates/sdk/noko-acp/src/types/shared.rs:185-207`.
- `noko_acp::client::V2TurnTracker` (`final_idle` retention): `crates/sdk/noko-acp/src/client.rs:308-355`.
- `noko_acp::server::{Server, V1Agent, V2Agent, turn::TurnCoordinator}`: `crates/sdk/noko-acp/src/server/{router,turn}.rs`.
- Existing agent/host code: `crates/ai-agents/noko-ai-agents/src/agent/{mod,session,stream,permission}.rs` and `crates/ai-agents/noko-ai-agents/src/inproc/{mod,handler}.rs`.

---

## 3. Deliverables and Pinned Contracts

### 3.1 Structured Error Mapping & Unified v2 Turn Outcome (`src/agent/session.rs`)

- **`map_error(error: AgentError) -> AcpError`**:
  - `AgentError::Cancelled` -> `-32800` (`ErrorCode::RequestCancelled`).
  - `AgentError::InvalidParams(m)` | `AgentError::UnsupportedProtocolVersion(m)` | `AgentError::Codex(CodexError::InvalidParams(m))` -> `-32602` (`ErrorCode::InvalidParams`).
  - `AgentError::Codex(CodexError::AuthFileNotFound(p))` -> `-32602` (`ErrorCode::InvalidParams`, preserving non-secret message).
  - `AgentError::UnsupportedCapability { code, message }` | `AgentError::Protocol { code, message }` | `AgentError::Transport { code, message, .. }` | `AgentError::Codex(CodexError::Protocol { code, message })` -> `AcpError { code, message, data: None }`.
  - `AgentError::Codex(CodexError::Transport(m))` -> `AcpError { code: -32012, message: m, data: None }`.
  - `AgentError::Codex(CodexError::EphemeralDead)` -> `AcpError { code: -32012, message: "session process exited".into(), data: None }`.
  - All other errors -> `-32603` (`ErrorCode::InternalError`).
- **Unified v2 Turn Outcome Classification, Settlement, and Idle Frame (`Agent::run_turn`)**:
  - Preserve v1 (`v2 == false`) behavior unchanged (`bridge.settle(result.is_ok()).await?;`, return `result`).
  - On v2 (`v2 == true`), classify ONE terminal outcome **BEFORE** calling `StreamBridge::settle`:
    1. **Cancellation** (highest precedence): `turn_cancel.is_cancelled()` OR `matches!(&result, Err(AgentError::Cancelled))` OR `matches!(&result, Ok(r) if r.stop_reason == "cancelled")`. Note: BOTH errors raised while aborting cancelled work AND `Ok` results carrying `stop_reason == "cancelled"` or returning after `turn_cancel` fired classify strictly as Cancellation (never CleanCompletion and never Failure).
    2. **CleanCompletion**: `Ok(r)` where NOT cancelled (`!turn_cancel.is_cancelled()` and `r.stop_reason != "cancelled"`).
    3. **Failure**: `Err(err)` where `!turn_cancel.is_cancelled()`.
  - Drive BOTH `StreamBridge::settle` AND `state_update(idle)` from that single classified outcome, emitting all settlement `tool_call_update` frames strictly **BEFORE** `state_update(idle)`:
    - `CleanCompletion(r)`: `bridge.settle(true)` (open tools settle as `"completed"`), then emit `session/update` with `update = { "sessionUpdate": "state_update", "state": "idle", "stopReason": r.stop_reason, "_meta": { "io.github.tacogips/agentGateway": ResultMeta } }` (NO `"error"` key).
    - `Cancelled`: `bridge.settle(false)` (open tools settle as `"failed"`), then emit `session/update` with `update = { "sessionUpdate": "state_update", "state": "idle", "stopReason": "cancelled" }` (omit BOTH `"error"` AND `"_meta"`).
    - `Failure(err)`: `bridge.settle(false)` (open tools settle as `"failed"`), then emit `session/update` with `update = { "sessionUpdate": "state_update", "state": "idle", "stopReason": "error", "error": serde_json::to_value(map_error(err)) }` (omit `"_meta"` completely; NEVER emit `"_meta": {"io.github.tacogips/agentGateway": null}`).
  - Retain `ResultMeta` fields (`vendor`, `model`, `resultText`, `vendorSessionId`, `usage`) and preserve `Agent::close` returning unwrapped `AgentError::Codex(CodexError::HomeKept { .. })`.

### 3.2 Remaining Session Lifecycle Contracts (`src/agent/session.rs`, `src/agent/mod.rs`)

Split helper logic into a submodule under `src/agent/` if `session.rs` approaches ~750 lines (every `.rs` file MUST remain strictly `< 1000` lines):
- **Concurrent v1 `session/prompt` rejection**: Reject a second overlapping v1 `session/prompt` on the same session immediately with `-32600` (`ErrorCode::InvalidRequest`) instead of queuing behind the session mutex.
- **Idempotent `session/close` and `session/delete`**:
  - Unknown or already-closed `sessionId` returns `{}` (idempotent).
  - `session/close` marks session inactive (retaining it for `session/list` and `session/resume`): on v1 cancels any in-flight prompt, closes idle executor, and replies `{}` immediately; on v2 drops held prompts (`-32800`), cancels active foreground turn, awaits active turn completion (final updates + `state_update(idle, cancelled)`), closes executor, and replies `{}`.
  - `session/delete` executes the same version-appropriate close sequence and permanently removes the session record (idempotent `{}`).
- **`session/list` filtering & pagination**: Filter by exact normalized `cwd` when supplied; sort by `updatedAt` desc then `sessionId` asc; paginate 50 entries/page using `noko_acp::types::shared::{encode_list_cursor, decode_list_cursor}` (malformed/invalid cursor -> `-32602`).
- **`session/resume` & v2 `replayFrom`**:
  - Reattaches an existing closed/active session (preserving `sessionId` and config/history); unknown session -> `-32002`.
  - On v2, validate optional `replayFrom` (accept `{"type":"start"}`; reject unsupported types with `-32602`): when `"start"`, synchronously emit retained messages + `replay_complete`, followed by current `state_update` and `session_info_update` before responding.

### 3.3 Multi-File Integration Test Target (`crates/ai-agents/noko-ai-agents/tests/agent_inproc/`)

- Delete `crates/ai-agents/noko-ai-agents/tests/agent_inproc.rs` and replace it with a standard Cargo multi-file integration test target `crates/ai-agents/noko-ai-agents/tests/agent_inproc/main.rs` declaring focused submodules (e.g., `mod common; mod lifecycle; mod permissions; mod shutdown; mod v2_errors;`) so `--test agent_inproc` executes all existing 13 tests plus all new regressions while keeping every `.rs` file well below 1000 lines (target `< 400` lines per file).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Calling `bridge.settle(result.is_ok())` before classifying v2 cancellation marks pending tools `"completed"` on a cancelled-`Ok` turn right before `state_update(idle, cancelled)`; ALWAYS classify the single v2 outcome first and drive both `settle` and `state_update(idle)` from it.
  - Emitting `"_meta": { "io.github.tacogips/agentGateway": null }` on error or cancellation breaks clean v2 idle frames; omit `_meta` entirely unless `CleanCompletion`.
  - Keeping BOTH `tests/agent_inproc.rs` AND `tests/agent_inproc/main.rs` causes Cargo to fail with a duplicate `agent_inproc` target; delete `tests/agent_inproc.rs` when creating `tests/agent_inproc/main.rs`.
  - Waiting on `entry.session.lock().await` before checking v1 busy state queues concurrent v1 prompts instead of rejecting with `-32600`; check/set a v1 in-flight flag before awaiting the session lock.
- **Required Test Cases (`crates/ai-agents/noko-ai-agents/tests/agent_inproc/*.rs`)**:
  - Retain ALL 13 existing regressions (v1 `session/list` capability, v2 `session/delete` capability, `HomeKept` preservation & zero-budget precedence, two-session silent-peer permission overlap, all 3 embedded `ClientHandler` shutdown drop-guard cases, v2 MCP + `set_config_option`, FIFO held prompts, `StreamBridge` scoping/dedup/usage gating).
  - **v2 unified settlement & embedded error frame regressions (`v2_errors.rs`)**:
    1. Non-cancellation driver error (`AgentError::Protocol { code: -32010, message }`, `AgentError::Codex(CodexError::Transport(_))`, `AgentError::InvalidParams(_)`) with an open pending tool call -> emits `tool_call_update(status: "failed")` strictly BEFORE `state_update(idle, stopReason: "error", error: { code, message })` preserving exact code (`-32010`, `-32012`, `-32602`) and omitting `_meta`; `V2TurnTracker::final_idle()` captures `error` intact.
    2. Cancelled-`Ok` form A: mock v2 driver leaves a tool call pending and returns `Ok(TurnResult { stop_reason: "cancelled", .. })` -> emits `tool_call_update(status: "failed")` strictly BEFORE `state_update(idle, stopReason: "cancelled")` with both `error` and `_meta` absent.
    3. Cancelled-`Ok` form B: `session/cancel` cancels `turn_cancel` while a tool call is pending and mock still returns `Ok(TurnResult { stop_reason: "end_turn", .. })` -> emits `tool_call_update(status: "failed")` strictly BEFORE `state_update(idle, stopReason: "cancelled")` with both `error` and `_meta` absent.
    4. Abort-error cancellation: `session/cancel` fires and aborted driver returns `Err(AgentError::Transport { code: -32010, .. })` with pending tool call -> emits `tool_call_update(status: "failed")` strictly BEFORE `state_update(idle, stopReason: "cancelled")` with both `error` and `_meta` absent.
    5. Clean completion control with pending tool call -> emits `tool_call_update(status: "completed")` strictly BEFORE `state_update(idle, stopReason: "end_turn", _meta: ...)` with `error` absent.
    6. v1 error/cancel/success control -> v1 RPC error propagation and v1 `stopReason` remain unchanged.
  - **Remaining lifecycle & permission regressions (`lifecycle.rs`, `permissions.rs`)**:
    - Stream-before-permission wire order -> `session/update` arrives strictly before `session/request_permission`.
    - Healthy multi-session overlapping permission reuse -> responsive peer serves sequential and overlapping two-session permission prompts without setting `permission_abandoned`.
    - Concurrent v1 `session/prompt` on same session -> second call rejected with `-32600`.
    - `session/close` / `session/delete` idempotency -> unknown/already-closed succeed `{}`; closed session remains listed and resumable; deleted session is removed; v2 `session/close` waits for active turn `state_update(idle, cancelled)`.
    - `session/list` `cwd` filter & cursor pagination -> invalid cursor yields `-32602`; valid cursor paginates deterministically.
    - `session/resume` & v2 `replayFrom: {"type":"start"}` -> emits retained history + `replay_complete` + `state_update` + `session_info_update`; unsupported `replayFrom` yields `-32602`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/agent/*.rs crates/ai-agents/noko-ai-agents/src/inproc/*.rs crates/ai-agents/noko-ai-agents/tests/agent_inproc/*.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test agent_inproc --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test agent_inproc --locked`

### Completion Criteria

- [x] `src/agent/` and `src/inproc/` implement unified v2 outcome classification/settlement/embedded-error rendering, structured `map_error`, and all session lifecycle contracts with zero `driver::*` imports, zero edits to `noko-acp`, zero `std::env` calls, and every `.rs` file `< 1000` lines.
- [x] `tests/agent_inproc.rs` is migrated to `tests/agent_inproc/main.rs` + submodules (every file `< 1000` lines, `--test agent_inproc` preserved), and all existing 13 tests plus all new v2 error/cancelled-Ok/lifecycle/permission regressions pass under `--locked`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 3 parallel child plan authored for `IMPL-02`).
- **Notes**: Depends on `p2-01-workspace-core-contracts` and `p2-02-routing-policy`; disjoint from Wave 3 siblings `p2-06`, `p2-07`, `p2-08`, `p2-09`.

### Session: 2026-11-29 — implementation in progress
- **Status**: In Progress. Added initial dual-stack agent, permission and stream bridges, embedded host, cancellation-aware callbacks, and focused integration tests.
- **Remaining**: Complete and verify the pinned session configuration, v2 admission and stream contracts, two-session permission behavior, and embedded shutdown/read-loop regressions. The implementation is not accepted or complete.
- **Evidence**: Per-edit intentions and snapshots are in `tmp/impl-02-p2-aiagents/p2-05-agent-inproc/`. Offline library compilation was reported successful in `agent-check-attempt-07.log`.
- **Scoped verification**: Final source `rustfmt`, offline locked Clippy, and offline locked nextest exited 0; nextest ran 5 tests, all passed. Complete logs: `tmp/impl-02-p2-aiagents/p2-05-agent-inproc/check-agent-{fmt,clippy,nextest}-02.log`. These tests do not yet establish all required regressions.

### Session: 2026-11-29 — continuation 1
- Corrected host shutdown ordering and zero-budget polling; scoped permission tool IDs and active cancellation registration.
- Added host callback, permission shutdown, configuration, admission, MCP and zero-budget tests. Scoped rustfmt, offline locked Clippy, and nextest exited 0; nextest passed 9 tests. Logs: `tmp/impl-02-p2-aiagents/p2-05-agent-inproc/check-agent-{fmt,clippy,nextest}-04.log`.
- **Remaining**: Host-level elicitation read-loop and HomeKept versus expired-budget precedence regressions, plus complete held-prompt, stream and permission behavioral coverage. Completion criteria remain unchecked.

### Session: 2026-11-29 — continuation 2
- Preserved terminal tool status on later updates and woke held v2 admissions during close. Added host elicitation shutdown, zero-budget HomeKept precedence, held FIFO and stream bridge regressions.
- Scoped rustfmt, offline locked Clippy and nextest exited 0; all 13 integration tests passed. Logs: `tmp/impl-02-p2-aiagents/p2-05-agent-inproc/check-agent-{fmt,clippy,nextest}-06.log`.
- **Remaining**: Verify all pinned contracts and missing cases, including healthy overlapping permission reuse, stream-before-permission ordering, plan ID scoping and tool settlement. Completion criteria remain unchecked.

### Session: 2026-11-29 — further implementation
- Enforced absolute cwd for new sessions and suppressed updates after terminal tool status. Added cwd, terminal status, plan ID and tool settlement assertions.
- Scoped rustfmt, offline locked Clippy and nextest exited 0; 13 tests passed. Logs: `tmp/impl-02-p2-aiagents/p2-05-agent-inproc/check-agent-{fmt,clippy,nextest}-07.log`.
- **Remaining**: Session close/delete/resume/list semantics, concurrent v1 prompt rejection, v2 replay, healthy permission reuse and stream-before-permission regressions remain incomplete. The test file is 990 lines; additional test organization requires an authorized test path while preserving the less-than-1000-line limit. Completion criteria remain unchecked.

### Session: 2026-11-29 — Step 4 plan normalization (`IMPL-02-CONT-v2`)
- **Status**: Ready (Wave 1 parallel with `p2-09-codex-driver`).
- **Notes**: Normalized against accepted `design-docs/specs/design-aiagents-acp.md` §§5.5 and 8.1 (`IMPL02-CONT-P205-V2-ERROR-STOP-REASON`, `IMPL02-DES-P205-CANCEL-SETTLEMENT`), added `crates/ai-agents/noko-ai-agents/tests/agent_inproc` to `writePaths` for standard Cargo multi-file test split keeping `--test agent_inproc` intact and every file `< 1000` lines, and pinned structured `map_error`, unified v2 settlement/idle classification, and all missing lifecycle/permission/v2-error regressions.

### Session: 2026-11-29 — IMPL-02-CONT-v2 implementation
- Implemented structured v2 errors and unified settlement, session lifecycle handling, retained replay, and the multi-file integration test target. Added outcome, lifecycle, concurrency, and permission regressions.
- Preliminary scoped format and Clippy checks passed; nextest passed 22 tests. Logs are under `tmp/impl-02-cont-v2-p2-aiagents/p2-05-agent-inproc/final-*-01.log`. Subsequent self-check corrections require a fresh final run.
- Formal review and any review-dependent completion record remain downstream.
- Final-source scoped rustfmt exited 0 and nextest passed 23 tests; logs: `final-fmt-02.log` and `final-nextest-02.log` in the evidence directory above. Scoped Clippy exited 101 on `src/driver/codex/homeauth.rs:182` (`collapsible_if`), a concurrent sibling-owned change; log: `final-clippy-02.log`. Rerun after the sibling correction. Completion criteria remain unchecked pending that gate and review.
- Self-check corrected replay message and tool identity across turns and close/resume, added a multi-turn regression, and addressed terminal admission failure cleanup. Current scoped rustfmt exited 0 and nextest passed 24 tests (`final-fmt-03.log`, `final-nextest-03.log`). Clippy exited 101 on the sibling-owned `src/driver/codex/homeauth.rs:284` (`collapsible_if`); `final-clippy-03.log` contains the complete output. Rerun after the sibling resolves the warning.
- Continuation: scoped rustfmt exited 0 and nextest passed 24 tests (`continuation-fmt-01.log`, `continuation-nextest-01.log`). Clippy exited 101 on sibling-owned `src/driver/codex/homeauth.rs:289` and `:355`; see `continuation-clippy-01.log`. The Clippy criterion remains open until the sibling changes pass the scoped gate.
- Continuation 2: all three scoped verification commands exited 0; nextest passed 24 tests. Complete logs: `continuation-fmt-02.log`, `continuation-clippy-02.log`, and `continuation-nextest-02.log` in the evidence directory above. Implementation verification is complete; formal review and its completion record remain downstream.
- Adversarial review repairs: P205-ADV-001 orders cancellation admission before active-token cancellation; P205-ADV-002 preserves nonempty vendor session IDs across clean turns and resume; P205-ADV-003 rejects configuration mutations on inactive sessions. Added three regressions. Scoped rustfmt and Clippy exited 0; nextest passed 27 tests. Complete logs: `adv-fmt-01.log`, `adv-clippy-01.log`, `adv-nextest-01.log` in the evidence directory above. Independent re-review remains pending.

### Session: 2026-11-29 — Step 8 completion alignment (`IMPL-02-CONT-v2`)
- **Status**: Completed. Accepted through test-integrity, adversarial, and combined-tree integration review (`wave-009`; full-workspace verification logs in `tmp/impl-02-cont-v2-p2-aiagents/reconcile-wave-009/{fmt-workspace,clippy-workspace,nextest-workspace,nextest-noko-archtest}.log`). Ready for archive to `impl-plans/completed/p2-05-agent-inproc.md`.
