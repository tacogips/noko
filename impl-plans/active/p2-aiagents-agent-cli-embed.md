# Agent, Utilities, CLI and Embedding Implementation Plan

**Status**: Ready  
**Design Reference**: [AI Agents design](../../design-docs/specs/design-aiagents-acp.md) sections 1, 5.5, 6, 7.2; [decisions](../../design-docs/specs/decisions.md) D1-D21  
**Created**: 2026-11-28  
**Last Updated**: 2026-11-28

## Design Document Reference

Implement the dual-stack agent, bridges, utilities, in-process host and embeddable CLI in `crates/noko-ai-agents`, plus a thin `crates/noko-ai-agents-cli` composition root. ACP and core drivers are owned by related plans; consume small `HttpTransport`, `ProcessRunner`, `ProcessSpawner`, `PrivateStorage`, and `Clock` traits rather than unratified foundation crate names.

D12 forbids gateway in user-facing CLI names, help, SDL, logs and errors; legacy wire keys and pricing directory are compatibility-only. D14 uses `noko-*` and `NOKO_*`, legacy aliases confined to `env.rs`, with conflicting nonempty values rejected. D15/D19 require Rust-native types and behavior, not Swift/Go quirks. D20 uses plugin terminology, loosely coupled official plugin crates and standalone CLIs. D21 remedies upstream defects. Libraries require explicit `EnvMap` and never access `std::env`; binary snapshots it once. Reject reserved host runtime `NOKO_*`, `RIELA_*`, `VEMNA_*` names in provider apiKeyEnv. Redact secrets before truncation; keep Rust files below 1,000 lines.

## Modules

### 1. Agent and bridges

`crates/noko-ai-agents/src/agent.rs`

```rust
pub struct Agent;
pub struct StreamBridge;
pub struct PermissionBridge;
pub struct ResultMeta { pub vendor: String, pub model: Option<String>, pub result_text: String, pub vendor_session_id: Option<String>, pub usage: Option<Usage> }
```

- [ ] Implement `acp::V1Agent` and `acp::V2Agent` over one mutex-protected session table; support close/delete/list/resume/replay, idempotency and held-prompt cancellation semantics of ACP design section 2.5. Preserve compatibility metadata `agentGateway` v1, `io.github.tacogips/agentGateway` v2 and `_meta.permissionMode`.
- [ ] StreamBridge prefixes turn IDs `t<n>-` for tool calls/plans, deduplicates growing snapshots against deltas, makes tool-call status monotonic and settles all open calls at turn end; emit usage_update only if used and attributed window size are both known.
- [ ] PermissionBridge flushes ordered stream barrier before session/request_permission, brackets v2 with requires_action/running, maps cancellation, errors, `-32601` and PermissionNone to Cancelled; never select unoffered options. Preserve HomeKept unwrapped on close.

### 2. Subscription usage

`crates/noko-ai-agents/src/utilities/usage.rs`

```rust
pub struct SubscriptionUsage;
pub async fn subscription_usage(vendor: Vendor, env: &EnvMap) -> Result<SubscriptionUsage, AgentError>;
```

- [ ] Use stdio only: Claude Code `control_request: get_usage`, Codex app-server `account/rateLimits/read`; never read credentials or call HTTP. Classify 300-minute fiveHour, 10080-minute weekly and other windows; derive status, limitHit, nextResetAt. Test all windows, errors and no credential/network access.

### 3. Models and pricing

`crates/noko-ai-agents/src/utilities/models.rs`

```rust
pub enum PricingMode { Auto, Offline, Off }
pub async fn list_models(vendor: Vendor, pricing: PricingMode, env: &EnvMap) -> Result<Vec<Model>, AgentError>;
```

- [ ] GET `<base>/models` for API vendors; CLI vendors return `-32020`. Set 15s timeout, 64 MiB limit and `Policy::none()` redirects. Pricing lookup LiteLLM then fallback table then embedded `model-prices.json`; auto/offline/off, cache `<cache_dir>/noko-ai-agents/`, read-only legacy fallback `agent-gateway/`. Pricing failure never fails listing. Test cache, fallback, bounds and redirects.

### 4. Decisions and replay safety

`crates/noko-ai-agents/src/utilities/decisions.rs`

```rust
pub enum DecisionKind { Choice, Score, Noul }
pub async fn decide(request: DecisionRequest, transport: &dyn HttpTransport) -> Result<Decision, AgentError>;
```

- [ ] OpenRouter POST `<base>/decisions` validates choice, score, noul requests (`-32602`) and responses (`-32031`). Invoke `NokoSpec.Common.WriteRetry.decide` semantics directly: bounded exponential retry only for verified `stage == BeforeSend && !bytes_written && safe_method`; unclassified pre-dispatch stops; response stage never replays; bytes written yields unknown-outcome `-32030` without replay. Exercise safe and unclassified pre-send, post-transmission disconnect, HTTP responses and bounded backoff with call-count assertions. No inference from absence of response alone.

### 5. Transcription

`crates/noko-ai-agents/src/utilities/transcription.rs`

```rust
pub async fn transcribe(request: TranscriptionRequest, env: &EnvMap, transport: &dyn HttpTransport) -> Result<Transcript, AgentError>;
```

- [ ] Support openai, gemini, openrouter; others `-32021`. Validate before I/O in exact order: vendor, protocolVersion, timeout, credential, cancellation, local `Path` file <= `25_000_000` bytes, MIME. One request, no retry, `Policy::none()`.
- [ ] Classify quotaExhausted, rateLimited, serverError, authFailed, invalidRequest, transport, unknown; vendor quota/rate codes precede generic status, 401/403 auth, 5xx server. Parse Retry-After. Redact the complete body before truncating 500-byte excerpt or 16,384-byte rawBody. Test precedence, validation order, limits and secret spanning truncation boundary. Remote URLs and non-HTTP response types are unrepresentable; Swift-specific ownership pre-spawn test is not ported.

### 6. In-process host

`crates/noko-ai-agents/src/inproc.rs`

```rust
pub struct Host;
pub struct HostOptions { pub env: EnvMap }
impl Host { pub async fn close(&mut self, timeout: std::time::Duration) -> Result<(), AgentError>; }
```

- [ ] Connect ACP server and client through `MemoryPipe`, with optional `wrap_client_transport`; require EnvMap, permit explicitly empty map, reject missing at builder/FFI seam. Do not auto-close pipe on turn completion/error; allow permission cancellations to drain.
- [ ] Idempotent `Host::close(timeout)` strictly: agent.close (propagate CodexError::HomeKept unwrapped), client.close, await server connection then server.close, await client read loop. Test order, repeated close, timeout, cancellation draining and HomeKept propagation.

### 7. CLI library and composition root

`crates/noko-ai-agents/src/cli.rs`, `crates/noko-ai-agents-cli/src/main.rs`

```rust
pub async fn run(args: Vec<String>, env: EnvMap) -> i32;
```

- [ ] Implement server, client, readiness, models, subscription-usage, transcribe, decide; exit 0 for success/end_turn/ready/help/version, 1 runtime/RPC/unavailable/non-end_turn, 2 usage. `--permission <cancel|allow|reject>` selects responder and is valid with external `--agent`; `--permissions <none|ask>` selects embedded mode. Reject `--permissions` with `--agent` in both orders as exit-2 `UsageError: --permissions cannot be combined with --agent`, before spawn or session I/O.
- [ ] `--prompt-blocks -` reads nonempty ACP ContentBlock JSON array and takes precedence over prompt/images; reject nonarray/empty. Otherwise require prompt, `--prompt -` reads UTF-8 stdin and rejects invalid UTF-8; append repeatable image path and MIME/base64 data blocks after text.
- [ ] Embedded `--session-id` passes vendorSessionId in session/new metadata keyed by negotiated version; external `--agent` suppresses it. Default v1 initialize/new/blocking prompt; `--acp-version 2` negotiates v2 with v1 fallback, v2 collects until idle, end_turn succeeds and error writes agent error code/message to stderr with exit 1.
- [ ] Embedded mode uses inproc Host without self-reexec. External path resolves against EnvMap PATH, default `/usr/bin:/bin`, passes args after `--`, relays child stderr. Both wrap transport with echo decorator writing each incoming NDJSON frame verbatim plus newline to stdout in arrival order before processing; diagnostics and teardown warnings stay on stderr. Cancellation still performs bounded 10s teardown (host close or external stdin close, wait, terminate). Binary snapshots environment once, installs SIGINT/SIGTERM/SIGHUP cancellation with 10s process-group grace and delegates to run.
- [ ] Test both flag orders and no pre-error I/O, prompt precedence and malformed input, resume on negotiated v1/v2 versus external, v2 fallback, ordered raw stdout/stderr, cancellation and teardown.

## Module Status

| Module | File Path | Status | Tests |
|---|---|---|---|
| Agent and bridges | agent.rs | NOT_STARTED | session, stream, permission |
| Usage | utilities/usage.rs | NOT_STARTED | stdio, windows |
| Models | utilities/models.rs | NOT_STARTED | cache, bounds |
| Decisions | utilities/decisions.rs | NOT_STARTED | replay gate |
| Transcription | utilities/transcription.rs | NOT_STARTED | validation, redaction |
| Host | inproc.rs | NOT_STARTED | close ordering |
| CLI | cli.rs, noko-ai-agents-cli/src/main.rs | NOT_STARTED | flags, wire, signals |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| Agent and host | ACP and core driver interfaces | Future implementation |
| Codex usage and HomeKept | Codex driver | Future implementation |
| CLI | Agent, utilities and host | Future implementation |

## Tasks

1. Implement dual-stack agent and bridges; test session lifecycle, stream and permission ordering.
2. Implement usage and models; test transport isolation, pricing fallback and limits.
3. Implement decisions and transcription; test strict replay gating, validation, classifications and redaction.
4. Implement Host and close lifecycle; test ordered shutdown and propagated errors.
5. Implement embeddable CLI and thin binary; exercise flags, negotiation, I/O and cancellation.
6. Verify cross-cutting decisions and formal traceability.

## Completion Criteria

- [ ] All modules and tests above implemented; D12, D14, D15, D19, D20 and D21 enforced.
- [ ] `CARGO_TERM_QUIET=true cargo test`, `CARGO_TERM_QUIET=true cargo build`, and `CARGO_TERM_QUIET=true cargo clippy` pass in future implementation workspace.
- [ ] Trace permission selection, missing environment, flags and transcription precedence to `formal/NokoSpec/Agents/AgentDriverPolicy.lean`; v2 lifecycle, cancellation, FIFO, idempotency, turn and tool-call settlement to `formal/NokoSpec/Protocol/AcpStateMachine.lean`; decisions replay to `formal/NokoSpec/Common/WriteRetry.lean`. Remaining section 7.2 protocol, tool kit and Codex theorems are owned by their respective plans.

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; runtime implementation not started.  
**Blockers**: None for planning.

## Related Plans

- **Depends On**: `p1-acp-protocol.md`, `p2-aiagents-core-drivers.md`, `p2-aiagents-codex-antigravity.md`.
- **Next**: Composition and product integration in downstream phases.
