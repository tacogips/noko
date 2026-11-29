# Agent, Utilities, CLI and Embedding Implementation Plan (Umbrella)

**Status**: Ready (Authorized under `IMPL-02`; delegated to focused child plans `p2-05-agent-inproc`, `p2-08-http-utilities`, and `p2-10-usage-dispatch-cli-bin`)
**Design Reference**: [AI Agents design](../../design-docs/specs/design-aiagents-acp.md) sections 1.1, 1.2, 5.5, 6, 7.2, 8.1 item 3, 8.2 items 5 & 8; [command.md](../../design-docs/specs/command.md) §5; [decisions](../../design-docs/specs/decisions.md) D1–D21
**Created**: 2026-11-28
**Last Updated**: 2026-11-29

## Design Document Reference

Implement the vendor-agnostic dual-stack ACP agent and bridges (`src/agent/`), non-ACP utilities (`src/utilities/{usage,models,decisions,transcription}/`), in-process host (`src/inproc/`), and embeddable CLI (`src/cli/`) inside `crates/ai-agents/noko-ai-agents`, plus the thin standalone CLI binary composition root at `bins/noko-ai-agents/src/main.rs` (`package = "noko-ai-agents-cli"`, `[[bin]] name = "noko-ai-agents"`). Bind directly to landed offline-locked workspace crates (`noko-acp`, `noko-httpx`, `noko-cliargs`, `noko-buildinfo`, `noko-clock`, `noko-redact`, `noko-retry`) with zero `reqwest`, `clap`, `async-trait`, or `sha2`, zero edits to Phase 0/Phase 1 crates, zero `std::env` in library `src/`, zero `"gateway"` in user-facing output (`D12`), `unsafe_code = "forbid"`, and every `.rs` file `< 1000` lines.

- **Child Plan Delegation** (`artifactRoots: ["target", ".mise/cache"]`, disjoint `writePaths`):
  - Wave 3: `impl-plans/completed/p2-05-agent-inproc.md` (`src/agent/`, `src/inproc/`, `tests/agent_inproc/`; depends on `p2-01` and `p2-02` for `routing::mcp::validate_mcp_servers`).
  - Wave 3: `impl-plans/active/p2-08-http-utilities.md` (`src/utilities/{models,decisions,transcription}/`, `assets/model-prices.json`, `tests/http_utilities.rs`).
  - Wave 4: `impl-plans/completed/p2-10-usage-dispatch-cli-bin.md` (`src/utilities/usage/`, `src/driver/dispatch/`, `src/cli/`, `tests/cli_and_usage/`, `bins/noko-ai-agents/src/main.rs`, `bins/noko-ai-agents/tests/cli_binary.rs`).

## Modules

### 1. Agent and bridges: `crates/ai-agents/noko-ai-agents/src/agent/` (`p2-05`)
- [ ] Implement `noko_acp::server::{V1Agent, V2Agent}` over one mutex-protected session table + `TurnCoordinator` with race-free `Agent::attach_conn` (watch/one-shot gate awaited before outbound sends). Advertise `agentCapabilities.sessionCapabilities.list` (v1) and `agentCapabilities.session.delete` (v2) in `initialize`, parse `session/new` `mcpServers` via `routing::mcp::validate_mcp_servers(AcpMcpMode::V1|V2, ...)` into `SessionConfig.mcp_servers`, and preserve `agentGateway` (v1), `io.github.tacogips/agentGateway` (v2), and `_meta.permissionMode`.
- [ ] `StreamBridge`: `t<n>-` turn scoping, snapshot dedup, monotonic tool-call status + turn-end settlement, `usage_update` only when both `used` and `size` are known.
- [ ] `PermissionBridge`: connection-wide capacity-1 `permission_slot: Semaphore` + `permission_abandoned: AtomicBool` coordinated BEFORE `conn.call` (waiting callers cancel immediately with zero `Conn.pending` entries; stream-before-permission FIFO barrier on `Conn`; responsive replies release slot with `permission_abandoned == false`; silent-peer grace expiry drops `Conn::call` future and stores `permission_abandoned = true` BEFORE releasing `permission_slot`, capping unresolved abandoned senders in `Conn.pending` at `<= 1` even under two-session overlap; queued/subsequent attempts settle immediately to `Cancelled` with zero `conn.call` until owner `conn.close()` drains it; late approvals never grant cancelled turns). Preserve `CodexError::HomeKept` unwrapped on `Agent::close`.

### 2. Subscription usage: `crates/ai-agents/noko-ai-agents/src/utilities/usage/` (`p2-10`)
- [ ] Stdio-only (`claude-code` `control_request: get_usage`, `codex` `account/rateLimits/read`), never reading credentials or calling HTTP; `300m` `FiveHour`, `10080m` `Weekly`, `Other`; `-32040` for unsupported vendors.

### 3. Models and pricing: `crates/ai-agents/noko-ai-agents/src/utilities/models/` (`p2-08`)
- [ ] `GET <base>/models` via `driver::httpturn` (`RedirectPolicy::RefuseRedirects` + full-class `3xx` rejection, `15s` timeout, `64 MiB` cap; `-32020` for CLI vendors). Pricing `auto|offline|off`: LiteLLM -> fallback -> embedded `assets/model-prices.json`, cache `<cache_dir>/noko-ai-agents/` + read-only legacy `agent-gateway/`. Pricing failure never fails listing.

### 4. Decisions and replay safety: `crates/ai-agents/noko-ai-agents/src/utilities/decisions/` (`p2-08`)
- [ ] OpenRouter `POST <base>/decisions` (`choice|score|noul`), `-32602` request / `-32031` response validation, strict `NokoSpec.Common.WriteRetry.decide` gate (zero post-write or response-stage replay; unknown-outcome `-32030`).

### 5. Transcription: `crates/ai-agents/noko-ai-agents/src/utilities/transcription/` (`p2-08`)
- [ ] `openai|gemini|openrouter` (`-32021` others); exact 7-step pre-I/O validation order; local `Path` `<= 25_000_000` bytes; single non-retried request with redirects refused; `AgentDriverPolicy.lean` classification precedence; `Retry-After`; redact FULL body BEFORE `500`-byte excerpt and `16_384`-byte `rawBody` truncation.

### 6. In-process host: `crates/ai-agents/noko-ai-agents/src/inproc/` (`p2-05`)
- [ ] Connect `acp::Server` and `acp::Client` over `MemoryPipe` + optional `TransportDecorator`; require explicit `EnvMap`. Never auto-close pipe on turn end/error.
- [ ] Wrap caller `ClientHandler` in `CancellingClientHandler` holding host-owned `host_shutdown: CancellationToken` racing `on_session_update_v1`, `on_session_update_v2`, AND `handle_request` (against BOTH SDK `cancel` and `host_shutdown`, covering enabled v2 `elicitation/complete`'s fresh unlinked token).
- [ ] Idempotent shared-deadline 4-step `Host::close(timeout)` triggering `host_shutdown.cancel()` on entry, ALWAYS polling both `client.close()` and `server_conn.close()` at least once even if step 1 exhausts the budget, prioritizing unwrapped `CodexError::HomeKept`, and returning typed `AgentError::CloseTimeout` on budget expiry.

### 7. CLI library and composition root: `crates/ai-agents/noko-ai-agents/src/cli/`, `bins/noko-ai-agents/src/main.rs` (`p2-10`)
- [ ] Implement `server`, `client`, `readiness`, `models`, `subscription-usage`, `transcribe`, `decide` atop `noko-cliargs` + `noko-buildinfo`; reject `--permissions` with `--agent` in BOTH flag orders as exit-2 `UsageError: --permissions cannot be combined with --agent` BEFORE spawn or session I/O; `--prompt-blocks -` precedence; `--prompt -` UTF-8 validation; embedded vs external `--session-id`; v2 negotiation with v1 fallback; `echo` `TransportDecorator` ordered raw stdout vs stderr isolation; bounded `10s` teardown.
- [ ] Thin `bins/noko-ai-agents/src/main.rs` snapshots `EnvMap` once via `std::env::vars()`, installs `SIGINT`/`SIGTERM`/`SIGHUP` cancellation (10s grace), and delegates to `noko_ai_agents::cli::run`.

## Completion Criteria

- [ ] Child plans `p2-05-agent-inproc`, `p2-08-http-utilities`, and `p2-10-usage-dispatch-cli-bin` completed and verified under `--locked`.
- [ ] `CARGO_TERM_QUIET=true cargo fmt -- --check`, `CARGO_TERM_QUIET=true cargo clippy --workspace --all-targets -- -D warnings`, `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run --workspace --locked`, and `noko-archtest` all exit `0`.

## Progress Log

### Session: 2026-11-28
- **Tasks Completed**: Umbrella plan authored.

### Session: 2026-11-29
- **Tasks Completed**: Normalized umbrella to `crates/ai-agents/noko-ai-agents` and `bins/noko-ai-agents` (`package = "noko-ai-agents-cli"`), locked offline crates (`noko-httpx`, `noko-cliargs`, `noko-buildinfo`), `Agent::attach_conn` gate, single-slot `PermissionBridge` abandonment cap (`<= 1`), `CancellingClientHandler` (`host_shutdown` across updates/requests/elicitation) + guaranteed-polled `Host::close(timeout)`, and child plans `p2-05`, `p2-08`, `p2-10`.
