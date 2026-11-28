# Wave 5 Child Plan: Phase 4 Plan for Specialist Store, Control Surface & Observability

**Plan ID**: `wave5-p4-plans-specialist-surface`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§2, §10, §11, §12, §13), `design-docs/specs/decisions.md` (D1–D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author the complete, idiomatic Rust Phase 4 implementation plan document covering `noko-specialist`, `noko-observe`, and `noko-surface`:
1. `impl-plans/active/p4-specialist-surface-observe.md`

This plan enforces shared `RuntimeTx` persistence in `noko-specialist`, zero SQLite dependency in `noko-observe` (consuming `SnapshotLoader` from `noko-session`), and zero dependencies + strict D12/D16/D20 (`U-P4-07`) surface parity checks in `noko-surface`.

### Reference Sources to Imitate / Trace (Read-Only)
- Plan format & template: `impl-plans/templates/plan-template.md`, `impl-plans/README.md` (keep plan < 600 lines, hard cap < 1,000 lines, no full function bodies).
- Upstream refs: `/Users/taco/gits/tacogips/vemna/internal/{specialist,surface,observe}/*`, `vemna/impl-plans/active/p4-core-{specialist-store,surface-observe}.md`, `vemna/impl-plans/completed/run04-{specialist-store,observe}.md`, `vemna/impl-plans/active/run04-surface.md`.

### Explicit Non-Goals & Forbidden Changes
- Do NOT write Rust production code in `src/` or edit `Cargo.toml`, `mise.toml`, `design-docs/`, `formal/`, `impl-plans/README.md`, `AGENTS.md`, or `CLAUDE.md`.
- Do NOT write to `/Users/taco/gits/tacogips/vemna` or `/Users/taco/gits/tacogips/riela`.
- Do NOT carry forward `"gateway"` surface rows, `"addon"` user-facing names, `kaiba/*`, `monja`, Swift-migration bookkeeping, or Apple commands as built-in workflow plugins (`U-P4-07`, D12/D16/D20).
- Write in English with zero emojis. Do NOT run git commits, branches, or worktrees.

---

## Deliverables and Exact Technical Requirements

### Deliverable 1: `impl-plans/active/p4-specialist-surface-observe.md` (Crates: `noko-specialist`, `noko-observe`, `noko-surface`)
Must specify subtasks, module trees, trait/struct/enum signatures, invariants, pitfalls, and test matrices covering:
1. **`noko-specialist` (Depends on `noko-session` and `noko-store-sqlite`)**:
   - Shares `<root>/runtime-message-log.sqlite` and `RuntimeTx`; whole-second UTC ISO 8601 timestamps (`YYYY-MM-DDTHH:MM:SSZ`) for exact lexicographic SQL comparison.
   - **Pure Request Router (`router.rs`)**: total, deterministic, order-independent `settle(route, decisions, eligible_ids, priority)`: `Status`/`Cancel` routes -> `RoutingOutcome::Status`; ineligible decisions ignored; deduplicated/sorted claimants; `Status` + `Claim` conflict -> `RoutingClarification`; highest-priority claimant (earliest in `priority`, unlisted last, lexicographic `specialist_id` tie-break) -> `NewWork(owner)`; else `NeedsClarification` if any clarification exists, else `Unclaimed`; 512-codepoint reason truncation.
   - **Relational Store Invariants (`store/`, `dispatch.rs`, `delivery.rs`, `lease.rs`, `monitor.rs`, `status_reply.rs`)**:
     - Optimistic concurrency: every task mutation increments `version` by `1`; stale `expected_version` fails with `TaskVersionConflict` and zero state change.
     - Owner capacity cap: at most `capacity` active tasks per owner across `{Queued, Running, NeedsClarification, CancelRequested}`.
     - Dispatch & launch fencing: strict phase order (`Preflighted -> LaunchAuthorized -> MonitorBound -> NodeStarted`), non-`Prepared` dispatch never relaunched, `reopen_unstarted` only when child session is `Created` with zero executions, `ReserveDispatch` atomically saves child `Created` snapshot via `RuntimeTx::save_snapshot_tx`.
     - Head-of-line outbox & fenced delivery: head-of-line ordering per `(task_id, destination)`, `complete_delivery` requires matching generation, transitions to `Delivered` at most once per `(event_id, destination)`, stale `Delivering` receipts fenced to `Uncertain`, `Uncertain` NEVER auto-retried, backoff clamped to `[1, 60]` seconds.
     - Service lease & monitor control: single holder per generation, takeover strictly after `stale_after` with strictly higher generation, stale renew/release no-op; `decide_monitor_poll` returns `Cancel` iff `CancelRequested` and rejects mismatched control-token hashes without mutation.
     - Status replies & continuations: `Fresh | Stale | Unavailable` classification at `300s`, deterministic event/continuation IDs, clarification continuations, capacity-wait reopening.
2. **`noko-observe` (Depends on `noko-session` and `noko-loop`; ZERO SQLite dependency)**:
   - `ProgressDigest`: status, failure kind, current step/stage, new execution count, effective step budget, gate visit counts, latest backend event age, active backend.
   - Cycle-safe session rollup (`rollup.rs`): children grouped by `parent_session_id` ordered by `(created_at, session_id)`, visited set prevents cycles (every session visited at most once), truncation metadata only when `include_children == true`, `is_terminal_node` iff session and all descendants are terminal; consumes `SnapshotLoader` from `noko-session`.
   - Backend activity classifier & `ProbeRegistry`: total classifier over `(active_threshold_ms = 30_000, stalled_threshold_ms = 180_000)` -> `Active | Quiet | StalledSuspect | Unknown` with correlated-artifact double-condition gating for `StalledSuspect`.
3. **`noko-surface` (Zero `noko-*` dependencies)**:
   - Static parity catalog enumerating supported CLI, GraphQL, Web API, and library capability rows, explicitly including D20 `herdr`-style plugin CLI commands (`noko plugin {install,uninstall,update,link,unlink,enable,disable,list,config-dir,action,log}`), excluding `kaiba`, `monja`, Swift-migration bookkeeping, `"gateway"` family rows (D12), and Apple commands as built-in workflow plugins (D16).
   - `invariant_violations(&catalog)` verifying ID uniqueness, required surface mappings, exclusions, and **zero `"gateway"` or `"addon"` user-facing surface leakage** (`U-P4-07`).
   - `check_surface(surface_kind, enumerated_ids)` bijection gate for Phase 6–8 test suites.
4. **Lean 4 Traceability**: Cross-reference `formal/NokoSpec/Core/SpecialistStore.lean`.

---

## Parallel Execution and Edit Safety Protocol
- Read the latest `design-docs/specs/design-workflow-runner.md` (§10, §11, §12) before writing.
- Touch ONLY this plan's declared `writePaths`:
  - `impl-plans/active/p4-specialist-surface-observe.md`
  - `impl-plans/active/wave5-p4-plans-specialist-surface.md`

---

## Verification Commands and Required Evidence

```bash
test -s impl-plans/active/p4-specialist-surface-observe.md \
  && wc -l impl-plans/active/p4-specialist-surface-observe.md \
  && rg -n 'TaskVersionConflict|Uncertain|SnapshotLoader|ProgressDigest|invariant_violations|check_surface|noko plugin|SpecialistStore\.lean' impl-plans/active/p4-specialist-surface-observe.md
```
Expected evidence: file exists and is non-empty, line count `< 1000`, and `rg` exits `0`.

---

## Completion Criteria
- [x] `impl-plans/active/p4-specialist-surface-observe.md` written covering `noko-specialist`, `noko-observe`, `noko-surface`, D12/D16/D20/D21 (`U-P4-07`) compliance, test matrices, and `SpecialistStore.lean` traceability.
- [x] Verification command passes with exit status `0` and file under 1,000 lines.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Authored the Phase 4 specialist, observability and surface plan with test matrices, dependency boundaries and Lean traceability.
**Verification**: The assigned nonempty, line-count and required-term gate passed; the plan is below 1,000 lines.
**Blockers**: None for this authoring task. Independent review and finalization are downstream.
