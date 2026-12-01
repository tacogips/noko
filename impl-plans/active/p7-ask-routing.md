# Phase 7 Ask Routing Implementation Plan

**Status**: Superseded (D25 — DO NOT IMPLEMENT; replaced by Main Bot + Topic + Drone + `DroneOutputRef` in `design-docs/specs/design-bot-drone-orchestration.md`)
**Design Reference**: [Server and CLI design §§7–9, 11–12](../../design-docs/specs/design-server-cli-bots-ask.md), [workflow retention §5.2](../../design-docs/specs/design-workflow-runner.md), [commands §4.11](../../design-docs/specs/command.md), [decisions D25](../../design-docs/specs/decisions.md)
**Created**: 2026-11-28  
**Last Updated**: 2026-12-01

> **D25 Supersession Notice**: Under binding ruling **D25** ([decisions.md](../../design-docs/specs/decisions.md)), the legacy `riela`-era `noko-ask` conversational assistant, `noko ask` CLI, `noko ask tool-server`, and Ask GraphQL roots are **pruned from `IMPL-07`** and superseded by the per-machine **Main Bot + Topic + Drone + `DroneOutputRef`** architecture ([design-bot-drone-orchestration.md](../../design-docs/specs/design-bot-drone-orchestration.md)). Retained for historical reference only.

Implement `noko-ask` as a bounded, read-only-by-default assistant with explicit confirmation for state changes. Integrate existing bot, session, workflow, catalog, remote and authenticated server interfaces; their implementation belongs to their respective plans. Preserve retention and D12, D14, D19–D21.

## Tasks and dependencies

| ID | Deliverable | Depends on | Parallelizable | Status |
|---|---|---|---|---|
| A1 | Context, conversation store, budgets and heartbeat | SQLite/session foundations | Yes | Not started |
| A2 | Fixed tools, redaction and retain handles | A1, read providers | Yes | Not started |
| A3 | Turn authority and shared authorization | A1, host principal | Yes | Not started |
| A4 | Proposals, CAS confirmation and scoped mutation | A1–A3, domain providers | No | Not started |
| A5 | Attributable crash reconciliation | A4, durable domain evidence | No | Not started |
| A6 | MCP, rounds, CLI and remote transport | A2–A3, remote identity | Yes | Not started |
| A7 | Integration and fault tests | A1–A6 | No | Not started |

## Modules and interfaces

```text
crates/services/noko-ask/src/{lib,context,store,budget,tools,redact,retain,actions,recovery,transport,mcp,rounds,remote,cli}.rs
```

Signatures express public boundaries, with domain identifiers and errors supplied by their owning modules.

```rust
pub enum AskContext { None, Session(SessionId), Bot(BotId), Workflow(WorkflowId) }
pub enum AskTurnAuthority { LocalOwner, Paired(ApiScope) }
pub enum ToolTransport { Mcp, Rounds }
pub struct Selection { pub vendor: String, pub provider_instance_id: Option<String>, pub model: String, pub effort: Option<String> }
pub struct Conversation { pub id: ConversationId, pub context: AskContext, pub selection: Selection }
impl Conversation { pub fn without_draft(&self) -> ConversationSnapshot; }
pub trait AskStore: Send + Sync {
    async fn start_turn(&self, conversation: ConversationId, authority: AskTurnAuthority, token_digest: [u8; 32]) -> Result<TurnId, AskError>;
    async fn touch_turn(&self, turn: TurnId, runner: RunnerId) -> Result<(), AskError>;
    async fn reserve_tool_call(&self, turn: TurnId) -> Result<(), AskError>;
    async fn add_tool_bytes(&self, turn: TurnId, bytes: usize) -> Result<(), AskError>;
    async fn decide_action(&self, action: ActionId, decision: ActionDecision, runner: RunnerId, correlation_id: &str) -> Result<(), AskError>;
    async fn complete_action(&self, action: ActionId, status: ActionStatus) -> Result<(), AskError>;
}
pub trait ToolsExecutor: Send + Sync {
    async fn call(&self, turn: TurnId, token: &TurnAuthToken, tool: ToolCall) -> ToolResult;
    fn authorize_remote_list_tool(&self, authority: &AskTurnAuthority) -> Result<(), AskError>;
}
pub enum ActionStatus { Pending, Confirming, Confirmed, Failed, Indeterminate, Dismissed }
pub enum ActionKind {
    StopSession { session_id: SessionId },
    RerunSession { session_id: SessionId, step_id: StepId },
    AnswerBotRequest { request_id: RequestId, answer: RequestAnswer },
    SetBotPaused { bot_id: BotId, paused: bool },
    ApplyWorkflow { mode: ApplyMode, definition: Definition, workflow_id: WorkflowId, base: Option<WorkflowBase>, expected_definition_revision: Option<Revision> },
}
pub enum Evidence { Committed, NotApplied, Uncertain }
pub trait AskActionService: Send + Sync {
    async fn confirm(&self, action: ActionId, caller_scope: ApiScope) -> Result<(), AskError>;
    async fn reconcile(&self, action: ActionId) -> Result<ActionStatus, AskError>;
}
pub fn select_transport(config: &TransportConfig) -> ToolTransport;
```

## Context and budgets

Exactly one context is selected; reject multiple CLI context flags. Fix vendor, provider instance, model and effort at `startAsk`, rejecting selection on later turns and `official/cursor-sdk` with `ask_provider_unsupported`. At most one running turn (`ask_turn_running`); heartbeat every 5s; takeover only when a different runner's heartbeat plus 30s is at or before now, parsed as UTC instants, producing `ask_interrupted`. All outward snapshots call `Conversation::without_draft()`.

| Budget | Limit and enforcement |
|---|---|
| User / assistant message | 16,384 bytes at admission / 32,768 bytes on persistence, truncate at UTF-8 boundary and set truncated |
| Messages / conversations | 200 per conversation / 200 per store |
| History | 12 messages and 4,000 characters per message |
| Turns | 50 per conversation |
| Tool calls | 24 per turn / 400 per conversation, atomic reserve before execution |
| Tool output | 16,384 bytes per result; 262,144 bytes per turn / 4,194,304 per conversation, atomic accounting |
| Rounds | 12 per turn, at most 8 calls per round |
| Deadline / heartbeat | 600 seconds / 5 seconds, structured cancellation |
| Draft | 524,288 bytes, `workflow_too_large` |
| Actions | 5 per turn; 86,400-second lifetime |
| Context summary | 4,096 bytes |

Enforce limits at admission/persistence, not merely prompt construction. Return `ask_message_too_large` or `ask_budget_exceeded` as appropriate.

## Fixed tool surface and authority

Both transports expose exactly these 16 read tools: `session_list` (workflowName?, status?, limit 1–50 default 20), `session_status` (sessionId), `session_progress` (sessionId, includeChildren?), `session_health` (sessionId), `session_logs` (sessionId, stepExecutionId?, tail 1–200 default 80, contains?), `ops_overview`, `bot_list`, `bot_board` (botId), `bot_activity` (exactly one of sessionId/botId, afterSequence >= 0, limit 1–100), `routine_list` (status?), `workflow_list` (query?), `workflow_inspect` (workflowId), `workflow_validate` (workflowId), `definition_history` (workflowName, limit 1–50), `model_catalog` (providerInstanceId?), `remote_list`. Add exactly two proposal tools: `propose_action` (kind, target, reason?; four operational kinds only) and `propose_workflow` (definition, baseWorkflowId?; full validation, nesting policy, 524,288-byte limit and at most 20 issues). Tool errors become structured results; all outputs pass `AskRedactor` including adapter sensitive text and host additional values, then deterministic 16 KiB cap.

Host authenticates the principal at turn creation and persists immutable `AskTurnAuthority::{LocalOwner, Paired(ApiScope)}` and SHA-256 digest of a random 256-bit per-turn `turn_auth_token` in `ask_turns`. Never infer authority from tool args, `--scope`, or child UID. Both `mcp` and `rounds` authenticate every `tools/call` against the matching running conversation/turn and token, constant-time comparison, and invalidate token when Running ends. Missing, invalid, expired or non-running authority returns `tool_unauthorized`. Shared `authorize_remote_list_tool` allows only LocalOwner or Paired(Admin); projection is exactly `{ name, serverName, connection }`, excluding address, serverId, grantId, scope, lastSeenAt and credentials.

Create `ask-retain-key` lazily as 32 bytes via `noko-fsafe` owner-only 0700 root, 0600, `O_EXCL`, `O_NOFOLLOW`, file fsync before atomic link; protect races and fsync directory. Project protected draft fields to opaque `$rielaRetain` handles matching `^[A-Za-z0-9_-]{43}$`; resolve only for the authoring principal during validation and application. Never place raw secrets in model context.

## Confirmed actions and crash recovery

`StopSession` requires a nonterminal session and stores resolved workflow ID. `RerunSession` requires the session and step in its pinned/resolved workflow. `AnswerBotRequest` requires pending, unexpired request and valid option or decline. `SetBotPaused` requires the bot. `ApplyWorkflow` supports Draft or Store, definition and workflow ID; optional base workflow/origin/revision triplet is all-or-none and base workflow ID equals workflow ID. Proposals never execute mutations.

A single SQLite CAS `decide_action` transitions Pending to Confirming or Dismissed, recording claimed_at, runner_id and correlation_id. At or after 24h parsed UTC expiry return `action_expired`. Confirm re-resolves and compares the canonical target, checks live mutability and expected definition revision, returns `action_target_invalid` on drift, and propagates caller effective `ApiScope` into every domain mutation. Draft mode never mutates the workflow registry. Terminal Confirmed, Failed, Indeterminate and Dismissed are absorbing.

Every supported mutation carries `correlation_id = "ask-action:<action_id>"`; use a bounded detached settlement scope to complete the action even if the caller disconnects. Recover interrupted Confirming actions with read-only probes and **zero automatic replay**:

- `Evidence::Committed` -> Confirmed only with immutable attribution to this action: rerun `initiated_by_correlation_id`, session cancellation `correlation_id`, request `resolved_by_correlation_id`, bot change `correlation_id`, workflow revision `change_correlation_id`, or draft `applied_action_id` respectively.
- `Evidence::NotApplied` -> Failed(`ask_interrupted`) only when authoritative non-pruned durable target evidence positively rules out commit and there is no matching attribution: request still Pending, Store still at expected revision or absent with no matching revision, session still Running without cancellation, or Draft unchanged.
- `Evidence::Uncertain` -> absorbing Indeterminate(`ask_outcome_indeterminate`) for any unattributed matching state/timestamp or incomplete negative lookup in a prunable store. In particular, absence of rerun child or target from `workflow_runtime_sessions` is not negative proof: preserve existing `delete_family_tx` retention. Give operator a live-inspection diagnostic.

## Transports and CLI

`select_transport` selects MCP iff backend is CodexAgent or ClaudeCodeAgent, `WorkerExecutable` resolves an absolute executable, `NOKO_ASK_TOOL_TRANSPORT` (fallback `RIELA_ASK_TOOL_TRANSPORT`) is not `rounds`, and `NOKO_ASK_SCRIPTED_BACKEND` (fallback `RIELA_ASK_SCRIPTED_BACKEND`) is unset; otherwise select rounds. The host-run rounds loop uses the same executor and authority, max 12 rounds and 8 calls/round; `ScriptedBackend` supports deterministic tests.

Hidden `noko ask tool-server` uses sequential newline-delimited JSON-RPC 2.0 initialize, tools/list, tools/call and silent notifications, preserving wire name `riela-ask` and vendor allow-list prefix. Handoff of redaction values and token uses inherited fd or owner-only 0600 no-follow exclusive file, cleaned on exit and scrubbed at startup; `--redaction-values` remains an alias. Use a secret-free allowlisted child environment. `--scope` is workflow metadata only. Public `noko ask` provides list, show/follow, cancel, confirm, dismiss and remove with design §8/command §4.11 options. Remote Ask uses `noko-remote::verify_remote_origin` before returning any data or updating metadata, including empty and malformed identity shapes.

## Test matrix and pitfalls

| Area | Required assertions |
|---|---|
| Context and budgets | Context XOR, immutable selection, unsupported provider, single-running-turn races, UTC stale takeover, snapshot draft stripping; boundary and over-limit tests for every listed budget, UTF-8 truncation and atomic concurrent counters. |
| Tools | Exactly 18 names and argument limits in both transports; redaction then cap; failed tool remains structured; retain handle secrecy, concurrent creation, symlink and crash cleanup. |
| Authority | Both transports: owner/Admin allowed and Operate/Read denied remote_list; exact projection; absent, wrong, stale, cross-turn token, non-running turn and forged scope/UID all denied without data. |
| Actions | Each of five kinds validates exact targets; concurrent confirm/dismiss gives one decision, expiry boundary, live drift and scope propagation, Draft has zero registry writes, cancellation settles. |
| Recovery | Each attribution maps only its own action to Confirmed; positive non-pruned negative evidence yields Failed; unrelated state, missing prunable session and partial lookup yield Indeterminate with no replay; exercise crashes before/after CAS, mutation and settlement while retention remains enabled. |
| Transport | Full selection truth table, MCP protocol and allowlisted env, handoff file/fd cleanup, 12/8 caps, scripted determinism, peer identity missing/mismatch with no data/metadata. |

Do not treat timestamps, absent prunable rows, child process identity or a successful proposal as authorization or proof of a committed mutation. Test cross-process handoff and persisted crash boundaries, not only pure model behavior.

## Lean traceability and verification

`formal/NokoSpec/Services/AskRouterPolicy.lean` models fixed tool/authority policy, budgets, single-decision actions, attribution and retention-aware absorbing recovery. Pair remote-origin assertions with `BotPairingAuth.lean`; Lean proofs complement integration and fault-injection tests. Formal modules are owned by separate Wave 1 plans.

```bash
CARGO_TERM_QUIET=true cargo test -p noko-ask
CARGO_TERM_QUIET=true cargo clippy -p noko-ask --all-targets -- -D warnings
cd formal && lake env lean -DwarningAsError=true NokoSpec/Services/AskRouterPolicy.lean
```

## Completion criteria

- [ ] A1–A6 implemented with identical authenticated behavior for MCP and rounds.
- [ ] All 18 tools, five actions, retention-aware recovery and complete test matrix pass.
- [ ] Cargo checks and Lean traceability verification pass; update progress and archive after review.

## Progress log

### Session: 2026-11-28
Plan authored; Rust implementation has not started. Provider and host integrations remain future work.
