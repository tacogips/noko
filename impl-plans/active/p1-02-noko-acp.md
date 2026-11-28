# IMPL-01 Wave 2: crates/sdk/noko-acp Implementation Plan

**Plan ID**: `p1-02-noko-acp`
**Status**: In Progress (Wave 2 — Parallelizable with `p1-03-noko-tool-kit`)
**Parent Umbrella**: `impl-plans/active/p1-acp-protocol.md`
**Depends On**: `p1-01-workspace-sdk-scaffold`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1–1.2, 2, 6, 7.2, 8.1); `design-docs/specs/decisions.md` (`D12`, `D14`, `D15`, `D19`, `D20`, `D21`); `formal/NokoSpec/Protocol/{AcpWire,AcpStateMachine}.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/sdk/noko-acp`, the Layer 1 Agent Client Protocol crate providing NDJSON JSON-RPC 2.0 wire framing, `StreamTransport` and `MemoryPipe` transports, bidirectional `Conn`, three-state `Patch<T>`, separate v1 (1.35.0) and v2 (2.0.0-beta.4 Preview) wire schemas with open vocabularies, dual-stack version-negotiating `Server`, `Client` (`ClientHandler`, `UpdateHub`, `V2TurnTracker`, `V2MessageTextAccumulator`), and `InProcess` pairing.

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p1-01-workspace-sdk-scaffold`). This worker touches ONLY `crates/sdk/noko-acp/{src,tests}` and its own progress log.

### Write Ownership

- **writePaths**: `crates/sdk/noko-acp/src`, `crates/sdk/noko-acp/tests`, `impl-plans/active/p1-02-noko-acp.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/sdk/noko-acp/Cargo.toml`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`), `std::env::var*`/`vars*`/`set_var`, or `#[async_trait]`.
- Do NOT exceed 999 lines in any `.rs` file; split `types/` cleanly into `types/{mod,shared,v1,v2}.rs` (and sub-modules under `types/v2/` or `server/` if approaching ~700 lines).
- Do NOT use `"gateway"` in any user-facing error prose or diagnostic message (`D12`); legacy wire metadata keys (`agentGateway`, `io.github.tacogips/agentGateway`) belong strictly in wire-codec constants if referenced.
- Do NOT implicitly convert between v1 and v2 wire structs.

---

## 2. Repository Patterns to Follow

- Dyn-compatible boxed-future async trait style: `crates/foundation/noko-clock/src/lib.rs:13-17` and `crates/foundation/noko-httpx/src/client.rs:31-37` (`Pin<Box<dyn Future<Output = ...> + Send + '_>>`).
- Typed `thiserror` error enums and workspace lint compliance: `crates/foundation/noko-httpx/src/error.rs:1-32`.
- Formal wire & state-machine contracts: `formal/NokoSpec/Protocol/AcpWire.lean:8-239` and `formal/NokoSpec/Protocol/AcpStateMachine.lean:8-264`.

---

## 3. Deliverables and Contracts

### Module Layout (Every `.rs` File Strictly `< 1000` Lines)

- `src/lib.rs`: public module re-exports.
- `src/wire.rs`: `LineBuffer` (default `DEFAULT_MAX_FRAME_BYTES = 64 * 1024 * 1024`), `Dialect::{acp, codex_app_server}`, `RequestId::{Int(i64), Str(String)}`, `ErrorCode` (`-32700`, `-32600`, `-32601`, `-32602`, `-32603`, `-32000`, `-32002`, `-32022`, `-32800`), `AcpError { code, message, data }`, `WireMessage::{Request, Notification, Response, ReplyError, DropUnaddressedError}`, `ResponseOutcome`, `parse_message`, canonical sorted-key JSON encoder (`encode_message`, recursive key sorting via `BTreeMap`, single-line UTF-8, no HTML/slash escaping).
- `src/transport.rs`: dyn-compatible `Transport` trait taking **`&'a self`** (`read_line`, `write_line`, `close` returning `Pin<Box<dyn Future<Output = ...> + Send + 'a>>`) with split interior synchronization so `Conn` can hold `Arc<dyn Transport>` across concurrent ingress reads, serialized writes, and idempotent `close()` without single-mutex deadlock: `StreamTransport<R, W>` (separate async read mutex over reader + bounded `LineBuffer` and separate async write mutex over writer + closed flag; EOF `flush`; never closes process stdio FDs on drop), `MemoryPipe` + `new_memory_pipe(capacity)` (separate inbound receiver mutex and outbound sender/closed state; closing one end drains already-queued outbound lines to peer before EOF while terminating inbound reads immediately), `TransportDecorator` (`wrap_client_transport`).
- `src/conn.rs`: `Conn`, `Disposition`, `HandlerError::{Protocol(AcpError), Cancelled, Internal(String)}`, `LineObserver`, single ingress read task, inline `on_request` admission, `JoinSet` + `in_flight[id]` child `CancellationToken`, single serialized writer channel, `call(cancel, method, params)` (registers `pending[id]` before writing; sends `$/cancel_request` on cancel when dialect supports it and awaits single reply or close), `notify(method, params)`, idempotent `close()` (fails pending with `-32603 "connection closed"`, cancels in-flight, drains `JoinSet`).
- `src/patch.rs`: `Patch<T>::{Unchanged, Clear, Set(T)}` with lenient v2 deserialization (absent -> `Unchanged`, `null` -> `Clear`, valid -> `Set`, malformed -> `Unchanged`) and `apply_metadata(current: &mut BTreeMap<String, Value>, patch: Patch<BTreeMap<String, Option<Value>>>)` (or `serde_json::Map` equivalent).
- `src/types/{mod,shared,v1,v2}.rs`:
  - `shared.rs`: `Implementation`, `EnvVariable`, `SystemPrompt`, `ContentBlock` (`Text | Image | Audio | ResourceLink | Resource | Other(Value)`), `PermissionOption`, `PermissionOutcome` (`Cancelled | Selected { option_id } | Other(Value)`), `RequestPermissionResponse`, `SessionConfigOption` (v1 writes `"id"`/`"group"`, v2 writes `"configId"`/`"groupId"`, reader accepts both), `SupportMarker` (`{}`), `ListSessionsRequest`/`Response`, `SessionRequest`, `CancelNotification`, open-vocabulary enums with `Other(String)` (`ToolKind`, `ToolCallStatus` + `rank()` + `advance_tool_call()` + `settle_open_tool_calls()`, `V2SessionState`, `StopReason`, `PlanPriority`, `PlanStatus`, `PermissionOptionKind` where `Other` is NEVER approval, `DiffOperation`, `NoticeSeverity`), `validate_permission_choice(offered, outcome)`, strict base64 cursor codec (`encode_list_cursor`/`decode_list_cursor` rejecting `\r`/`\n` and `n == 0` with `-32602`).
  - `v1.rs`: distinct ACP v1 (1.35.0) initialize/session/prompt/update/tool-call/config/set-model/fs types (`SessionUpdate` 6 variants + `Other(Value)`).
  - `v2.rs`: distinct ACP v2 (2.0.0-beta.4 Preview) initialize/auth/session/prompt/update/state/terminal/elicitation/tool-call types (`V2SessionUpdate` 20 variants + `Other(Value)`, `V2StateUpdate` preserving unknown top-level members in `extra_fields: BTreeMap<String, Value>`, `V2McpServer`, `V2ReplayFrom`, `V2Plan`, `V2PermissionSubject`, `V2AvailableCommand`, `V2TerminalUpdate`, `V2TerminalOutputChunk`).
- `src/server.rs`: `NegotiationPhase::{Uninitialized, Initialized(u16), Locked(u16)}`, `select_version(hosted, requested)`, boxed-future `V1Agent` & `V2Agent` traits (defaulting optional/extension methods fail-closed to `-32601`, `authenticate` optional `-32602` when unsupported), `AgentConn`, `Server` enforcing the full Versioned Method Dispatch & Capability Gate Matrix (`design-aiagents-acp.md` §2.5), plus reusable v2 session turn/held-prompt/idempotency coordinator matching `AcpStateMachine.lean` (`submit_prompt`, `cancel_before_insert`, `cancel_after_insert`, `handle_session_cancel`, `dequeue_at_idle`).
- `src/client.rs`: boxed-future `ClientHandler` (`on_session_update_v1`, `on_session_update_v2`, `handle_request` defaulting fail-closed to `-32601`), `Client` (`negotiate()` trying v2 then best-effort v1 repeat when peer selects `1`, `-32022` on unsupported), `UpdateHub` (global `ClientHandler` ALWAYS runs strictly before per-session subscribers in wire order), `V2TurnTracker`, `V2MessageTextAccumulator`.
- `src/in_process.rs`: `InProcess` pairing `Server` + `Client` over `MemoryPipe` with optional `TransportDecorator` (`wrap_client_transport`).
- `tests/`: dedicated integration & `proptest` suites (`wire_proptest.rs`, `state_machine.rs`, `v1_v2_lifecycle.rs`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - **Concurrent bidirectional `Transport` (`&'a self`, never single-`Mutex`)**: `Transport::{read_line, write_line, close}` MUST take `&'a self` with split interior synchronization (separate read and write halves/locks in `StreamTransport`; separate receiver and sender halves in `MemoryPipe`). NEVER wrap `Box<dyn Transport>` in a single `Mutex` inside `Conn`, or a pending `read_line` will deadlock concurrent `write_line` and `close()`.
  - **Classification precedence (`AcpWire.lean`)**: invalid UTF-8/JSON -> `-32700`; root array (including `[]`) -> `-32600` (`"JSON-RPC batches are not supported"`); root scalar -> `-32600`; `Dialect::acp()` missing/bad `"jsonrpc"` -> `-32600`; object with `"method"` and `"id": null` MUST return `-32600`, NEVER `Notification`; invalid scalar/bool `"params"` on a valid-ID request MUST return `-32600` preserving that `id`; absent `"method"` + invalid/missing `"id"` + non-null `"error"` MUST yield `DropUnaddressedError` (zero reply); malformed `"error"` object on a valid-ID response MUST synthesize `-32603 "peer returned a malformed error object"` so pending callers never hang; error wins when both `"error"` and `"result"` appear.
  - **Float `RequestId` rejection**: `7.0` MUST be rejected (not coerced to `Int(7)`). `Int(1) != Str("1")`.
  - **Settled outcome & cancellation race (`AcpStateMachine.lean`)**: `$/cancel_request` ONLY cancels `in_flight[id]`'s token and NEVER overrides a settled `Ok(result)` or typed `HandlerError::Protocol(acp_err)`. Removing `in_flight[id]` on emission guarantees at-most-once response even if late cancel or duplicate completion arrives.
  - **v2 `SubmitPrompt` atomicity**: inline read-loop admission under session mutex; cancellation before insertion withdraws held prompt -> one `-32800`; cancellation after insertion (even before RPC write) still emits the original `messageId` once; `idempotencyKey` outside `1..=255` -> `-32602`; duplicate inserted key returns original `messageId` with no re-execution; duplicate held key shares held outcome.
  - **`V2TurnTracker`**: subscribe BEFORE sending `session/prompt`; ignore stale `idle` when `!accepted && !saw_active`; `running`/`requires_action` sets `saw_active = true` and clears stale `idle`; unknown states are neither active nor idle; finishes iff `accepted && final_idle.is_some()`.
  - **Tool call monotonicity & permission safety**: rank `pending(0) < in_progress|paused(1) < completed|failed|cancelled(2)`; ignore regressions and post-terminal updates; settle all open calls before `PromptResponse` / `state_update(idle)`; reject unoffered or `Other(_)` permission options as `Cancelled`.
- **Unit & integration test cases (input -> expected)**:
  - All 14 v1 lifecycle cases and all 23 v2 lifecycle cases listed in `impl-plans/active/p1-acp-protocol.md` (pre-init `-32600`/ignored notif, `-32022`, repeat init before/after lock, relative cwd `-32602`, v1 load/resume/list-51/close-immediate/delete/concurrent-prompt/set_model/set_config_option/permission/fs; v2 cross-version `-32601`, held FIFO, cancel-before/after-insert, idempotency, session/cancel, close-waits-idle, delete, resume-replayFrom, changed/unchanged config_option_update, `-32002` with `sessionId`, unadvertised cancel `-32601`, tracker stale idle).
  - Wire & transport cases: `> max_frame_bytes` fails closed; `LineBuffer::flush` yields unterminated final frame; `MemoryPipe` close drains outbound before EOF; `TransportDecorator` wraps every frame in wire order; shutdown fails pending calls once with `-32603 "connection closed"`; unknown enum variants round-trip cleanly.
- **Required `proptest` suites (generated-input invariants)**:
  - `encode_message`/`parse_message` round-trip across generated `Dialect`, `RequestId`, `Params`, and `WireMessage`.
  - `RequestId::Int(n) != RequestId::Str(s)` for all generated `(n, s)`.
  - `LineBuffer` fed arbitrary byte streams split into arbitrary chunk sizes -> emitted frames are non-empty, contain no `0x0A`, and have `len <= max_frame_bytes`, matching single-chunk output.
  - `Patch<T>` and `apply_metadata` laws (`Unchanged` preserves, `Clear` empties, `Set` with `None` deletes target key while preserving unrelated keys).
  - `select_version(hosted, requested)` always picks maximum `v in hosted` with `v <= requested` or `None` iff none exist.
  - `advance_tool_call` is monotonic in rank and terminal statuses never change; `settle_open_tool_calls` leaves every status at rank 2.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-acp --lib --locked` -> library compiles cleanly without dev-dep unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-acp -- --check` -> formatting clean.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-acp --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-acp --locked` -> all unit, v1/v2 lifecycle, and `proptest` suites execute and pass.

### Completion Criteria

- [ ] All 8 module groups (`wire`, `transport`, `conn`, `patch`, `types/{mod,shared,v1,v2}`, `server`, `client`, `in_process`) implemented under `crates/sdk/noko-acp/src/`.
- [ ] Every `.rs` file is strictly `< 1000` lines; zero `unsafe`; zero `std::env::*`; D12 clean.
- [ ] All 14 v1 cases, 23 v2 cases, wire/transport cases, and `proptest` suites pass under locked `nextest`.
- [ ] All 4 verification commands above exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-28
- **Status**: Planned (Wave 2 child plan authored for `IMPL-01`).
- **Notes**: Ready for execution after `p1-01-workspace-sdk-scaffold`.

### Session: 2026-11-28 — partial implementation
- **Status**: In progress; completion criteria remain unchecked.
- **Implemented**: Initial wire framing and classification, three-state patches, and protocol version selection.
- **Remaining**: Transport, connection, versioned types, full server and client, in-process pairing, lifecycle and property suites, and all completion verification.
- **Notes**: Package verification and formal review remain necessary; the current components do not constitute a complete ACP implementation.
- **Partial verification**: Four package commands exited 0; nextest ran 5 tests. Required lifecycle and property coverage is still absent.

### Continuation: 2026-11-28
- **Implemented**: Split-lock stream and in-memory transports, bidirectional connection primitives, negotiation and turn admission state, client update and tracking primitives, partial shared and versioned schemas, and generated-input property tests.
- **Remaining**: Complete typed v1/v2 schemas, server dispatch and capabilities, client connection and negotiation, in-process pairing, and the full lifecycle and race test suites. Completion criteria remain unchecked.
- **Verification**: Package gates and current test counts are recorded in plan-local continuation logs; passing partial tests do not establish lifecycle completion.

### Second continuation: 2026-11-28
- **Implemented**: Initial client negotiation and request routing, server version and capability dispatch, in-process pairing, further versioned wire types, cancellation/shutdown tests, in-process tests, and tool-status properties.
- **Verification**: The four package commands exited 0; nextest ran 36 tests. Evidence is in the plan-local `*-cont2-final-02.log` files.
- **Remaining**: Complete typed schemas and full server lifecycle semantics, verify capability paths and downgrade fallback, integrate prompt tracking, and implement and verify all 14 v1 and 23 v2 lifecycle cases. Criteria remain unchecked.
