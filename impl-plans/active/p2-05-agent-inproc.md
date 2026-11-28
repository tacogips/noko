# IMPL-02 Wave 3: Dual-Stack ACP Agent, Bridges, and In-Process Host

**Plan ID**: `p2-05-agent-inproc`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p2-aiagents-agent-cli-embed.md`
**Depends On**: `p2-01-workspace-core-contracts`, `p2-02-routing-policy`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1 item 3, 5.1, 5.5, 7.2, 8.1 item 3); `formal/NokoSpec/Protocol/AcpStateMachine.lean`; `formal/NokoSpec/Agents/AgentDriverPolicy.lean`

---

## 1. Intent, Context, and Ownership

Implement the vendor-agnostic dual-stack ACP v1/v2 `Agent`, `StreamBridge`, connection-bounded `PermissionBridge` (`src/agent/`), and the embeddable `inproc::Host` with `CancellingClientHandler` and shared-budget 4-step `Host::close(timeout)` (`src/inproc/`) inside `crates/ai-agents/noko-ai-agents`. Depends ONLY on `core`, `routing::mcp` (`validate_mcp_servers`), `executor` (`Arc<dyn Executor>`, never importing any vendor driver), and landed `noko-acp` (zero edits to `noko-acp`). Runs in parallel with `p2-06`, `p2-07`, `p2-08`, and `p2-09` in Wave 3 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/agent`, `crates/ai-agents/noko-ai-agents/src/inproc`, `crates/ai-agents/noko-ai-agents/tests/agent_inproc.rs`, `impl-plans/active/p2-05-agent-inproc.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `crates/sdk/noko-acp/*`, `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/core/`, `src/driver/`, or sibling Wave 2 modules.
- Do NOT import any `driver::*` module from `src/agent/` or `src/inproc/` (acyclic layering rule in `design-aiagents-acp.md` §1.1).
- Do NOT auto-close `MemoryPipe` on turn completion or turn error; keep `host_shutdown` uncancelled until `Host::close` is invoked.
- Do NOT call `std::env::*` anywhere under `src/`; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- `noko_acp::server::{Server, V1Agent, V2Agent, AgentConn}` and `TurnCoordinator`: `crates/sdk/noko-acp/src/server/{router,turn}.rs`.
- `noko_acp::conn::Conn` (`call`, `notify`, `close` polling semantics, `pending` map): `crates/sdk/noko-acp/src/conn.rs:131-193,223-292`.
- `noko_acp::client::{Client, ClientHandler, UpdateHub, V2TurnTracker}` (inline `on_session_update_v1/v2` and fresh-token `elicitation/complete`): `crates/sdk/noko-acp/src/client.rs:34-198,301-355`.
- `noko_acp::in_process::InProcess`: `crates/sdk/noko-acp/src/in_process.rs:13-41`.

---

## 3. Deliverables and Pinned Contracts

### 3.1 Dual-Stack ACP `Agent` and Bridges (`crates/ai-agents/noko-ai-agents/src/agent/`)

Split across `mod.rs`, `session.rs`, `stream.rs`, `permission.rs`:
- Wire metadata constants confined to `agent`: `V1_META_KEY = "agentGateway"`, `V2_META_KEY = "io.github.tacogips/agentGateway"`.
- `pub struct AgentConfig { pub default_vendor: Vendor, pub default_config: SessionConfig, pub permission_cancel_grace: Duration /* default 250ms */ }`.
- `pub struct Agent`:
  - `pub fn new(executor: Arc<dyn Executor>, clock: Arc<dyn Clock>, config: AgentConfig) -> Arc<Self>`
  - `pub fn attach_conn(&self, conn: noko_acp::conn::Conn)`: sets a `tokio::sync::watch::Sender<Option<ConnState>>` gate awaited before any outbound notification/call so pre-buffered stdio frames on multi-threaded runtimes never race attachment.
  - Implements BOTH `noko_acp::server::V1Agent` and `noko_acp::server::V2Agent` over one `tokio::sync::Mutex<SessionTable>`:
    - `initialize`: v1 MUST advertise `agentCapabilities.sessionCapabilities.list` (non-null/true) and v2 MUST advertise `agentCapabilities.session.delete` (non-null/true) so `noko_acp::server::Server` (`crates/sdk/noko-acp/src/server/router.rs:174-175`) admits v1 `session/list` and v2 `session/delete`.
    - `session/new`: extracts `_meta.<key>.vendorSessionId` and `_meta.permissionMode`, parses `mcpServers`, calls `crate::routing::mcp::validate_mcp_servers(AcpMcpMode::V1 | AcpMcpMode::V2, vendor, &servers)` to validate (v1 silently ignores non-MCP vendors; v2 rejects non-MCP vendors, relative `command`, duplicate names, or non-stdio types with `-32602`), and populates `SessionConfig.mcp_servers`.
    - Supports `session/prompt` (v1 blocking; v2 atomic admission via `noko_acp::server::turn::TurnCoordinator` honoring FIFO held queue, `idempotencyKey`, `cancel_before_insert` -> `-32800`, and `cancel_after_insert` -> settled `messageId` once), `session/cancel`, `session/close`, `session/delete`, `session/list`, `session/resume`, and `session/set_config_option`.
    - `pub async fn close(&self) -> Result<(), AgentError>`: cancels all active turn tokens, closes every open vendor `Session`, and propagates any `CodexError::HomeKept` **unwrapped** (never converting it into a generic string or discarding it behind another error).
    - `pub fn is_permission_abandoned(&self) -> bool`: reports connection taint state for owner teardown.
- `StreamBridge` (`stream.rs`):
  - Scopes tool call and plan IDs per turn (`t<n>-<id>`), deduplicates growing `ResponseSnapshot` against emitted `TextDelta`s, enforces monotonic `ToolCallStatus` rank (`pending -> in_progress -> completed|failed`), settles all open tool calls at turn end, and emits `usage_update` ONLY when BOTH context `used` and attributed window `size` are known.
  - Sends `"session/update"` via `conn.notify(...)` on `Conn`'s single FIFO writer channel.
- `PermissionBridge` (`permission.rs`, implementing `ClientHandle` per session/turn):
  - **Connection-wide single-slot admission gate** (owned per attached `Conn` inside `ConnState`):
    - `permission_slot: Arc<tokio::sync::Semaphore>` (capacity **`1`**) paired with `permission_abandoned: Arc<AtomicBool>` (`false` initially).
    - If session `PermissionMode::None` -> returns `PermissionDecision::Cancelled` immediately without touching `permission_slot` or `Conn`.
    - Before calling `conn.call("session/request_permission", ...)`, acquires `permission_slot` raced against caller `cancel.cancelled()` (`tokio::select!`):
      - If `cancel` fires while waiting on `permission_slot` -> immediately returns `PermissionDecision::Cancelled` (zero RPC enqueued, zero `Conn.pending` entry).
      - Immediately AFTER acquiring `permission_slot` and BEFORE calling `conn.call`, checks `permission_abandoned.load(Ordering::Acquire)`: if `true`, flushes preceding stream updates, drops permit immediately with ZERO `conn.call`, and returns `PermissionDecision::Cancelled`.
      - If `false`: flushes preceding stream updates (guaranteeing strict stream-before-permission wire order on `Conn`'s single FIFO writer), brackets v2 with `requires_action` before call and `running` after, and invokes `conn.call(&req_cancel, "session/request_permission", params)` while holding `permission_slot`.
    - **Responsive reply / post-cancel timely reply**: `conn.call` finishes (removing entry from `Conn.pending`), `permission_abandoned` stays `false`, post-cancel approvals are ignored (always returning `Cancelled`), and `permission_slot` is released so other sessions proceed.
    - **Silent-peer grace expiry**: when caller `cancel` triggers, cancels `req_cancel` (sending `$/cancel_request`) and races `conn.call` against `clock.sleep(permission_cancel_grace)`. If grace expires without peer reply:
      1. Drop the `conn.call` future (at most **1** unresolved sender in `Conn.pending`).
      2. Execute `permission_abandoned.store(true, Ordering::Release)` **BEFORE** dropping/releasing `permission_slot`.
      3. Return `PermissionDecision::Cancelled` (allowing turn settlement and v2 `state_update(idle, cancelled)` without auto-closing the pipe). Queued waiters wake, observe `permission_abandoned == true`, drop the permit with zero `conn.call`, and settle to `Cancelled`.

### 3.2 In-Process Host & `CancellingClientHandler` (`crates/ai-agents/noko-ai-agents/src/inproc/`)

Split across `mod.rs`, `handler.rs`:
- `pub struct HostOptions { pub env: EnvMap, pub agent_config: AgentConfig, pub pipe_capacity: usize, pub clock: Arc<dyn Clock>, pub decorator: Option<Arc<dyn noko_acp::transport::TransportDecorator>> }` (requires explicit `EnvMap`; FFI/builder seam `try_with_optional_env(Option<EnvMap>)` returns `Err(AgentError::EnvNotProvided)` on `None`, accepting `Some(EnvMap::new())`).
- `CancellingClientHandler` (`handler.rs`):
  - Holds `inner: Arc<dyn noko_acp::client::ClientHandler>` and `host_shutdown: CancellationToken`.
  - `on_session_update_v1(&self, update)`: `tokio::select! { biased; () = self.host_shutdown.cancelled() => {}, () = self.inner.on_session_update_v1(update) => {} }` (preserves exact callback-before-subscriber order when `host_shutdown` is uncancelled; immediately drops pending update callback on shutdown).
  - `on_session_update_v2(&self, update)`: same `tokio::select!` against `self.host_shutdown.cancelled()`.
  - `handle_request(&self, cancel, method, params)`: `tokio::select! { biased; () = cancel.cancelled() => cancelled_reply(method), () = self.host_shutdown.cancelled() => cancelled_reply(method), res = self.inner.handle_request(cancel.clone(), method, params) => res }` (covers BOTH SDK per-request `cancel` AND `host_shutdown` for enabled v2 `elicitation/complete`'s fresh unlinked token!).
- `pub struct Host`:
  - `pub fn new(executor: Arc<dyn Executor>, handler: Arc<dyn noko_acp::client::ClientHandler>, options: HostOptions) -> Self`: wraps `handler` in `CancellingClientHandler`, pairs `Server` and `Client` via `InProcess::new`, and calls `agent.attach_conn(inproc.agent.conn.clone())` immediately.
  - `pub fn client(&self) -> &noko_acp::client::Client`
  - `pub async fn close(&self, timeout: Duration) -> Result<(), AgentError>` (idempotent via internal `Mutex`/state):
    - Records shared `deadline = clock.now() + timeout`, immediately triggers `host_shutdown.cancel()`.
    - Runs strictly in 4 ordered steps bounded by `remaining = deadline.saturating_duration_since(clock.now())`:
      1. `agent.close()` (captures any unwrapped `CodexError::HomeKept`; if `agent.is_permission_abandoned()` or step 1 hits budget, initiates `server_conn.close()`).
      2. `client.close()` (**ALWAYS polled at least once** even if `remaining == 0`, so `Conn::close` executes `self.0.closed.cancel()` unconditionally!).
      3. Await server connection exit then `server_conn.close()` (**ALWAYS polled at least once** even if `remaining == 0`).
      4. Await client read-loop/teardown completion within remaining budget.
    - **Return precedence**: unwrapped `CodexError::HomeKept` from step 1 ALWAYS wins over any close timeout; otherwise returns `Ok(())` if all 4 steps complete within `timeout` or `Err(AgentError::CloseTimeout)` if budget expired.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Checking `permission_abandoned` BEFORE acquiring `permission_slot` lets two overlapping sessions both pass and leave 2 abandoned entries in `Conn.pending`. You MUST acquire `permission_slot` first, check `permission_abandoned`, and on grace expiry store `permission_abandoned = true` BEFORE releasing `permission_slot`.
  - `noko_acp::conn::Conn::close()` is an `async fn` that only runs `self.0.closed.cancel()` when polled! Skipping `client.close()` or `server_conn.close()` when `remaining == 0` leaves `Conn` uncancelled. Poll each close future at least once before returning on budget expiry.
  - `ClientIngress::on_notify` runs `on_session_update_v1/v2` with NO token and `elicitation/complete` with `CancellationToken::new()`; racing ONLY `handle_request` against `cancel` hangs `Host::close`. `CancellingClientHandler` MUST race ALL three callbacks against `host_shutdown`.
  - Wrapping `CodexError::HomeKept` into `AgentError::Internal(err.to_string())` breaks the unwrapped `HomeKept` contract; preserve `AgentError::Codex(CodexError::HomeKept { .. })` verbatim.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/agent_inproc.rs`)**:
  - Dual-stack v1 & v2 negotiation, `initialize` capability advertisement admitting v1 `session/list` and v2 `session/delete` through `noko_acp::server::Server`, `session/new` metadata (`agentGateway` vs `io.github.tacogips/agentGateway`), v1/v2 `session/new` `mcpServers` pass-through (v1 ignores non-MCP vendors; v2 rejects non-MCP vendors, relative paths, and duplicate names with `-32602`; valid stdio servers reach `SessionConfig.mcp_servers`), v2 held-prompt FIFO & idempotency, `StreamBridge` `t<n>-` scoping, monotonic status, `usage_update` gating.
  - Stream-before-permission FIFO barrier -> `session/update` arrives strictly before `session/request_permission`.
  - **Two-session overlapping silent-peer regression** -> two sessions on one initialized connection request permission concurrently against a silent peer; only 1 RPC is sent on wire while session 2 waits on `permission_slot`; cancelling waiter settles immediately with 0 RPCs; expiring active slot's grace sets `permission_abandoned = true` before release so queued waiter observes abandonment and settles to `Cancelled` with strictly `<= 1` abandoned sender in `Conn.pending`; sequential repeated turns also send 0 RPCs; late approvals never grant cancelled turns; owner `conn.close()` drains cleanly.
  - **Multi-session healthy-reuse control** -> responsive peer handles sequential and overlapping two-session permission turns without setting `permission_abandoned`.
  - **Embedded `ClientHandler` shutdown regressions (all 3 callback paths with drop-guard + read-loop exit assertions)**:
    1. Cancellation-ignoring `session/request_permission` future (`pending()`) -> drop guard fires, client/server loops exit within `Host::close(timeout)`, unwrapped `CodexError::HomeKept` propagates when scripted on close.
    2. Inline `on_session_update_v1` and `on_session_update_v2` futures (`pending()`) -> drop guard fires on `Host::close`, loops exit cleanly; healthy control preserves callback-before-subscriber wire order.
    3. Enabled v2 `elicitation/complete` future (`pending()`) ignoring fresh unlinked token -> drop guard fires on `Host::close`, loops exit cleanly.
  - `Host::close` 4-step ordering, idempotency on repeated close, zero-budget close still polling both ACP closes, and `CloseTimeout` vs unwrapped `HomeKept` precedence.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/agent/*.rs crates/ai-agents/noko-ai-agents/src/inproc/*.rs crates/ai-agents/noko-ai-agents/tests/agent_inproc.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test agent_inproc --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test agent_inproc --locked`

### Completion Criteria

- [ ] `src/agent/` and `src/inproc/` implement all pinned contracts with zero `driver::*` imports, zero edits to `noko-acp`, zero `std::env` calls, and every `.rs` file `< 1000` lines.
- [ ] All unit and integration regressions (including two-session overlap, all 3 embedded callback drop-guard cases, and unwrapped `HomeKept`) pass in `tests/agent_inproc.rs` under `--locked`.
- [ ] All 3 verification commands exit `0`; Progress Log updated below.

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
