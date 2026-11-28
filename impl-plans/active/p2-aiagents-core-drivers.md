# AI Agents Core and Drivers Implementation Plan

**Status**: Ready
**Design Reference**: [AI Agents](../../design-docs/specs/design-aiagents-acp.md#5-subsystem-4-ai-agents-runtime-drivers-utilities-embedding-and-cli-noko-ai-agents), sections 5.1, 5.2, 6 and 7.2
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

## Design Document Reference

### Summary
Implement the session-oriented agent core, routing, policy, process, CLI and HTTP drivers according to the binding design contracts below.

### Scope
Included: core and Claude Code, Cursor CLI, OpenAI, Anthropic, Gemini, OpenRouter and Cursor API drivers in `crates/noko-ai-agents`. Excluded: Rust production code during planning; Codex and Antigravity drivers, agent/CLI integration, utilities and Phase 6 adapter implementation belong to their respective downstream plans.

## Modules

Eight groups partition the crate; split files by domain and keep each Rust file below 1,000 lines. Dependencies on Wave 1 capabilities are consumer-side traits, not unratified crate names.

### 1. Core: `crates/noko-ai-agents/src/core/`
**Status**: NOT_STARTED
```rust
pub const AGENT_PROTOCOL_VERSION: &str = "1.0";
pub enum Vendor { ClaudeCode, Codex, Cursor, Antigravity, CursorApi, OpenAi, Anthropic, Gemini, OpenRouter }
pub struct SessionConfig { pub vendor: Vendor, pub env: EnvMap, pub cursor_api: Option<CursorApiOptions> }
pub struct TurnInput;
pub struct TurnResult { pub vendor_session_id: Option<String> }
pub struct RetryPolicy { pub max_attempts: u32, pub initial_delay_ms: u64, pub max_delay_ms: u64 }
pub struct ChildEnvironment;
```
- [ ] Define validated types, redacted environment, protocol checks and total capability predicates.

### 2. Routing: `crates/noko-ai-agents/src/routing.rs`
**Status**: NOT_STARTED
```rust
pub struct ProviderConfiguration { pub name: String, pub base_url: Url, pub api_key_env: Option<EnvVarName> }
pub fn validate_provider(provider: &ProviderConfiguration) -> Result<(), ProviderError>;
pub fn codex_configuration_overrides(provider: &ProviderConfiguration) -> Vec<String>;
pub fn claude_code_environment(provider: &ProviderConfiguration, env: &EnvMap) -> Result<ChildEnvironment, ProviderError>;
```
- [ ] Validate routing, aliases and reserved variables, and implement MCP v1/v2 mapping.

### 3. Policy: `crates/noko-ai-agents/src/policy.rs`
**Status**: NOT_STARTED
```rust
pub enum ToolPolicyPreset { NoTools, WebSearch }
pub enum PolicyError { TemplateResolutionFailed, PolicyBlocked, InvalidInput }
pub fn resolve_arguments(templates: &[String], trusted: &TemplateValues, merged: &TemplateValues) -> Result<Vec<String>, PolicyError>;
```
- [ ] Implement preset matrix, arguments and pre-render fail-closed trusted binding validation.

### 4. Executor: `crates/noko-ai-agents/src/executor.rs`
**Status**: NOT_STARTED
```rust
pub trait Executor: Send + Sync { async fn open_session(&self, config: SessionConfig, client: ClientHandle) -> Result<Box<dyn Session>, AgentError>; }
#[async_trait::async_trait]
pub trait Session: Send { async fn prompt(&mut self, input: TurnInput, sink: &dyn EventSink) -> Result<TurnResult, AgentError>; async fn interrupt(&mut self) -> Result<(), AgentError>; fn vendor_session_id(&self) -> Option<&str>; async fn close(&mut self) -> Result<(), AgentError>; }
pub trait ReadinessChecker { async fn readiness(&self, params: ReadinessParams) -> Result<Readiness, AgentError>; }
#[async_trait::async_trait]
pub trait EventSink: Send + Sync { async fn emit(&self, event: AgentEvent) -> Result<(), AgentError>; }
pub struct ScriptedExecutor;
```
- [ ] Implement readiness, dispatch seams and deterministic scripted fake.

### 5. Process and line exchange: `crates/noko-ai-agents/src/driver/{proc,lineexchange}/`
**Status**: NOT_STARTED
```rust
pub trait ProcessSpawner: Send + Sync { async fn spawn(&self, request: ProcessRequest) -> Result<ChildProcess, ProcessError>; }
pub struct LineExchange;
```
- [ ] Implement group lifecycle, bounded streams, cancellation and line exchange.

### 6. CLI drivers: `crates/noko-ai-agents/src/driver/{cliturn,claudecode,cursor}/`
**Status**: NOT_STARTED
```rust
pub struct CliTurn;
pub struct ClaudeCodeDriver;
pub struct CursorDriver;
pub fn resolve_cursor_effort(model: &str, effort: Effort) -> String;
```
- [ ] Implement commands, event parsing, completed-turn session reuse and adapter handoff.

### 7. HTTP transport: `crates/noko-ai-agents/src/driver/httpturn/`
**Status**: NOT_STARTED
```rust
pub trait HttpTransport: Send + Sync { async fn send(&self, request: HttpRequest) -> Result<HttpResponse, TransportFailure>; }
pub enum DispatchStage { BeforeSend, Sending, Response }
pub enum RetryDecision { Retry, Stop, Unknown }
pub fn decide(stage: DispatchStage, bytes_written: bool, safe_method: bool) -> RetryDecision;
```
- [ ] Implement bounded SSE and strict dispatch-certainty retry gate with no response-stage replay.

### 8. HTTP vendors: `crates/noko-ai-agents/src/driver/{openai,anthropic,gemini,openrouter,cursorapi}/`
**Status**: NOT_STARTED
```rust
pub struct CursorApiOptions { pub repository_url: Option<String>, pub starting_ref: Option<String>, pub work_on_current_branch: Option<bool>, pub auto_create_pr: Option<bool> }
pub struct CursorApiDriver;
```
- [ ] Implement all five endpoint/auth/event contracts and preserve `Some(false)` in Cursor serialization.

## Binding Design Contracts

### 5.1 Core Types, Vendor Catalog, Provider Routing, and Policy Resolution

- **Protocol Version**: `AGENT_PROTOCOL_VERSION = "1.0"` (checked by `Execute`, `Readiness`, `Models`, `SubscriptionUsage`, `Transcribe`; distinct from ACP v1/v2).
- **Vendor Enum (all 9 vendors, ordered)**:
  - **CLI (`is_cli() == true`)**: `ClaudeCode` (`claude-code`, default `claude`), `Codex` (`codex`, default `codex`), `Cursor` (`cursor`, default `cursor-agent`), `Antigravity` (`antigravity`, default `agy`).
  - **API (`is_cli() == false`)**: `CursorApi` (`cursor-api`), `OpenAi` (`openai`), `Anthropic` (`anthropic`), `Gemini` (`gemini`), `OpenRouter` (`openrouter`).
  - Capability predicates (total over `Vendor`): `supports_mcp` (`ClaudeCode | Codex`), `supports_models` (`!is_cli()`), `supports_usage` (`ClaudeCode | Codex`), `supports_transcription` (`OpenAi | Gemini | OpenRouter`).
- **Provider Configuration & Routing**:
  - `ProviderConfiguration { name, base_url, api_key_env: Option<EnvVarName> }`: validated in order `name` (`^[a-z0-9][a-z0-9_-]*$`, len `1..=64`), `base_url` (HTTPS or loopback-only HTTP `localhost`/`127.0.0.1`/`::1`, no userinfo/query/fragment, valid UTS 46 / Punycode host), `api_key_env` (valid env var identifier and not in reserved runtime env names).
  - Bare `--base-url` without `--provider-name` on `codex` or `claude-code` selects implicit provider `"custom"` and model `"custom"`.
  - Built-in OpenRouter presets: `https://openrouter.ai/api/v1` (Codex) and `https://openrouter.ai/api` (Claude Code), default env `OPENROUTER_API_KEY`.
  - `codex_configuration_overrides(provider)` emits ordered `-c` strings (`model_provider`, `.name`, `.base_url`, optional `.env_key` — never secret values).
  - `claude_code_environment(provider, env)` returns redacted `ChildEnvironment` setting `ANTHROPIC_BASE_URL`, `ANTHROPIC_AUTH_TOKEN` (error naming var only if empty/missing), and clearing `ANTHROPIC_API_KEY=""` unless `api_key_env == "ANTHROPIC_API_KEY"`.
- **Tool-Policy Presets & Template Resolution (carried from `RielaCore`)**:
  - Presets: `NoTools`, `WebSearch`. Support matrix: both for `codex-agent`, `claude-code-agent`, `official-openai`, `official-anthropic`, `official-gemini`; `NoTools` only for `official-cursor`; neither for `cursor-cli-agent`, `antigravity-agent`, or `(WebSearch, official-cursor)`.
  - `codex_preset_arguments(preset, session_reuse, keep_client_mcp)`: emits `--ignore-user-config`, `--ignore-rules`, `--strict-config`, `-c web_search="disabled"|"live"`, `-c tools.experimental_request_user_input.enabled=false`, `-c tools.update_plan.enabled=false`, `-c mcp_servers={}` (omitted only when `NoTools && keep_client_mcp`), `--skip-git-repo-check`, `--ephemeral` (only when `!session_reuse`), and `--disable <f>` for all 18 disabled features (`apps`, `auth_elicitation`, `browser_annotation_api`, `browser_use`, `browser_use_external`, `browser_use_full_cdp_access`, `computer_use`, `goals`, `image_generation`, `in_app_browser`, `memories`, `plugin_sharing`, `plugins`, `remote_plugin`, `shell_tool`, `unified_exec`, `unified_exec_tty`, `view_image`).
  - `claude_preset_arguments(preset, keep_client_mcp)`: emits `--tools ""|"WebSearch"`, optional `--allowedTools WebSearch`, `--strict-mcp-config`, optional `--mcp-config '{"mcpServers":{}}'`, `--disable-slash-commands`, `--setting-sources ""`.
  - Trusted-variable template resolution (matching `riela/Sources/RielaCore/AgentToolPolicyResolution.swift:34-65`): tool-policy argument templates may bind ONLY author/operator-controlled `node_variables` and `workflow_input` (`runtimeVariables.*`), NEVER upstream model/step output. Before rendering or vendor dispatch, every referenced template path MUST resolve in the trusted source to a **present, non-null** value; any missing key or `null` value MUST fail closed with `TemplateResolutionFailed` (never substituting an empty string or falling back to a default). If the same path resolves to a different value in the merged prompt variables (upstream step output shadowing), fail closed with `PolicyBlocked`. All rendered arguments (literal or templated) reject NUL bytes and length `> 65_536` UTF-8 bytes (`InvalidInput`); literal arguments with zero template references pass through without injection checks; templated arguments additionally reject injected `\n`/`\r` (not present in the raw template) and `{{...` templates rendering to a leading `-` option (`PolicyBlocked`).
- **Executor Contract & Readiness**:
  - Session-oriented `Executor::open_session(cfg, client_handle) -> Box<dyn Session>` where `Session` supports `prompt(turn_input, sink)`, `interrupt()`, `vendor_session_id()`, `close()`.
  - `ReadinessChecker::readiness(params)`: checks `ProtocolVersion` first (`unsupported protocol version`), then CLI executable lookup (`PATH` from `EnvMap`, ignoring empty segments) or API credential env var presence (non-empty, never exposing value).
- **MCP Pass-Through**:
  - v1 accepts stdio (`type` absent or `"stdio"`, non-empty `command`), silently ignoring servers on non-MCP vendors; v2 accepts ONLY `stdio` with absolute `command`, unique names, and rejects non-empty lists on unsupported vendors (`-32602`).
  - Renders `--mcp-config <json>` for Claude Code and `-c mcp_servers.<sanitized_key>.{command,args,env}=...` for Codex.

### 5.2 Core CLI and HTTP Drivers

- **Process Contract (`driver::proc`, `lineexchange`)**: Replaces C `GatewayProcessNative` with native Rust Unix process-group lifecycle (`setsid`/`setpgid`, `SIGTERM` -> grace -> `SIGKILL` on group, `128 + signal` exit codes, 16 MiB bounded output per stream, 2 KiB stderr tail on interactive children).
- **CLI Drivers (`cliturn`, `claudecode`, `cursor`)**:
  - One child process per turn; `Session` tracks `vendor_session_id` (updated only on completed turn); `interrupt()` returns `InterruptUnsupported` so caller cancels token and kills process group.
  - **Claude Code**: `claude -p --output-format stream-json --include-partial-messages --verbose [--resume <id>] --model <m> <args...> <mcp...>`, prompt on stdin, parses `stream_event`/`assistant`/`user`/`result`, `TodoWrite` -> `PlanEvent`, main-thread context usage, titles capped at 120 chars.
  - **Cursor CLI (`driver::cursor`) and `cursor-cli-agent` Adapter Handoff** (source-backed by `riela/Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:788-913` and `AdapterUtilities.swift:122-138`):
    - Command: `cursor-agent --print --output-format stream-json [--resume <id>] --model <m> <args...> -- <system+prompt>`, empty stdin, parses `subtype == "delta"`, `result`/`text` snapshots, and `tool_call` activity events.
    - Workflow adapter handoff (owned by Phase 6 adapter; inputs accepted by `SessionConfig`):
      - Executable precedence: `node.variables["cursorExecutable"]` -> `NOKO_CURSOR_CLI_AGENT_EXECUTABLE` (legacy fallback `RIELA_CURSOR_CLI_AGENT_EXECUTABLE`) -> default `cursor-agent`.
      - Ordered vendor argv assembled by the adapter and forwarded verbatim in `SessionConfig.arguments`: `[--sandbox <agentSandbox>]` (when set), repeatable `[--image <path>]` (for resolved image paths), `agentToolPolicyArguments` (`policy.additionalArguments + policy.cursorArguments`), and `node.variables["cursorAdditionalArgs"]`.
      - Effort-suffix model resolution (matching `riela/Sources/RielaAdapters/AgentGatewayNodeAdapter.swift:893-913`): when `effort` is set, the model does NOT start with `composer-`, and the model contains `-` (otherwise returned unchanged), the adapter strips any trailing `-fast` (preserving it at the end) to form `base`, matches the GPT-5.5 family strictly as `base == "gpt-5.5" || base.starts_with("gpt-5.5-")` (`uses_extra_high`), and sets `requested = "extra-high"` when `effort == xhigh && uses_extra_high` else `effort.raw_value`:
        1. *Replacement first*: if `base` ends with `-extra-high` or its final `-`-delimited token is a recognized effort token (`none | low | medium | high | xhigh | max`), replace that suffix with `requested` (including for `effort == medium`, e.g., `claude-sonnet-4-high-fast` + `medium` -> `claude-sonnet-4-medium-fast`) and re-append any `-fast`.
        2. *Append second*: only when no recognized effort suffix was present, omit appending `medium` when `!uses_extra_high` (leaving e.g. `claude-sonnet-4-fast` unchanged); otherwise append `-{requested}` plus any `-fast` (e.g., `gpt-5.5-fast` + `medium` -> `gpt-5.5-medium-fast`, `gpt-5.5` + `xhigh` -> `gpt-5.5-extra-high`).
      - Session reuse: `--resume <vendor_session_id>` continues a CLI conversation across turns (updated on completed turns).
      - Restrictions: no MCP pass-through, no tool-policy preset expansion (`noTools`/`webSearch` rejected), no API model listing (`-32020`), no subscription usage (`-32040`).
- **HTTP Drivers (`httpturn`, `openai`, `anthropic`, `gemini`, `openrouter`, `cursorapi`)**:
  - Incremental SSE streaming on all platforms over `reqwest` (no redirects `Policy::none()`, no cookies, 60s idle timeout, 16 MiB line cap, 64 KiB error read, redacted 500-char excerpt `-32010`).
  - **Fail-Closed Retry Gate (`WriteRetry` Dispatch Certainty, D1-D13/D21)**: governed strictly by `NokoSpec.Common.WriteRetry.decide(stage, bytes_written, safe_method)` (`stage: BeforeSend | Sending | Response`, `bytes_written: bool`, `safe_method: bool` = explicit retry-safe classification) with bounded exponential backoff (`RetryPolicy` clamped to `max_attempts` in `1..=10`, delays in `0..=60_000ms`, delay `min(initial * 2^(attempt-1), max)`):
    1. *Verified pre-dispatch failure with explicit retry-safe classification* (`stage == BeforeSend && !bytes_written && safe_method`, e.g., DNS/connect/TLS failure before any request bytes are transmitted on an attempt explicitly classified retry-safe): returns `Decision::Retry` and retries up to `max_attempts` with bounded exponential backoff.
    2. *Pre-dispatch failure without explicit retry-safe classification* (`!bytes_written && !safe_method`): returns `Decision::Stop` (`unsafe_never_retries`) and fails closed (`-32010`) with **zero replay**.
    3. *Transport failure after possible transmission* (`bytes_written == true`, including a connection drop after sending a provider POST and before the first SSE event, or mid-stream): returns `Decision::Unknown` (`written_never_retries`) as an unknown-outcome failure (`-32010` / transport error) with **zero replay**, guaranteeing at most one POST is transmitted.
    4. *Received HTTP error response (`stage == Response`, including `408 | 409 | 429 | 500..=599` or any non-2xx)*: **zero response-stage replay** for all listed AI Agents POSTs (`decide .response false _ = .stop`, `decide .response true _ = .unknown`); fails closed (`-32010`) with no provider-specific response-stage replay exception (and never retries after any SSE event is emitted). `cursor-api` additionally enforces single-attempt execution (`safe_method = false`, zero retries even on pre-dispatch errors) and redirect refusal (`Policy::none()`).
  - Exact vendor endpoints & auth:
    - `openai`: `POST /responses`, `Bearer`, `previous_response_id` on reuse, `tools: [{type: "web_search"}]`, data-URL images (`<= 20 MiB`).
    - `anthropic`: `POST /messages`, `x-api-key` + `anthropic-version: 2023-06-01`, `max_tokens` default `4096`, `web_search_20250305`.
    - `gemini`: `POST /models/<m>:streamGenerateContent?alt=sse&key=<k>` (key redacted from all URLs/errors), leading user content for system prompt, `google_search`.
    - `openrouter`: `POST /chat/completions`, `Bearer`, `stream_options.include_usage`, `plugins: [{id: "web"}]`.
    - **`cursor-api` (`driver::cursorapi`, Cursor Cloud Agents)** (source-backed by `vemna/internal/aiagents/driver/cursorapi/request.go:13-48`, `driver.go:1-50`, and `AgentGatewayNodeAdapter.swift:947-958`):
      - Single non-streaming `POST <base>/agents` with `Basic base64("<key>:")` auth (`CURSOR_API_KEY` default) and **no retries**.
      - Typed options (`CursorApiOptions` on `SessionConfig`, populated by CLI flags `--cursor-*` or adapter env `CURSOR_REPOSITORY_URL`, `CURSOR_STARTING_REF`, `CURSOR_WORK_ON_CURRENT_BRANCH`, `CURSOR_AUTO_CREATE_PR`):
        - `repository_url: Option<String>` (non-empty) and optional `starting_ref: Option<String>` (non-empty) serialize into `"repos": [{"url": ..., "startingRef": ...?}]` (omitted if `repository_url` is absent/empty).
        - `work_on_current_branch: Option<bool>` and `auto_create_pr: Option<bool>`: `None` is omitted from JSON; **`Some(false)` MUST be serialized explicitly as `false`** (distinct from absence).
      - Execution & result handoff: `vendor_session_id` is NOT reused (every turn creates a new cloud agent); emits one `agent.created` snapshot event whose text is `result` when present else a summary of `id`/`status`/`latestRunId`/`url`, and returns `vendor_session_id = id` in `TurnResult`.
      - Restrictions: rejects image inputs and `web_search` with `-32602`; supports `noTools` preset only (rejects `webSearch`).


## Cross-Cutting Constraints and Formal Traceability

D12 prohibits gateway in user-facing CLI names, help, SDL, errors and log prose. D14 requires `noko`/`noko-*`, canonical `NOKO_*`, legacy aliases confined to `env.rs`, and failure on conflicting nonempty canonical and legacy values. D15/D19 use Rust-native types, `serde_json`, structured concurrency and errors rather than Swift/Go quirks. D20 uses plugin terminology and standalone `noko-*` CLIs plus `noko-plugin.toml` subprocess actions, with shared kits independent of core internals. D21 fixes upstream defects. Libraries require explicit `EnvMap` and never read `std::env`; empty maps are valid. Only composition roots snapshot the environment. Secrets and child environment values are redacted before truncation. Downstream CLI must reject `--permissions` with `--agent` as exit-2 usage error in either flag order, before spawn.

Trace `AgentDriverPolicy` in `formal/NokoSpec/Agents/AgentDriverPolicy.lean`: `dispatch_total_and_injective`, `readiness_iff_version_and_resource`, `mcp_implies_cli`, `permissions_with_agent_rejected`, `missing_env_always_rejected`, `reserved_env_rejected_in_provider`, `permission_policy_only_selects_offered`, `preset_support_sound`, `template_missing_or_null_rejected`, `template_injection_blocked`, and `transcription_classification_precedence`. CLI/permission/transcription integration belongs to the sibling agent/CLI plan. Trace HTTP gate to `formal/NokoSpec/Common/WriteRetry.lean` including `written_never_retries`, `unsafe_never_retries`, and `unknown_never_retries`.

## Module Status

| Group | Path | Status | Tests |
|---|---|---|---|
| Core | `crates/noko-ai-agents/src/core/` | NOT_STARTED | Pending |
| Routing | `crates/noko-ai-agents/src/routing.rs` | NOT_STARTED | Pending |
| Policy | `crates/noko-ai-agents/src/policy.rs` | NOT_STARTED | Pending |
| Executor | `crates/noko-ai-agents/src/executor.rs` | NOT_STARTED | Pending |
| Process | `crates/noko-ai-agents/src/driver/{proc,lineexchange}/` | NOT_STARTED | Pending |
| CLI | `crates/noko-ai-agents/src/driver/{cliturn,claudecode,cursor}/` | NOT_STARTED | Pending |
| HTTP turn | `crates/noko-ai-agents/src/driver/httpturn/` | NOT_STARTED | Pending |
| HTTP vendors | `crates/noko-ai-agents/src/driver/{openai,anthropic,gemini,openrouter,cursorapi}/` | NOT_STARTED | Pending |

## Dependencies

| Feature | Depends On | Status |
|---|---|---|
| Core and policy | Consumer traits, ACP types | Planned |
| CLI and HTTP drivers | Core, process or HTTP consumer traits | Planned |
| Adapter and host integration | Driver contracts | Downstream |

## Tasks

1. **TASK-001**: Core and routing; test all nine vendors, protocol versions, capability predicates, provider validation, reserved names, custom/OpenRouter routing and MCP v1/v2.
2. **TASK-002**: Policy (parallelizable with TASK-001); test support matrix, exact preset argv and all 18 disabled features; distinguish missing/null, shadowing, newlines, leading option, NUL and size errors.
3. **TASK-003**: Executor and fake (depends on TASK-001); test readiness order, lifecycle and redaction.
4. **TASK-004**: Process and line exchange (parallelizable with TASK-002); test process group termination, signal status, caps, stderr tail and cancellation.
5. **TASK-005**: Claude Code and Cursor CLI (depends on TASK-001/003/004); test argv, streaming events, session reuse and adapter inputs. Verify `claude-sonnet-4-high-fast` plus medium becomes `claude-sonnet-4-medium-fast`, while unsuffixed medium is omitted for non-GPT-5.5; verify strict `gpt-5.5-` family matching and xhigh mapping.
6. **TASK-006**: HTTP turn (depends on TASK-001); test every WriteRetry stage/bytes/safe combination, bounded backoff, zero response-stage and post-write replay, SSE limits, redirects and redaction before truncation.
7. **TASK-007**: HTTP vendors (depends on TASK-006); test endpoints, auth, requests, events, image limits and error mappings; Cursor API single attempt, `Some(false)`, no reuse, snapshot and unsupported inputs.
8. **TASK-008**: Integration and quality gates (depends on TASK-001 through TASK-007); verify seams and cross-cutting constraints without taking over sibling plans.

## Completion Criteria

- [ ] All eight module groups implemented with exact design contracts.
- [ ] Unit and integration tests cover the listed matrices and remediations.
- [ ] `CARGO_TERM_QUIET=true cargo test -p noko-ai-agents` passes.
- [ ] `CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --all-targets -- -D warnings` and `CARGO_TERM_QUIET=true cargo build -p noko-ai-agents` pass.
- [ ] Environment isolation, naming, plugin boundaries and formal traceability verified.

## Progress Log

### Session: 2026-11-28
**Tasks Completed**: Plan authored; Rust implementation remains pending.
**Blockers**: None.

## Related Plans

- **Depends On**: ACP plan and Wave 1 foundation capabilities via consumer-side traits.
- **Next**: `p2-aiagents-codex-antigravity.md` and `p2-aiagents-agent-cli-embed.md`; Phase 6 adapter owns the Cursor handoff.
