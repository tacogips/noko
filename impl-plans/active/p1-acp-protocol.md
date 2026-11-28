# ACP Protocol Implementation Plan

**Status**: Ready (Owner-Authorized for `IMPL-01`; executable child plans: `p1-01-workspace-sdk-scaffold`, `p1-02-noko-acp`)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§1.1, §2, §6, §7.2, §8.1), `design-docs/specs/decisions.md` (D1-D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

## Design Document Reference

**Source**: `design-docs/specs/design-aiagents-acp.md`

**Summary and scope**: Implement `crates/sdk/noko-acp` with separate v1 and v2 wire schemas and independent transports. Execution is delegated to Wave 1 `impl-plans/active/p1-01-workspace-sdk-scaffold.md` (root `Cargo.toml`, offline `Cargo.lock`, manifest/stub) and Wave 2 `impl-plans/active/p1-02-noko-acp.md` (full crate + unit/integration/`proptest` suites). All library environment values are supplied via `EnvMap`; only composition roots read process environment. Apply D12, D14, D15, D19, D20 and D21; no user-facing CLI, help, SDL, error or log prose uses the prohibited legacy term. Use plugin terminology, inherit workspace `unsafe_code = "forbid"`, and use dyn-compatible boxed-future async traits (`Pin<Box<dyn Future<...> + Send + '_>>`, no `async-trait`).

## Modules

The crate `crates/sdk/noko-acp` has eight top-level module groups. Public type signatures are specifications; implementation must preserve the following contracts.

1. `wire.rs`: `LineBuffer`, `Dialect`, `RequestId`, `AcpError`, `ErrorCode`, `WireMessage`, `parse_message`; canonical sorted-key encoding.
2. `transport.rs`: `Transport`, `StreamTransport`, `MemoryPipe`, `TransportDecorator`.
3. `conn.rs`: `Conn`, `Disposition`, `HandlerError`, `LineObserver`; admission, cancellation and shutdown.
4. `patch.rs`: `Patch<T>` and `apply_metadata`.
5. `types/`: `shared`, `v1`, `v2` distinct wire schemas and open vocabularies.
6. `server.rs`: `NegotiationPhase`, `V1Agent`, `V2Agent`, `AgentConn`, `Server`.
7. `client.rs`: `Client`, `ClientHandler`, `UpdateHub`, `V2TurnTracker`, `V2MessageTextAccumulator`.
8. `in_process.rs`: `InProcess` pairing with optional transport decoration.

```rust
pub enum RequestId { Int(i64), Str(String) }
pub enum Patch<T> { Unchanged, Clear, Set(T) }
pub enum Disposition<F> { Respond(serde_json::Value), Reject(AcpError), Run(F), Unhandled }
pub trait Transport: Send + Sync {
    fn read_line<'a>(&'a self, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<Option<Vec<u8>>, AcpError>> + Send + 'a>>;
    fn write_line<'a>(&'a self, line: &'a [u8]) -> Pin<Box<dyn Future<Output = Result<(), AcpError>> + Send + 'a>>;
    fn close<'a>(&'a self) -> Pin<Box<dyn Future<Output = Result<(), AcpError>> + Send + 'a>>;
}
```

### Public contract signatures

The following declarations specify the public seams; concrete fields and lifetime bounds are resolved during implementation without changing the behavioral contracts below.

```rust
pub struct LineBuffer { /* bounded frame state */ }
pub struct Dialect { /* wire and cancellation policy */ }
pub struct AcpError { pub code: ErrorCode, pub message: String, pub data: Option<serde_json::Value> }
pub enum WireMessage { Request, Notification, Response, ReplyError, DropUnaddressedError }
pub fn parse_message(bytes: &[u8], dialect: &Dialect) -> WireMessage;
pub fn apply_metadata(current: &mut serde_json::Map<String, serde_json::Value>, patch: Patch<serde_json::Value>);
pub struct StreamTransport { /* stream state */ }
pub struct MemoryPipe { /* bounded queue state */ }
pub trait TransportDecorator: Send + Sync {
    fn wrap_client_transport(&self, transport: Box<dyn Transport>) -> Box<dyn Transport>;
}
pub struct Conn { /* connection state */ }
pub enum HandlerError { Protocol(AcpError), Cancelled, Internal(String) }
pub trait LineObserver: Send + Sync { fn observe(&self, line: &[u8]); }
pub enum NegotiationPhase { Uninitialized, Initialized(u16), Locked(u16) }
pub trait V1Agent: Send + Sync { /* versioned methods and extension dispatch */ }
pub trait V2Agent: Send + Sync { /* versioned methods and extension dispatch */ }
pub struct AgentConn { /* agent connection state */ }
pub struct Server { /* negotiation and dispatch state */ }
pub trait ClientHandler: Send + Sync {
    fn handle_request<'a>(&'a self, cancel: CancellationToken, method: &'a str, params: serde_json::Value) -> Pin<Box<dyn Future<Output = Result<serde_json::Value, AcpError>> + Send + 'a>>;
}
pub struct Client { /* negotiated connection state */ }
pub struct UpdateHub { /* per-session subscriptions */ }
pub struct V2TurnTracker { /* turn state */ }
pub struct V2MessageTextAccumulator { /* message text state */ }
pub struct InProcess { /* paired endpoints */ }
```

Shared, v1 and v2 types are separate declarations with the variant and wire requirements specified in section 2.4; implement their complete schema fields from the pinned versions. Each module requires its own unit tests and exports.

## Binding Behavioral Contracts

## 2. Subsystem 1: Agent Client Protocol (`noko-acp`)

### 2.1 NDJSON Framing and JSON-RPC 2.0 Wire Layer

- **Framing**: One compact UTF-8 JSON object per line terminated by `\n` (`0x0A`), written atomically in a single write under a serialized writer task/lock. Diagnostics go to `stderr` only.
- **`LineBuffer`**:
  - Splits strictly on `0x0A` (`\n`), dropping empty lines (`len == 0`).
  - Trailing `\r` from CRLF is tolerated as JSON whitespace by `serde_json`.
  - `flush()` yields any non-empty unterminated final line on EOF.
  - Enforces a configurable `max_frame_bytes` ceiling (default `64 MiB`, sufficient for base64 image prompt blocks while preventing hostile OOM). Exceeding `max_frame_bytes` fails closed with a framing error rather than buffering unboundedly.
  - Non-UTF-8 bytes or raw NUL/unescaped control characters inside strings fail parsing with `-32700` (`ParseError`, `id: null`).
- **Canonical Encoding**: Single-line JSON, deterministic sorted object keys at every depth (`BTreeMap` / sorted serializer), no HTML/slash escaping, no embedded `\n`.
- **Wire Dialect (`Dialect`)**:
  - `Dialect::acp()`: requires `"jsonrpc": "2.0"` on ingress, writes `"jsonrpc": "2.0"` on egress, enables `"$/cancel_request"` cancellation notifications.
  - `Dialect::codex_app_server()`: omits `"jsonrpc"` on egress, ignores its absence/presence on ingress, disables `"$/cancel_request"`.
- **`RequestId`**: Algebraic enum `Int(i64) | Str(String)` (`Eq`, `Hash`). Distinct namespaces: `Int(1) != Str("1")`. Rejects `null`, `bool`, non-integer floats (including `7.0`), out-of-range integers, arrays, and objects. Outgoing client IDs allocate from a per-connection monotonic `i64` counter starting at `1`.
- **Message Classification Precedence (`parse_message`)**:
  1. Invalid UTF-8 or RFC 8259 JSON syntax -> `ReplyError { id: None, code: -32700 }`.
  2. Root JSON array (including `[]`) -> `ReplyError { id: None, code: -32600, "JSON-RPC batches are not supported" }`.
  3. Root non-object -> `ReplyError { id: None, code: -32600 }`.
  4. Under `Dialect::acp()`, missing or `!= "2.0"` `"jsonrpc"` -> `ReplyError { id: None, code: -32600 }`.
  5. If `"method"` is present:
     - Non-string `"method"` -> `ReplyError { id: None, code: -32600 }`.
     - `"params"`: absent or `null` normalizes to `{}`; non-object/non-array returns `ReplyError { id: valid_id, code: -32600 }` (preserving valid request ID if present).
     - No `"id"` member -> `Notification { method, params }`.
     - `"id"` present (including `"id": null`!) and invalid -> `ReplyError { id: None, code: -32600 }`. An object with `"method"` and `"id": null` is NEVER a notification.
     - Valid `"id"` -> `Request { id, method, params }`.
  6. If `"method"` is absent:
     - No valid `"id"` AND non-null `"error"` -> **`DropUnaddressedError`** (dropped silently by default to prevent infinite `-32600` ping-pong storms between peers).
     - No valid `"id"` otherwise -> `ReplyError { id: None, code: -32600 }`.
     - Valid `"id"` -> `Response { id, outcome }`: if `"error"` is present and non-null, decode `AcpError` (malformed error object synthesizes `-32603 "peer returned a malformed error object"`, ensuring pending callers never hang; error wins if both `error` and `result` appear); otherwise capture raw `"result"`.

### 2.2 Error Code Registry

| Code | Name | Usage |
|---|---|---|
| `-32700` | `ParseError` | Malformed JSON / invalid UTF-8 / frame error |
| `-32600` | `InvalidRequest` | Batch, non-object, bad `jsonrpc`, `id: null` on request, pre-`initialize` request, post-lock `initialize`, concurrent v1 `session/prompt` |
| `-32601` | `MethodNotFound` | Unknown method, unadvertised optional method, cross-version method, unknown extension |
| `-32602` | `InvalidParams` | Param decode failure, `protocolVersion` outside `0..=65535`, relative `cwd`, invalid `idempotencyKey` (outside `1..=255`), unsupported `replayFrom`, invalid MCP/systemPrompt |
| `-32603` | `InternalError` | Unexpected handler failure, encode failure, `"connection closed"` |
| `-32000` | `AuthRequired` | Authentication required |
| `-32002` | `ResourceNotFound` | Unknown/inactive session (`data: {"sessionId": "..."}`) |
| `-32022` | `UnsupportedVersion` | No hosted version `<= requested` (`data: {"requested": n, "supported": [...]}`) |
| `-32800` | `RequestCancelled` | Cancelled via `$/cancel_request` or `session/cancel` |

### 2.3 Transports and Bidirectional `Conn`

- **`Transport` trait**: `read_line(cancel) -> Result<Option<Vec<u8>>>`, `write_line(&[u8]) -> Result<()>`, `close() -> Result<()>`.
- **Implementations**:
  - `StreamTransport`: wraps `AsyncRead` + `AsyncWrite` (stdio or child pipes), enforces `max_frame_bytes`, flushes tail on EOF, never closes process stdin/stdout FDs on drop.
  - `MemoryPipe`: paired bounded FIFO queues (`new_memory_pipe(capacity)`). Closing one end drains already-queued outbound lines to the peer before EOF while immediately terminating inbound reads on the closed end.
  - `TransportDecorator`: optional client-end transport wrapper hook (`wrap_client_transport`) guaranteeing every line in both directions passes through once in exact wire order before the first frame.
- **`Conn` Dispatch & Concurrency**:
  - Single ingress read task reads lines in order, invokes optional `LineObserver`, classifies, and dispatches:
    - `Request`: invokes `on_request(req)` **inline** on the read loop to preserve wire admission order, returning `Disposition::{Respond(raw), Reject(err), Run(future), Unhandled}`. `Run` registers `in_flight[id]` with a child `CancellationToken` and spawns on a `JoinSet`. Receiving `$/cancel_request` ONLY signals that `CancellationToken` and NEVER overrides a settled handler outcome: when the handler finishes, `Conn` removes `in_flight[id]` (if still matching) and emits the handler's settled outcome **once** (matching `vemna/internal/acp/conn_dispatch.go:88-114`):
      1. `Ok(result)` -> encodes and writes the JSON-RPC result verbatim (e.g., an already-inserted v2 `SubmitPrompt` returns its original `messageId` once even if `$/cancel_request` arrived before emission).
      2. `Err(HandlerError::Protocol(acp_err))` -> preserves ANY typed `AcpError` and its `code`, `message`, and optional `data` verbatim (e.g., `-32601 MethodNotFound` from the fail-closed default `ClientHandler`, `-32002 ResourceNotFound` with `data.sessionId` for a missing session, `-32602 InvalidParams`, or `-32800 RequestCancelled`).
      3. `Err(HandlerError::Cancelled)` -> maps an untyped cancellation error to `-32800 RequestCancelled`.
      4. `Err(HandlerError::Internal(_))` (or result encoding failure) -> maps to `-32603 InternalError` without leaking internal error details.
    - `Notification`: if `method == dialect.cancel_method`, signals `in_flight[requestId]`'s token (unknown or already-completed IDs are no-ops and emit no second response); otherwise runs `on_notify` inline in arrival order.
    - `Response`: removes `pending[id]` and resolves its `oneshot::Sender`.
  - Outgoing `call(cancel, method, params)`: registers `pending[id]` before writing; if `cancel` triggers while awaiting reply, sends `$/cancel_request` (when dialect supports it) and continues awaiting the peer's single response or connection close.
  - Outgoing `notify(method, params)`: serialized through the single writer channel to preserve total wire order.
  - Idempotent shutdown: marks writes closed, fails all `pending` entries with `-32603 "connection closed"`, cancels all `in_flight` tokens, and drains the `JoinSet`.

### 2.4 Protocol Types, Three-State `Patch<T>`, and Open Vocabularies

- **`Patch<T>`**: `enum Patch<T> { Unchanged, Clear, Set(T) }`.
  - Wire encoding: `Unchanged` omitted, `Clear` writes `null`, `Set(v)` writes `v`.
  - Lenient v2 decoding: absent -> `Unchanged`, `null` -> `Clear`, valid value -> `Set(v)`, malformed value -> `Unchanged` (never aborts enclosing update).
  - `apply_metadata(current, patch)`: `Unchanged` preserves map; `Clear` empties map; `Set(obj)` merges top-level keys where `null` deletes a key and non-null replaces it.
- **Separate v1 and v2 Wire Modules (`v1`, `v2`)**: v1 (schema 1.35.0) and v2 (schema 2.0.0-beta.4 Preview) wire types stay distinct and are never implicitly converted into each other.
  - Shared types: `Implementation`, `EnvVariable`, `SystemPrompt`, `ContentBlock` (`Text | Image | Audio | ResourceLink | Resource | Other(Value)`), `PermissionOption`, `PermissionOutcome` (`Cancelled | Selected { option_id } | Other(Value)`), `RequestPermissionResponse`, `SessionConfigOption` (v1 writes `"id"`/`"group"`, v2 writes `"configId"`/`"groupId"`; reader accepts both), `SupportMarker` (`{}`), `ListSessionsRequest`/`Response`, `SessionRequest`, `CancelNotification`.
  - Open vocabularies in Rust: `ToolKind`, `ToolCallStatus`, `V2SessionState`, `StopReason`, `PlanPriority`, `PlanStatus`, `PermissionOptionKind`, `DiffOperation`, `NoticeSeverity` are algebraic enums with an `Other(String)` variant (eliminating Riela's dual-decoder hack while preserving unknown forward-compatible values). Unknown `PermissionOptionKind` MUST NEVER be treated as approval.
  - Tagged unions (`SessionUpdate` [6 variants + `Other`], `V2SessionUpdate` [20 variants + `Other`], `ToolCallContent`, `V2ToolCallContent`, `V2McpServer`, `V2ReplayFrom`, `V2Plan`, `V2PermissionSubject`, `V2AvailableCommand`) are Rust `enum`s with `Other(serde_json::Value)`, making empty or multi-variant states unrepresentable.
  - `V2StateUpdate` preserves unknown top-level members in `extra_fields: BTreeMap<String, Value>`.
  - v2 terminals (`V2TerminalUpdate`, `V2TerminalOutputChunk`, `terminal/cancel`) and v2 tool-call cancellation (`tool_call/cancel`) track `capabilities.cancel` via `Patch<Value>`.

### 2.5 Dual-Stack Version Negotiation, Session Lifecycle, and Client Trackers

- **Server Negotiation Gate (`NegotiationPhase`)**:
  - `Uninitialized`: any non-`initialize` request -> `-32600`; any notification -> ignored.
  - `initialize` reads `protocolVersion` first (`0..=65535`, else `-32602`), selects highest hosted version `<= requested` (else `-32022` with `{requested, supported}` and state unchanged). If `requested > selected` and params fail to parse, falls back to minimal placeholder client info. Overwrites response `protocolVersion = selected`.
  - `Initialized(v)`: repeatable `initialize` updates `v`; the first non-`initialize` request transitions to `Locked(v)`.
  - `Locked(v)`: any further `initialize` -> `-32600`; all requests dispatch strictly to version `v` handlers (v1-only methods `authenticate`, `session/load`, `session/set_model` cannot reach v2; v2-only methods `auth/login`, `auth/logout`, `tool_call/cancel`, `terminal/cancel` cannot reach v1).
- **Client `negotiate()`**: sends v2 `initialize`; if peer selects `1` and a v1 fallback request is provided, performs one best-effort v1 `initialize` repeat; any unsupported version returns `-32022`.
- **Versioned Method Dispatch & Capability Gate Matrix** (source-backed by `vemna/internal/acp/router.go:207-372`, `client.go:9-38`, and `aiagents/agent*.go`):

| Method | Direction | v1 | v2 | Ownership, Capability Gate, and Default Behavior |
|---|---|---|---|---|
| `initialize` | C -> A | Req | Req | Handled by router negotiation gate; repeatable only before first other request |
| `authenticate` | C -> A | Req | - | v1 optional (`-32602` when unsupported); rejected on v2 (`-32601`) |
| `auth/login`, `auth/logout` | C -> A | - | Req | v2 optional (`-32601` default); rejected on v1 (`-32601`) |
| `session/new` | C -> A | Req | Req | Required. Requires absolute `cwd` (`-32602`), resolves vendor/model/MCP/`systemPrompt`; v1 returns `{sessionId, models?, configOptions?, _meta?}`, v2 returns `{sessionId, configOptions?, availableCommands?, _meta?}` |
| `session/load` | C -> A | Req | - | v1 only (`agentCapabilities.loadSession`); replays retained history as `*_chunk` before responding |
| `session/resume` | C -> A | Req | Req | v1 reattaches without replay; v2 reattaches with optional `replayFrom: {"type":"start"}` replay + `replay_complete`, always preceding response with `state_update` + `session_info_update` |
| `session/list` | C -> A | Req | Req | Required on v2, optional on v1 (`sessionCapabilities.list`). Filters exact normalized `cwd`, sorts by `updatedAt` desc then `sessionId`, paginates 50/page using an **opaque wire cursor** (reference encoding: strict standard base64 of `"offset:<n>"` with `n > 0` and no `\r`/`\n`, per `agent_session.go:348-375`; malformed/unknown cursor -> `-32602`) |
| `session/close` | C -> A | Req | Req | Idempotent (unknown/already-closed succeed; keeps session listed/resumable). **v1** (`agent_v1.go:116-149`): cancels any in-flight prompt, marks session inactive, closes idle executor, and responds `{}` **immediately without waiting** for prompt completion (no v2 idle update). **v2** (`agent_v2.go:205-250`): drops held prompts (`-32800`), cancels foreground work, **waits** until final updates + `state_update(idle, cancelled)` are sent, detaches, and then responds `{}` |
| `session/delete` | C -> A | Req | Req | Idempotent (`session.delete` capability on v2); closes (using v1 or v2 close semantics above) and permanently removes session |
| `session/prompt` | C -> A | Req | Req | v1 blocking turn -> `{stopReason}`; v2 inline `SubmitPrompt` -> `{messageId}` |
| `session/cancel` | C -> A | Notif | Notif | Inline arrival order; interrupts active turn and (v2) withdraws prior held prompts with `-32800` |
| `session/update` | A -> C | Notif | Notif | Decoded strictly under negotiated version; delivered to `ClientHandler` before `UpdateHub` |
| `session/set_model` | C -> A | Req | - | Legacy v1 only (`agent_v1.go:161-177`; `-32601` on v2). Distinct from `session/set_config_option`: accepts **any non-empty pass-through `modelId`** for an active session (including CLI sessions and IDs outside advertised lists; vendor validates at prompt time); empty `modelId` -> `-32602`, unknown/inactive session -> `-32002` (default `-32601` if unimplemented) |
| `session/set_config_option` | C -> A | Req | Req | Mutates advertised session config options (e.g., `model` on API vendors; validates against advertised values; unsupported option/value -> `-32602`, unknown/inactive session -> `-32002`, unimplemented default -> `-32601`). v1 encodes keys `id`/`group` with bare string select value and sends no update notification; v2 encodes `configId`/`groupId` with `{type, value}` and emits `config_option_update` **only when the effective value changed** (no-op when unchanged, per `agent_v2.go:163-183`) |
| `tool_call/cancel`, `terminal/cancel` | C -> A | - | Req | v2 only; gated by advertised `capabilities.cancel` (`-32601` default when unimplemented) |
| `session/request_permission` | A -> C | Req | Req | Mid-turn permission request dispatched to `ClientHandler::handle_request` (cancellable via `$/cancel_request`) |
| `fs/read_text_file`, `fs/write_text_file` | A -> C | Req | - | v1 client-capability gated (`clientCapabilities.fs`); dispatched to `ClientHandler::handle_request`, fail-closed `-32601` when unadvertised/unhandled |
| `elicitation/create`, `elicitation/complete` | A -> C | - | Req/Notif | v2 client-capability gated (`capabilities.elicitation`); fail-closed `-32601` for unhandled requests |
| `$/cancel_request` | Bi-dir | Notif | Notif | Signals `CancellationToken` of matching `in_flight[requestId]` |
| Extension methods (`_*`) | Bi-dir | Req | Req | Dispatched to `V1Agent`/`V2Agent::extension_request` (or `ClientHandler::handle_request`); fail-closed default `-32601` |

- **Client-Side Handler Boundary (`ClientHandler`)**:
  - `on_session_update_v1(n)` and `on_session_update_v2(n)` run inline on the read loop strictly before per-session `UpdateHub` subscribers.
  - `handle_request(cancel: CancellationToken, method: &str, params: Value) -> Result<Value, AcpError>` runs on its own spawned task per agent-initiated request (`session/request_permission`, `fs/read_text_file`, `fs/write_text_file`, `elicitation/create`, or extensions), observes `cancel` when the agent sends `$/cancel_request`, and defaults fail-closed to `Err(AcpError::method_not_found(method))` (`-32601`).
- **v1 vs v2 Turn Semantics**:
  - **v1**: single prompt per session (second concurrent prompt -> `-32600`), `session/prompt` blocks until turn end returning `{stopReason}`, vendor errors return RPC errors.
  - **v2**: `SubmitPrompt` runs **inline** on the read loop to preserve exact arrival order relative to other prompts and `session/cancel`. Insertion versus withdrawal is a **single atomic decision** under the session mutex for both immediate and held prompts (matching `vemna/internal/aiagents/agent_v2_turn.go:62-92`):
    - If session is idle (and no held prompts exist): atomically inserts the message (`messageId` assigned, `user_message` + `state_update(running)` emitted) and settles the submission as `Inserted(V2PromptResponse { message_id })`.
    - If foreground work is active: appends a held entry to the FIFO queue; dequeues and atomically inserts the next held prompt only after the active turn emits `state_update(idle)` (strict idle boundary between turns).
    - **Insertion vs. Cancellation Race Orders**:
      - *Cancellation before insertion*: if `$/cancel_request` (or `session/cancel`) acquires the session mutex while the prompt is still in `held_prompts`, the entry is removed without insertion and resolves to `Err(AcpError::RequestCancelled)` -> `Conn` emits one `-32800` response.
      - *Cancellation after insertion (before RPC response is written)*: once an immediate or dequeued held prompt has been atomically committed/inserted, cancellation CANNOT un-insert it; its handler resolves to `Ok(V2PromptResponse { message_id })` and `Conn` emits that original `messageId` once (never `-32800`, preventing duplicate turn execution on client retry without an idempotency key).
    - `idempotencyKey` (`1..=255` chars, else `-32602`): retrying an inserted key returns original `messageId` without re-execution; retrying a held key shares that held entry's outcome.
    - Error response to `session/prompt` guarantees the message was NOT inserted; failure after insertion arrives as `state_update(idle, stopReason: "error", error)`.
    - `session/cancel`: rejects all prior held prompts with `-32800` and interrupts active work (emitting `idle(cancelled)` if running; no-op if idle).
    - `session/close`: cancels active work and waits for final updates + `idle(cancelled)` before replying `{}`; keeps session listed and resumable; idempotent. `session/delete` closes and permanently removes; idempotent.
    - `session/resume` with `replayFrom: {"type":"start"}`: synchronously (without interleaving live updates) emits retained whole-message upserts + in-progress text + `replay_complete`, followed by current `state_update` snapshot and `session_info_update`. Unsupported `replayFrom` type -> `-32602`.
- **Client Update Hub & v2 Turn Tracker**:
  - Global `ClientHandler::on_session_update` ALWAYS executes strictly before per-session `UpdateHub` subscribers in exact wire arrival order.
  - `V2TurnTracker`: subscribes before sending `session/prompt`; ignores stale `idle` updates arriving when `!accepted && !saw_active`; treats `running`/`requires_action` as active (clearing any stale `idle`); treats unknown states as neither active nor idle; finishes iff `accepted && final_idle.is_some()`; unblocks cleanly on cancel or connection close; yields zero events after completion.
  - `V2MessageTextAccumulator`: tracks `messageId` insertion order; `*_chunk` appends text; whole-message `Patch::Set` replaces chunks, `Patch::Clear` clears to `""`, `Patch::Unchanged` preserves.
- **Tool Call Monotonicity & Settlement**: rank `pending (0) < in_progress | paused (1) < completed | failed | cancelled (2)`. Status never regresses; no updates after terminal status; all open tool calls are settled (`completed` on success, `failed` on error/cancel) before emitting v1 `PromptResponse` or v2 `state_update(idle)`.
- **Permission Round-Trip Safety**: client MUST validate selected `optionId` is in the agent's offered `options` (else reply `cancelled`); agent MUST validate reply against its offered options (unknown/cancelled/error -> never accept).

---

## Section 6 Remediation Traceability

Use strict RFC 8259 JSON, reject floating request IDs and nonstandard escapes, use RFC 3339 timestamps, and retain open enums instead of upstream closed-enum workarounds. The bounded frame and silent unaddressed-error drop remove the upstream memory exhaustion and error ping-pong defects. Naming, explicit environment and plugin boundary rules apply at integration. The other Section 6 remediation rows belong to their respective OAuth, agent and tool-kit plans.

## Tasks

| Task | Deliverable and completion evidence | Depends on | Parallelizable |
|---|---|---|---|
| ACP-1 | Wire framing, classification, errors and canonical serialization; framing and parse tests | None | Yes |
| ACP-2 | Transport, pairing and decorator; ordered FIFO and close tests | ACP-1 | No |
| ACP-3 | Connection request admission, settled outcomes, cancellation and shutdown tests | ACP-1, ACP-2 | No |
| ACP-4 | Patch and shared/v1/v2 schemas; round-trip and unknown-value tests | ACP-1 | Yes |
| ACP-5 | Server negotiation and complete version/capability dispatch matrix | ACP-3, ACP-4 | No |
| ACP-6 | Client handler, hub, trackers and in-process integration; lifecycle tests | ACP-3, ACP-4, ACP-5 | No |


## Module Status

| Module | File path | Status | Tests |
|---|---|---|---|
| `wire.rs` | `crates/sdk/noko-acp/src/wire.rs` | NOT_STARTED | Planned below + `proptest` |
| `transport.rs` | `crates/sdk/noko-acp/src/transport.rs` | NOT_STARTED | Planned below |
| `conn.rs` | `crates/sdk/noko-acp/src/conn.rs` | NOT_STARTED | Planned below |
| `patch.rs` | `crates/sdk/noko-acp/src/patch.rs` | NOT_STARTED | Planned below + `proptest` |
| `types/` | `crates/sdk/noko-acp/src/types/` | NOT_STARTED | Planned below + `proptest` |
| `server.rs` | `crates/sdk/noko-acp/src/server.rs` | NOT_STARTED | Planned below + `proptest` |
| `client.rs` | `crates/sdk/noko-acp/src/client.rs` | NOT_STARTED | Planned below |
| `in_process.rs` | `crates/sdk/noko-acp/src/in_process.rs` | NOT_STARTED | Planned below |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| noko-acp | Rust workspace and consumer-side foundation interfaces | Future implementation |
| Integration | This crate and downstream composition root | Future implementation |

## Formal Traceability

#### 1. `formal/NokoSpec/Protocol/AcpWire.lean`
- **Model**: `Dialect` (`acp`, `codexAppServer`), `RequestId` (`int Int | str String`), `ErrorCode`, `Patch α` (`unchanged | clear | set`), `RawJson`, `WireMessage`, `ParseOutcome` (`ok | dropUnaddressedError | replyError`), bounded `LineFrameState` (`feed`, `flush`).
- **Required Theorems**:
  - `id_namespace_disjoint`: `RequestId.int n ≠ RequestId.str s`.
  - `batch_rejected`: JSON array root yields `replyError none (-32600)`.
  - `strict_version_required`: under `Dialect.acp`, missing or non-`"2.0"` `"jsonrpc"` yields `replyError none (-32600)`.
  - `null_id_request_not_notification`: object with `"method"` and `"id": null` always yields `replyError none (-32600)`, never `ok (notification ...)`.
  - `unaddressed_error_dropped`: object without `"method"`, non-null `"error"`, and absent/`null` `"id"` yields `dropUnaddressedError` (no ping-pong storm).
  - `params_error_preserves_valid_id`: invalid scalar/bool `"params"` on a valid-ID request replies `-32600` preserving that `id`.
  - `encode_parse_roundtrip`: encoding then parsing a well-formed `WireMessage` recovers it.
  - `patch_apply_laws` & `metadata_patch_delete_frame`: `unchanged` preserves, `clear` empties, `set` replaces, and null key deletion preserves unrelated keys.
  - `line_frame_no_empty_no_lf` & `line_frame_bound`: emitted frames are non-empty, contain no `0x0A`, and respect `maxFrameBytes`.

#### 2. `formal/NokoSpec/Protocol/AcpStateMachine.lean`
- **Model**: `NegotiationPhase` (`uninitialized | initialized v | locked v`), `ConnState` (`nextId`, `pending`, `inFlight`, `closed`), `V2SessionState` (`idle | running | closed | deleted`, FIFO `heldPrompts`, `idempotency`), `V2PromptRaceOutcome`, `V2TurnTracker`, `ToolCallRank`, `PermissionCheck`.
- **Required Theorems**:
  - `pre_init_rejects_non_init_requests` and `pre_init_ignores_notifications`.
  - `select_version_is_highest_compatible`: selected version `v` satisfies `v ∈ hosted ∧ v ≤ requested` and maximizes `v`; returns `none` (`-32022`) iff no hosted version `≤ requested`.
  - `post_lock_rejects_repeat_init`: once `locked v`, `initialize` returns `-32600` and version remains `v`.
  - `unique_outgoing_ids` and `at_most_once_response`: `$/cancel_request` only signals an `inFlight` entry without overriding a settled handler outcome; `inFlight` removal ensures duplicate completion or late cancellation emits zero additional responses.
  - `cancel_before_insertion_yields_cancelled_no_insert`: when `$/cancel_request` or `session/cancel` wins before a held v2 prompt is inserted, the prompt is withdrawn (never inserted) and produces one `-32800` response.
  - `cancel_after_insertion_yields_original_message_id_once`: when `$/cancel_request` arrives after an immediate or dequeued v2 prompt is atomically committed/inserted (even before the RPC response is emitted), the handler's settled `messageId` is emitted once (never `-32800` and no second response).
  - `v2_idle_boundary_and_fifo_held`: held prompts are never inserted while `running`; `session/cancel` drops all prior held prompts with `-32800`.
  - `v2_idempotency_no_duplicate_insert`: repeating an inserted `idempotencyKey` returns the original `messageId` without mutating state.
  - `v2_tracker_ignores_stale_idle` and `v2_tracker_finishes_iff_both_halves`: `finished = true` iff `accepted ∧ finalIdle.isSome`.
  - `tool_call_status_monotonic` and `turn_end_settles_all_open`.
  - `permission_never_selects_unoffered` and `permission_cancelled_always_cancels`.

## Verification and Test Matrix

v1 equivalents (14):
1. Pre-initialize request -> `-32600`; notification -> ignored.
2. Unsupported protocol version -> `-32022`, negotiation unchanged.
3. Repeat initialize before lock -> updated version; after lock -> `-32600`.
4. Relative session cwd -> `-32602`; absolute cwd -> session created.
5. Supported load -> retained chunks before response; unsupported load -> `-32601`.
6. Resume -> reattach without replay.
7. List 51 matching sessions -> 50 plus strict cursor, then one; malformed cursor -> `-32602`.
8. Close running prompt -> immediate `{}` without awaiting prompt or v2 idle.
9. Delete twice -> success and session permanently absent.
10. Concurrent prompt -> `-32600`; first returns stop reason.
11. Cancel active turn -> interruption and settled response once.
12. Nonempty unadvertised model -> pass through; empty -> `-32602`.
13. Config option invalid -> `-32602`; valid -> v1 `id`/`group`, no update.
14. Permission unknown option -> cancelled; unavailable filesystem or extension -> `-32601`.

v2 equivalents (23):
1. Version selection -> highest hosted version not exceeding request.
2. Cross-version method -> `-32601`.
3. Missing optional auth handler -> `-32601`.
4. Session new relative cwd -> `-32602`.
5. List cursor with newline -> `-32602`.
6. Submit idle prompt -> message ID and running update.
7. Submit while running -> held FIFO until idle boundary.
8. Cancel held prompt before insertion -> `-32800`, no insertion.
9. Cancel after insertion before response -> original message ID exactly once.
10. Duplicate inserted idempotency key -> original ID without second execution.
11. Duplicate held key -> shared result.
12. Invalid idempotency key -> `-32602`.
13. Active cancel -> prior held prompts cancelled and idle(cancelled).
14. Close -> final updates and idle(cancelled) precede response.
15. Delete -> closes then permanently removes, repeated delete succeeds.
16. Resume from start -> ordered replay, replay_complete, state and info before response.
17. Unsupported replayFrom -> `-32602`.
18. Changed config -> one config_option_update; unchanged -> none.
19. Unknown or inactive session -> `-32002` with session ID.
20. Unadvertised tool or terminal cancel -> `-32601`.
21. Unknown permission option or cancelled reply -> never approve.
22. Tool status regression or update after terminal -> ignored; open calls settle before idle.
23. Stale idle before acceptance -> ignored; tracker completes only after acceptance and final idle.

Wire and integration cases: >64 MiB frame -> closed framing error; Int(1) and Str("1") -> distinct; 7.0 and method with null id -> `-32600`; batch -> `-32600`; unaddressed error -> `DropUnaddressedError` without response; invalid params preserve valid ID; malformed peer error -> `-32603`; `Patch::Set` metadata containing null deletes that key; observer and hub preserve wire order; shutdown fails pending calls once; unknown enum payload round-trips.

Property tests (`proptest` `=1.9.0`, mandatory per `design-aiagents-acp.md` §8.1): JSON-RPC `encode_message`/`parse_message` round-trip, `RequestId` namespace disjointness, `LineBuffer` bounded chunking across arbitrary splits, `Patch<T>`/`apply_metadata` laws, `select_version` highest-compatible selection, and `ToolCallStatus` rank monotonicity/settlement.

Run implementation checks from the workspace root (`--locked`): `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo check -p noko-acp --lib --locked`; `CARGO_TERM_QUIET=true cargo fmt -p noko-acp -- --check`; `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-acp --all-targets --locked -- -D warnings`; `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-acp --locked`. Verify D12 user-facing strings, D20 plugin terminology, `noko-archtest`, and `< 1000` lines per `.rs` file.

## Completion Criteria

- [ ] Every module and task implemented under `crates/sdk/noko-acp` via child plans `p1-01-workspace-sdk-scaffold` and `p1-02-noko-acp`, with no dependency on core runtime internals.
- [ ] All design contracts, listed input-to-output cases, and `proptest` property suites pass under locked `nextest`.
- [ ] Formal models above traced to implementation tests; build, fmt, nextest, and clippy `-D warnings` pass.
- [ ] Naming, environment isolation, plugin boundary, `unsafe_code = "forbid"`, and `< 1000` line checks pass.

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; implementation remains future work.
**Tasks In Progress**: None.
**Blockers**: None for planning.

## Related Plans

- **Depends On**: Wave 1 workspace capabilities through consumer-side interfaces.
- **Next**: Phase 2 AI Agents implementation plans; runtime integration is downstream.
