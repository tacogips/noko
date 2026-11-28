# Wave 5 Child Plan: Phase 4 Plans for Runner Core & Node Stall Recovery (D18)

**Plan ID**: `wave5-p4-plans-runner-watchdog`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§2, §7, §11, §12, §13), `design-docs/specs/design-node-stall-recovery.md` (§1–§11), `design-docs/specs/decisions.md` (D1–D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, idiomatic Rust Phase 4 implementation plan documents covering `noko-runner` core execution and built-in Node Stall Watchdog & Escalating Recovery (D18):
1. `impl-plans/active/p4-runner-core.md`
2. `impl-plans/active/p4-node-stall-recovery.md`

These plans enforce compile-time storage/bot isolation in `noko-runner` (`U-P4-08`), preflight `AuthorizedPluginTarget` dispatch (`W5-DES-04`), pre-persist admission gating (`U-P4-05`), and all D18/D21 watchdog remediations (`U-P4-01`..`U-P4-04`, `U-P4-10`, `W5-DES-05`).

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & template: `impl-plans/templates/plan-template.md`, `impl-plans/README.md` (keep each plan < 600 lines, hard cap < 1,000 lines, no full function bodies).
- `p4-runner-core.md` upstream refs: `/Users/taco/gits/tacogips/vemna/design-docs/specs/design-run05.md`, `vemna/internal/runner/*`, `vemna/internal/adapter/*`, `vemna/internal/e2e/*`, `vemna/impl-plans/active/run05-{runner-core-loop,runner-features,adapter-followup,adapter-scenario,runner-testkit,e2e-harness}.md`, `/Users/taco/gits/tacogips/riela/Sources/RielaCLI/WorkflowInstalledAddonRequirements.swift`.
- `p4-node-stall-recovery.md` upstream refs: `/Users/taco/gits/tacogips/vemna/design-docs/specs/design-node-stall-recovery.md`, `vemna/internal/runner/stall*.go`, `vemna/impl-plans/active/run05-{stall-model-validate,runevent-stall,runner-stall-watchdog}.md`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT add `noko-store-sqlite`, `rusqlite`, `noko-memory` concrete stores, or bot crates to `noko-runner`'s `[dependencies]` (E1 harness lives in `crates/noko-runner/tests/` via `[dev-dependencies]` only; verified by `CARGO_TERM_QUIET=true cargo tree -p noko-runner -e normal`).
- Write in English with zero emojis. Do NOT run git commits, branches, or worktrees.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p4-runner-core.md` (Crate: `noko-runner` + `crates/noko-runner/tests/` E1 Harness)
Must specify subtasks, module trees, trait/struct/enum signatures, invariants, pitfalls, and test matrices covering:
1. **Preflight & Entry Lifecycle** (`runner.rs`, `preflight.rs`, `entry.rs`):
   - Runs `DefaultValidator`, `requirements::unsupported_features`, mutually exclusive entry-mode check, resolved `stallRecovery` cross-field validation (including `req.stall_recovery`) before any store mutation, step budget resolution (`Cli` vs. `ComputedDefault = max(1, steps.len() + effective_max_loop_iterations)`).
   - **Pre-persist admission gate (`U-P4-05`)**: evaluates optional `SessionExecutionAdmission` BEFORE persisting a new `Created` session row (or rolls back atomically on reject) so admission-rejected runs leak zero orphaned `Created` rows.
2. **Node Dispatchers** (`dispatch/`):
   - `Agent`: variants, output contract, tool policy, sandbox (`BotContext.force_read_only_sandbox` on execution copy only), injected `RuntimeEnv`, validation retries.
   - `Stdio` (`command`/`container`): loop process-policy evaluation -> `StdioNodeExecutor`.
   - `Projection`: controller-only projection.
   - `Plugin` (D20, W5-DES-04): deterministic operation ID, attachment projection, passes preflight-bound `AuthorizedPluginTarget` directly to `PluginResolver` (never re-resolving by bare unverified name; pre-spawn verification rejecting missing, disabled, ambiguous, or version/integrity-mismatched actions), best-effort `FinalizationAcknowledger` / `TerminalRecorder`.
   - `Sleep`: injected `Clock` deadline wait.
   - **Placed Execution**: routes steps declaring `placement` to `DistributedNodeExecutor` with key `<session_id>/<step_execution_id>`, zero silent local fallback.
3. **Monitored Execution, Optional Step Supervisor & Cancellation Finalization** (`supervisor.rs`, `cancel.rs`):
   - Every eligible `Agent` and `Stdio` attempt executes through `execute_monitored_step_attempt` (activating watchdog whenever `resolved.enabled == true`, independently of `deadline_ms`/`retry`).
   - `StepSupervisor` wraps `deadline_ms`/`retry` steps using Tokio structured concurrency (`CancellationToken`, `JoinSet`, `tokio::select!`, `Clock`) with zero orphan tasks (`U-P4-04`).
   - Strict race precedence: `parent_cancel > expired_supervisor_deadline > normal_completion > watchdog_claim`. `is_run_cancellation` matches ONLY parent `run_token`.
   - Unmasked cancellation finalization outside cancelled tokens with precedence `handover trigger (stalled | leaseLost | cancelled) > operator CancellationReason > mapped error`, logging `riela.workflow.finalize.failure` and emitting `session_completed` from in-memory copy if terminal persistence fails.
4. **Prompt Size Guard & Memory Integration** (`prompt_guard.rs`, `memory.rs`, `activity.rs`):
   - Budget `node.prompt_max_bytes ?? defaults.agent_prompt_max_bytes ?? 400_000` (UTF-8 bytes `system.len() + fresh.len().max(resumed.len())`), spilling ONLY for local unsandboxed unrestricted CLI agents into `<workdir>/tmp/riela-prompt-spill/<sessionId>/<stepId>/<sha256>.json` via `PinnedRoot` (`O_NOFOLLOW`, `0600`, differing content -> `PolicyBlocked`, 256-grapheme stub preview), re-applying `BotContext.memory_block` after compaction.
   - `effective_node_memories` 4-layer merge/dedup; workspace-anchored `memory_root` precedence (`req > workflowInput > variables > NOKO_MEMORY_ROOT > VEMNA_MEMORY_ROOT > RIELA_MEMORY_ROOT > .noko/memory`); exclusion of 6 built-in memory plugins (`noko/`, `vemna/`, `riela/`); pre-dispatch `record_memory_inbox` and post-outcome `record_memory_outbox` (both success and terminal failure) via injected `MemoryStore` trait; value sanitization (`depth <= 6`, `items <= 20`, `string <= 2000` chars); `noko memory ...` guidance.
   - Activity threading order: `record_step_execution` -> `recorder.step_started` -> `RunEvent::StepStarted` -> receipted `BackendEvent` -> `recorder.settle` once.
5. **Mock Scenario Adapter & E1 Integration Test Harness** (`scenario.rs`, `tests/e1_harness.rs`):
   - `ScenarioAdapter` (`noko-runner::scenario`), sequence index formula `max(consumed + 1, max(1, execution_index + attempt - 1))`, strict/fallback modes, forced errors, usage events.
   - External `crates/noko-runner/tests/` E1 suite combining real `WorkflowRunner` + `noko-store-sqlite::RuntimeStore` + `noko-memory` + `FakeClock` across 4 SQLite reopen boundaries, stall watchdog cases, and child-process/lock leak checks.
6. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/RunnerCore.lean`.

### Deliverable 2: `impl-plans/active/p4-node-stall-recovery.md` (Crates: `noko-workflow`, `noko-session`, `noko-runner`)
Must specify subtasks, module paths, trait/struct/enum signatures, invariants, pitfalls, and fake-clock test matrices covering every requirement of `design-node-stall-recovery.md` (§1–§11):
1. **Pure Decision Machine (`decide_stall_action` & `decide_delivery_failure_action`)** (`stall/decision.rs`): exact 1:1 mirror of `NodeStallWatchdog.lean` covering `StallAction` (`None`, `ResetNudges`, `Nudge`, `Rerun`, `HandoverRestart`, `FailStalled`), pre-threshold/pre-grace preservation even at cap, shared `handover_restarts` cap across `Rerun` and `HandoverRestart`, and `decide_delivery_failure_action` checking pre-send progress baseline before fallback on both transport error and delivery-only timeout (W5-DES-05, `U-P4-10`).
2. **Progress Tracking & Optional `WorkspaceFingerprintProbe`** (`stall/progress.rs`): non-heartbeat `last_backend_event_seq`/`last_backend_event_at`, strict bound `BackendSessionId` tracking (never substituting `ExecutionId`), pre-send baseline `(pre_send_seq, pre_send_fingerprint)` preserved across ALL delivery outcomes (`Ok(())`, error, delivery-only timeout), and optional bounded non-blocking `WorkspaceFingerprintProbe` polled on tick (`U-P4-02`).
3. **Tokio Structured-Concurrency Watchdog Loop & Follow-Up Delivery** (`stall/watchdog.rs`): activates whenever `policy.enabled == true` regardless of `deadline_ms`/`retry`; uses `tokio::select!` + `Clock::sleep` + per-attempt child `CancellationToken` (`U-P4-04`); delivery timeout `min(check_interval_seconds, nudge_grace_seconds)`; outcome race precedence (`parent_cancel > expired_supervisor_deadline > normal_completion > watchdog_claim`); awaits complete drain of cancelled attempt task before launching replacement; durable non-terminal settlement (`ExecutionStatus::Failed` + `FailureKind::Stalled` + `keeps_session_running = true` + canonical `stall_recovery:(rerun|handover):restart=<k>[:nudges=<n>]`, NEVER `ExecutionStatus::Cancelled`); `input_snapshot.stallRecovery` linkage; 5 flat `RunEvent` stall variants.
4. **Deterministic Resume Reconstruction** (`stall/resume.rs`): trailing non-imported execution charge recovery (`reconstruct_charge`), 4-level resume priority (staged publication replay > pre-record `stall_recovery:handover`/`rerun` > post-record unaccepted handover orphan > ordinary orphan), **recomposition of `ComposedPrompts` on crash-resume handover** (`U-P4-01`) so `OriginalPrompt` and output contract are never dropped, forced `SessionMode::New`, zero double-charging.
5. **Handover Prompt Synthesis** (`stall/handover.rs`): up to 20 recent events + streamed text truncated strictly on **UTF-8 character boundaries** (`<= 8,192` bytes, `U-P4-03`), `noko-redact` secret redaction over `RuntimeEnv` + agent secrets, injected `WorkspaceSummaryProvider` respecting `Clock`, `CancellationToken`, and `RuntimeEnv` paths (`U-P4-03`, capped at `8,192` bytes on UTF-8 char boundaries), optional Rust-native `handover_prompt_template` rendering with 8 context fields (`snake_case` + `camelCase` aliases).
6. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/NodeStallWatchdog.lean`.

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-workflow-runner.md` and `design-docs/specs/design-node-stall-recovery.md` before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/active/p4-runner-core.md`
  - `impl-plans/active/p4-node-stall-recovery.md`
  - `impl-plans/active/wave5-p4-plans-runner-watchdog.md`

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p4-runner-core.md \
  && test -s impl-plans/active/p4-node-stall-recovery.md \
  && wc -l impl-plans/active/p4-runner-core.md impl-plans/active/p4-node-stall-recovery.md \
  && rg -n 'AuthorizedPluginTarget|SessionExecutionAdmission|cargo tree -p noko-runner -e normal|RunnerCore\.lean|ScenarioAdapter' impl-plans/active/p4-runner-core.md \
  && rg -n 'decide_stall_action|decide_delivery_failure_action|WorkspaceFingerprintProbe|WorkspaceSummaryProvider|ComposedPrompts|UTF-8|NodeStallWatchdog\.lean' impl-plans/active/p4-node-stall-recovery.md
```
Expected evidence: both files exist and are non-empty, each line count is `< 1000`, and both `rg` checks exit `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p4-runner-core.md` written covering `noko-runner` core, isolation boundary, pre-persist admission, `AuthorizedPluginTarget`, E1 harness, test matrices, and `RunnerCore.lean` traceability.
- [x] `impl-plans/active/p4-node-stall-recovery.md` written covering all D18 & D21 (`U-P4-01`..`U-P4-04`, `U-P4-10`, W5-DES-05) watchdog specs, fake-clock test matrices, and `NodeStallWatchdog.lean` traceability.
- [x] Verification command passes with exit status `0` and both files under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored runner core and node stall recovery Phase 4 plans aligned with the accepted designs.
**Verification**: Assigned gate passed (exit 0); runner plan 123 lines, watchdog plan 126 lines.
**Tasks In Progress**: Downstream formal reviews and finalization remain pending.
**Blockers**: None.

### Session: 2026-11-28 (Adversarial Review Revision)
**Tasks Completed**: W5-RW-001: aligned `FollowUpSender` with `noko-session::adapter` and specified per-delivery cooperative cancellation.
**Verification**: Static plan gate, signature regression and line-limit checks passed (exit 0); runner plan 123 lines and watchdog plan 128 lines. Independent review remains pending.
**Blockers**: None.
