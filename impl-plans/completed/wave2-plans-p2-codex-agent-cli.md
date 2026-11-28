# Wave 2 Child Plan: Phase 2 Codex/Antigravity Drivers & Agent/CLI/Embed Rust Implementation Plans

**Plan ID**: `wave2-plans-p2-codex-agent-cli`
**Status**: Completed
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§1, §5.3, §5.4, §5.5, §6, §7.2, §8.1, §8.2), `design-docs/specs/decisions.md` (D1-D21)
**Depends On**: None (Wave 1)
**Write Paths**:
- `impl-plans/active/p2-aiagents-codex-antigravity.md`
- `impl-plans/active/p2-aiagents-agent-cli-embed.md`
- `impl-plans/active/wave2-plans-p2-codex-agent-cli.md`
**Shared Paths**: None
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent & Repository Context

Author two complete, execution-ready Phase 2 Rust implementation plans under `impl-plans/active/` for `noko` (D1-D21):

1. `impl-plans/active/p2-aiagents-codex-antigravity.md` — specifies the Codex `app-server` driver (JSON-RPC client over `noko-acp`, total argv translation, isolated `CODEX_HOME` with private `0600` file-backed `auth.json` staging, linked sessions, coordination-gated atomic write-back + durability confirmation, approvals/elicitations, crash recovery) and the Antigravity (`agy`) CLI driver + Phase 6 adapter handoff contract.
2. `impl-plans/active/p2-aiagents-agent-cli-embed.md` — specifies the dual-stack ACP `Agent`, `StreamBridge`, `PermissionBridge`, non-ACP utilities (`usage`, `models` + pricing cache, `WriteRetry`-gated `decisions`, `transcription` with redaction before truncation), in-process `inproc::Host`, embeddable CLI library (`noko_ai_agents::cli`), and thin binary crate `crates/noko-ai-agents-cli` (`noko-ai-agents`).

Both plans remain in `impl-plans/active/` for future Rust coding phases.

## Explicit Non-Goals & Forbidden Paths

- **PLANNING PHASE ONLY**: Do NOT write Rust production code in `src/` or `crates/`, and do NOT edit `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `impl-plans/README.md`, `formal/`, or `design-docs/specs/{architecture,command,decisions,design-aiagents-acp}.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT create or reference external Q&A files (`design-docs/user-qa/*`, `design-docs/qa/*`, `qa-index`). Reference live-check gates inline in `design-docs/specs/design-aiagents-acp.md` §8.2.
- Do NOT write full Rust function bodies; specify crate/module layout, trait/type/error signatures, invariants, task breakdown, and test/verification matrices only.
- **D12**: Zero `"gateway"` in any user-facing CLI name, help text, or error prose (allow only legacy ACP wire metadata keys `agentGateway` / `io.github.tacogips/agentGateway` and read-only legacy pricing cache fallback `agent-gateway/` confined to compatibility tables).
- **D20**: Use `"plugin"` (never `"addon"`).
- Write strictly in English without emojis or private email addresses.

## Reference Patterns to Imitate

- Plan template & limits (<400 lines target, MAX 1,000 lines, <= 8 modules, <= 10 tasks): `impl-plans/templates/plan-template.md`, `impl-plans/README.md`.
- Accepted authoritative design: `design-docs/specs/design-aiagents-acp.md` §1, §5.3, §5.4, §5.5, §6, §7.2, §8.2.
- Read-only upstream references:
  - Codex & Antigravity: `/Users/taco/gits/tacogips/vemna/impl-plans/active/{p2-aiagents-codex.md,p2-aiagents-antigravity.md,p2-aiagents-amendments.md}`, `/Users/taco/gits/tacogips/vemna/design-docs/references/riela-source/delta-agy.md`, `/Users/taco/gits/tacogips/vemna/internal/aiagents/driver/codex/{args.go,home.go,homeauth.go,approvals.go,elicitation.go,session.go,appserver/}`.
  - Agent, Utilities, Embed & CLI: `/Users/taco/gits/tacogips/vemna/impl-plans/completed/{p2-aiagents-agent.md,p2-aiagents-utilities.md}`, `/Users/taco/gits/tacogips/vemna/impl-plans/active/p2-aiagents-cli-embed.md`, `/Users/taco/gits/tacogips/vemna/internal/aiagents/{agent*.go,bridge.go,activity.go,usage/,models/,decisions/,transcription/,inproc/,cli/}`.

## Exact Deliverables & Required Plan Content

### 1. `impl-plans/active/p2-aiagents-codex-antigravity.md` (Target: 320-480 lines, <= 8 modules, <= 10 tasks)

Must specify `driver::codex` and `driver::antigravity` inside `crates/noko-ai-agents`:
- **Modules (<= 8 modules)**: `driver::codex::appserver` (long-lived `codex app-server` child over `noko_acp::Conn` with `Dialect::codex_app_server()`, 32 MiB line cap, non-JSON-RPC line drop + redacted log, `initialize`->`initialized`->`thread/start`|`thread/resume {excludeTurns:true}`->`turn/start`|`turn/interrupt`), `driver::codex::translate` (total `codex exec` argv -> `Launch` translation, no silent drops, explicit no-ops `--skip-git-repo-check`/`--json`/`--color`, `-a on-failure` rejected, `--ephemeral` + resume rejected `-32602`, `--ignore-user-config`/`--ignore-rules` -> `private_home = true`, default `approvalPolicy = "never"` when unset and `permissions != Ask`), `driver::codex::home` (isolated `0700` `noko-codex-home-*`, `initialize.codexHome` verification, **private `0600` regular-file staging of `auth.json` — NEVER symlinked**, `AuthRequired` vs `AuthOptional`, SHA-256 baseline digest `b`, strict allowlist of linked entries for non-ephemeral: `sessions`, `session_index.jsonl`, `thread-writer-locks`; thread-storage links omitted when `--ephemeral`; strict exclusion of `auth.json`, `config.toml`, `rules`, `AGENTS.md`, `prompts`, `skills`, `plugins`, and SQLite files), `driver::codex::homeauth` (guarded cleanup & publication: `O_RDONLY|O_NOFOLLOW|O_NONBLOCK` + `fstat` trusted source check, `r == b` -> `noWriteRemove` even when external writer refreshed shared auth to `E != b`, Noko coordination lock `codex-auth-<sha256(canonical_user_home)>.lock` + shared-writer coordination precondition failing closed with `HomeKept(CoordinationUnavailable)`, `FailedBeforePublish`/`PublishedUnconfirmed`/`Durable` outcomes, locked `fsync` durability confirmation before `confirmAndRemove`, `DestinationConflict` preserving both shared & private home, symlink unlinking before container removal, all 9 regression matrix cases from design §5.3), `driver::codex::approvals` (concurrent server request handlers, `serverRequest/resolved` cancellation, `denied` before `abort`, `strictAutoReview: true`, MCP form elicitation filter, refusal/cancel never accepts), `driver::codex::session` (inline `Mapper::observe`, 64 KiB command-delta cap, crash recovery `-32012` + respawn `thread/resume` vs terminal `dead` on `--ephemeral`, `HomeKept` propagation unwrapped), `driver::antigravity` (`Vendor::Antigravity` after `Cursor`, default `agy`, `NOKO_ANTIGRAVITY_AGENT_EXECUTABLE` -> `RIELA_ANTIGRAVITY_AGENT_EXECUTABLE`, `agy --output-format stream-json [--resume <id>] [--model <m>] <args...> -p=<prompt>`, empty stdin/env, `step_update`/`result`/`ERROR`/`thought_delta`/tool-activity parsing, Gemini pricing key order, Phase 6 adapter handoff with `antigravity-agent`, `antigravityExecutable`, `antigravityArguments`, `antigravityAdditionalArgs`, sandbox args, `--add-dir`, and all 7 reasoning models).
- **Inline Live-Check Gate Reference**: Cite `design-docs/specs/design-aiagents-acp.md` §8.2 items 2(a)-(c) (`NOKO_TEST_LIVE_CODEX=1` under `kinko exec`) without creating any external Q&A file.
- **Lean 4 Traceability**: Map to `formal/NokoSpec/Agents/CodexIsolatedResume.lean` and `formal/NokoSpec/Agents/AgentDriverPolicy.lean`.

### 2. `impl-plans/active/p2-aiagents-agent-cli-embed.md` (Target: 320-480 lines, <= 8 modules, <= 10 tasks)

Must specify `crates/noko-ai-agents` (`agent`, `utilities`, `inproc`, `cli`) and `crates/noko-ai-agents-cli`:
- **Modules (<= 8 modules)**: `agent` (dual-stack `Agent` serving `acp::V1Agent` & `acp::V2Agent`, single mutex session table, wire metadata `agentGateway` v1 / `io.github.tacogips/agentGateway` v2, v1/v2 close/delete/list/resume/replay/idempotency/held-prompt semantics, `StreamBridge` with `t<n>-` ID scoping, snapshot deduplication, monotonic tool-call status + settlement, `PermissionBridge` ordered flush barrier + `requires_action`/`running`), `utilities::usage` (stdio-only `claude-code` `control_request: get_usage` & `codex` `account/rateLimits/read`, never reads creds/HTTP, `fiveHour`/`weekly`/`other` classification), `utilities::models` (`GET <base>/models` for API vendors, `-32020` CLI, 15s/64 MiB/`Policy::none()`, pricing `auto|offline|off`, `<cache_dir>/noko-ai-agents/` with read-only fallback `agent-gateway/`), `utilities::decisions` (OpenRouter `POST <base>/decisions` `choice|score|noul`, `-32602`/`-32031`, **strict `NokoSpec.Common.WriteRetry.decide` retry gate**: bounded backoff ONLY on verified pre-dispatch `stage == BeforeSend && !bytes_written && safe_method`, unclassified pre-dispatch -> `stop`, zero response-stage replay, post-transmission -> unknown-outcome `-32030` with zero replay), `utilities::transcription` (`openai|gemini|openrouter`, `-32021` others, exact pre-I/O validation order, `<= 25_000_000` bytes local `Path`, single non-retried request with `Policy::none()`, exact failure classification + `Retry-After`, redaction BEFORE 500-byte excerpt / 16,384-byte `rawBody` truncation), `inproc` (`inproc::Host` over `MemoryPipe` + `wrap_client_transport`, required `EnvMap`, non-auto-closing pipe, exact 4-step idempotent `Host::close(timeout)` propagating `CodexError::HomeKept` unwrapped), `cli` (embeddable `noko_ai_agents::cli::run` for all 7 subcommands `server|client|readiness|models|subscription-usage|transcribe|decide`, exit codes `0|1|2`, **distinct `--permission <cancel|allow|reject>` vs `--permissions <none|ask>` with exit-2 `UsageError` when `--permissions` + `--agent` in either order**, `--prompt-blocks -` precedence, `--session-id` embedded vs suppressed on `--agent`, v1 default + `--acp-version 2` negotiate/fallback, `echo` `TransportDecorator` stdout + stderr isolation + 10s teardown), `crates/noko-ai-agents-cli` (thin composition root `main.rs` capturing `EnvMap` once, `SIGINT`/`SIGTERM`/`SIGHUP` 10s grace).
- **Lean 4 Traceability**: Map to `formal/NokoSpec/Agents/AgentDriverPolicy.lean`, `formal/NokoSpec/Protocol/AcpStateMachine.lean`, and `formal/NokoSpec/Common/WriteRetry.lean`.

## Pitfalls to Avoid

- **W2-CODEX-CONFLICT**: Ensure `p2-aiagents-codex-antigravity.md` explicitly tests unchanged `r == b` with externally refreshed shared auth `E != b` -> `noWriteRemove` preserving `E`, distinct from `changedPrivateRegular` conflict -> `HomeKept(DestinationConflict)` and `untrustedOrInvalid` -> `HomeKept(UntrustedSource)`.
- **W2-HTTP-REPLAY**: Ensure `utilities::decisions` in `p2-aiagents-agent-cli-embed.md` uses the exact `WriteRetry.decide` gate (zero response-stage replay; explicit `safe_method` required for pre-dispatch retry).
- Never confuse `--permission` (client responder policy, valid with `--agent`) with `--permissions` (hosted agent permission mode, exit-2 error with `--agent`).
- Never allow `codex exec` fallback path; require `codex-cli >= 0.172.0` `app-server`.

## Edit Safety & Drift Protocol

- Read `design-docs/specs/design-aiagents-acp.md` (§5.3, §5.4, §5.5, §6, §7.2, §8.2) fresh before authoring.
- Modify ONLY the three declared `writePaths`; update only this plan's Progress Log after completing both deliverable plans.

## Tasks

### TASK-001: Author `impl-plans/active/p2-aiagents-codex-antigravity.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p2-aiagents-codex-antigravity.md`

### TASK-002: Author `impl-plans/active/p2-aiagents-agent-cli-embed.md`
**Status**: Completed
**Parallelizable**: Yes
**Deliverables**: `impl-plans/active/p2-aiagents-agent-cli-embed.md`

## Completion Criteria

- [x] `impl-plans/active/p2-aiagents-codex-antigravity.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 modules, <= 10 tasks), covers 100% of design §5.3 + §5.4 + §6 + §7.2 + §8.2, and contains no Rust function bodies.
- [x] `impl-plans/active/p2-aiagents-agent-cli-embed.md` exists, follows `impl-plans/templates/plan-template.md`, stays <= 1,000 lines (<= 8 modules, <= 10 tasks), covers 100% of design §5.5 + §6 + §7.2, and contains no Rust function bodies.
- [x] Both plans enforce D12, D14, D15, D19, D20, D21, zero external Q&A references, zero emojis, zero private emails.
- [x] Only declared `writePaths` were created/modified; Progress Log below is updated.

## Verification Commands & Required Evidence

Run in foreground from `/Users/taco/gits/tacogips/noko-wave2`:
```bash
wc -l impl-plans/active/p2-aiagents-codex-antigravity.md impl-plans/active/p2-aiagents-agent-cli-embed.md
rg -n -i 'user-qa|qa-index|design-docs/qa|@tacogips\.me' impl-plans/active/p2-aiagents-codex-antigravity.md impl-plans/active/p2-aiagents-agent-cli-embed.md; test $? -eq 1
rg -n 'CodexIsolatedResume|PublishedUnconfirmed|CoordinationUnavailable|noWriteRemove|antigravityExecutable|gemini-4-neon' impl-plans/active/p2-aiagents-codex-antigravity.md
rg -n 'AgentDriverPolicy|WriteRetry|Host::close|--permissions|--permission|25_000_000' impl-plans/active/p2-aiagents-agent-cli-embed.md
```
Expected evidence: both line counts <= 1000; Q&A/private-email grep exits 1; all anchor symbol greps exit 0.

## Progress Log

### Session: 2026-11-28 (Step 4 Plan Authoring)
**Tasks Completed**: Plan specification created.
**Notes**: Ready for Wave 1 parallel execution.

### Session: 2026-11-28 (Step 6 Implementation)
**Tasks Completed**: TASK-001 and TASK-002 authored as execution-ready Phase 2 plans.
**Tasks In Progress**: Formal review and downstream runtime implementation remain separate workflow work.
**Blockers**: None.
**Notes**: Captured Codex coordination and durability, Antigravity adapter handoff, strict decisions replay gating, CLI flag rejection, and formal traceability.
