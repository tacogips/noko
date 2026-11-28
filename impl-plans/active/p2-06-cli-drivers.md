# IMPL-02 Wave 3: CLI Vendor Drivers (CliTurn, Claude Code, Cursor CLI, Antigravity)

**Plan ID**: `p2-06-cli-drivers`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p2-aiagents-core-drivers.md`, `impl-plans/active/p2-aiagents-codex-antigravity.md`
**Depends On**: `p2-01-workspace-core-contracts`, `p2-02-routing-policy`, `p2-03-proc-lineexchange`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1, 5.2, 5.4, 8.1 item 3); `formal/NokoSpec/Agents/AgentDriverPolicy.lean`

---

## 1. Intent, Context, and Ownership

Implement the shared one-child-per-turn CLI execution helper (`src/driver/cliturn/`) and the three streaming CLI vendor drivers — Claude Code (`src/driver/claudecode/`), Cursor CLI (`src/driver/cursor/`), and Antigravity `agy` (`src/driver/antigravity/`) — inside `crates/ai-agents/noko-ai-agents`. Runs in parallel with `p2-07`, `p2-08`, and `p2-09` in Wave 3 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/driver/cliturn`, `crates/ai-agents/noko-ai-agents/src/driver/claudecode`, `crates/ai-agents/noko-ai-agents/src/driver/cursor`, `crates/ai-agents/noko-ai-agents/src/driver/antigravity`, `crates/ai-agents/noko-ai-agents/tests/cli_drivers.rs`, `impl-plans/active/p2-06-cli-drivers.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/driver/mod.rs`, `src/driver/proc/`, or sibling Wave 3 directories (`openai`, `anthropic`, `gemini`, `openrouter`, `cursorapi`, `codex`, `utilities`).
- Do NOT implement Codex (`p2-09`) or Phase 6 workflow adapters here; accept adapter-assembled arguments cleanly via `SessionConfig`.
- Do NOT call `std::env::*` anywhere under `src/`; keep every `.rs` file `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Bounded streaming process-group runner: `crates/ai-agents/noko-ai-agents/src/driver/proc/` (`run_streaming_lines`, `ProcessRequest`, `ProcessError::OutputLimitExceeded`, `MAX_STREAM_LINE_BYTES`).
- Provider/MCP helpers and env overrides: `crates/ai-agents/noko-ai-agents/src/routing/` (`resolve_implicit_provider`, `claude_code_environment`, `claude_mcp_config_args`) and `src/env.rs` (`resolve_vendor_executable`).

---

## 3. Deliverables and Pinned Contracts

### 3.1 `driver::cliturn` (`src/driver/cliturn/mod.rs`)

- `pub trait CliTurnSpec: Send + Sync`: builds `(ProcessRequest, Redactor)` for one turn given `(&SessionConfig, &TurnInput, Option<&str> /* vendor_session_id */)` and parses each stdout JSON line into `Vec<AgentEvent>` + optional observed `vendor_session_id` + optional final `result_text`.
- `pub struct CliTurnSession`: implements `Session` (one child process per `prompt()` via `driver::proc::run_streaming_lines`; `interrupt()` returns `Err(AgentError::InterruptUnsupported)` so caller cancels token to terminate the process group; **updates `vendor_session_id` ONLY when the turn completes cleanly with exit `0`**, NEVER on cancellation, non-zero exit, or `OutputLimitExceeded`).

### 3.2 `driver::claudecode` (`src/driver/claudecode/mod.rs`)

- `pub struct ClaudeCodeDriver`: implements `Executor` (`open_session` validates `protocol_version == "1.0"` and `vendor == Vendor::ClaudeCode`).
- Command: `claude -p --output-format stream-json --include-partial-messages --verbose [--resume <id>] [--model <m>] <args...> <mcp_args...>`; writes prompt (with optional system prompt) to `stdin`.
- Applies `routing::resolve_implicit_provider` + `claude_code_environment` when `base_url` or `provider_name` is configured (redacting secrets in `Redactor` and `ChildEnvironment`), and renders `claude_mcp_config_args` for validated stdio MCP servers.
- Parses NDJSON `stream_event` (text/thinking deltas), `assistant`/`user` messages, `TodoWrite` tool input -> `AgentEvent::Plan`, tool calls (titles capped at `120` chars), `result` (final text + session ID + main-thread context usage).

### 3.3 `driver::cursor` (`src/driver/cursor/mod.rs`)

- `pub struct CursorDriver`: implements `Executor`.
- `pub fn resolve_cursor_effort(model: &str, effort: Effort) -> String` (exact `riela` parity per `design-aiagents-acp.md` §5.2):
  - If `model.starts_with("composer-")` or `!model.contains('-')`, return `model` unchanged.
  - Strip optional trailing `"-fast"` (remember `had_fast`) to form `base`.
  - `uses_extra_high = base == "gpt-5.5" || base.starts_with("gpt-5.5-")`.
  - `requested = if effort == Effort::XHigh && uses_extra_high { "extra-high" } else { effort.as_str() }`.
  - **Replacement first**: if `base` ends with `"-extra-high"` or its final `-`-delimited token is one of `none|low|medium|high|xhigh|max`, replace that suffix with `requested` (even when `effort == Medium`, e.g., `claude-sonnet-4-high-fast` + `medium` -> `claude-sonnet-4-medium-fast`) and re-append `"-fast"` if `had_fast`.
  - **Append second**: if no recognized effort suffix was present, omit appending `medium` when `!uses_extra_high` (leaving `claude-sonnet-4-fast` unchanged), otherwise append `"-{requested}"` + optional `"-fast"` (`gpt-5.5-fast` + `medium` -> `gpt-5.5-medium-fast`, `gpt-5.5` + `xhigh` -> `gpt-5.5-extra-high`).
- Command: `cursor-agent --print --output-format stream-json [--resume <id>] [--model <m>] <args...> -- <system+prompt>`, **empty stdin**.
- Parses `subtype == "delta"`, `result`/`text` snapshots, `tool_call` activity events, and session ID for `--resume`.
- Rejects MCP pass-through in v2 (v1 ignores), rejects tool-policy presets (`NoTools`/`WebSearch`).

### 3.4 `driver::antigravity` (`src/driver/antigravity/mod.rs`)

- `pub struct AntigravityDriver`: implements `Executor`.
- Executable resolved via `env::resolve_vendor_executable(Vendor::Antigravity, config.executable.as_deref(), &config.env)` (`NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` with legacy `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE` conflict-checked, default `"agy"`).
- Command: `agy --output-format stream-json [--resume <id>] [--model <m>] <caller args...> -p=<prompt>` (single `-p=<prompt>` argv element; **empty stdin**; empty env additions).
- Event parsing: event kind from `"event"` (fallback `"type"`), session ID from `"conversation_id"`; `step_update` handles `step_type == "agent_response"` (`text_delta`), reasoning (`thinking_delta` or `thought_delta`), `usage`, and `step_type == "tool"` (`tool_call_id` or `step-<index>`, `tool_info.parameters`/`output`, status `DONE|COMPLETED -> completed`, `ERROR|FAILED -> failed`, `ACTIVE|RUNNING -> in_progress`, else `pending`, title/location from `Path`/`path` or `CommandLine`/`command`, kind `read|edit|execute|search|fetch|other`); `result` emits `ResponseSnapshot` UNLESS `status == "ERROR"`, plus `Usage`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Updating `vendor_session_id` on an `OutputLimitExceeded`, non-zero exit, or cancelled turn corrupts subsequent `--resume` turns; ONLY update on clean completed turn.
  - Matching `"gpt-5.5"` with `starts_with("gpt-5.5")` instead of `base == "gpt-5.5" || base.starts_with("gpt-5.5-")` falsely matches `"gpt-5.50"`.
  - Checking append before replacement in `resolve_cursor_effort` breaks `claude-sonnet-4-high-fast` + `medium` -> `claude-sonnet-4-medium-fast`.
  - Antigravity prompt MUST be passed as single argv element `-p=<prompt>` (NOT `-p` `<prompt>`), with empty stdin.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/cli_drivers.rs`)**:
  - `resolve_cursor_effort` unit + `proptest` -> `claude-sonnet-4-high-fast` + `medium` -> `claude-sonnet-4-medium-fast`; `claude-sonnet-4-fast` + `medium` -> `claude-sonnet-4-fast`; `gpt-5.5-fast` + `medium` -> `gpt-5.5-medium-fast`; `gpt-5.5` + `xhigh` -> `gpt-5.5-extra-high`; `gpt-5.50` + `xhigh` -> `gpt-5.50-xhigh`; `composer-1` unchanged; single-token model unchanged.
  - `ClaudeCodeDriver` with mock executable script -> verifies argv, stdin prompt, `stream_event`/`TodoWrite`/120-char title cap/usage/session-ID extraction, second turn passes `--resume <id>`, and non-zero/overflow turn preserves old `vendor_session_id`.
  - `CursorDriver` with mock executable script -> verifies `-- <prompt>` argv, empty stdin, `delta`/`tool_call`/`result` parsing, and `--resume` handoff.
  - `AntigravityDriver` with mock executable script -> verifies `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` vs `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE` conflict error, `-p=<prompt>` argv, empty stdin, `step_update` tool kinds/statuses, `result` `ERROR` snapshot suppression, and `conversation_id` resume.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/driver/cliturn/*.rs crates/ai-agents/noko-ai-agents/src/driver/claudecode/*.rs crates/ai-agents/noko-ai-agents/src/driver/cursor/*.rs crates/ai-agents/noko-ai-agents/src/driver/antigravity/*.rs crates/ai-agents/noko-ai-agents/tests/cli_drivers.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test cli_drivers --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test cli_drivers --locked`

### Completion Criteria

- [x] `cliturn`, `claudecode`, `cursor`, and `antigravity` drivers implemented with every `.rs` file `< 1000` lines and zero `std::env` calls.
- [x] All unit, `proptest`, and mock-CLI integration tests in `tests/cli_drivers.rs` pass under `--locked`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 3 parallel child plan authored for `IMPL-02`).
- **Notes**: Disjoint from Wave 3 siblings `p2-07`, `p2-08`, `p2-09`.

### Session: 2026-11-29 implementation
- Implemented the shared CLI turn session and Claude Code, Cursor, and Antigravity drivers with mock CLI and property tests.
- Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 8/8. Complete logs: `tmp/impl-02-p2-aiagents/p2-06-cli-drivers/check-agent-matrix-{fmt,clippy,nextest}.log`. Formal review remains pending.

### Session: 2026-11-29 adversarial revision
- Addressed P2-06-ADV-001, P2-06-ADV-002, and P2-06-ADV-003 with cancellation-safe delivery, cumulative usage events, and Cursor child-environment redaction; added regression coverage.
- Scoped rustfmt and offline locked clippy passed; offline locked nextest passed 10/10. Complete logs: `tmp/impl-02-p2-aiagents/p2-06-cli-drivers/check-agent-revision-{fmt,clippy,nextest}.log`. Independent review remains pending.
