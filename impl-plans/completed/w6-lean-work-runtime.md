# Wave 6 Lean 4 Specification: Work Runtime (`WorkRuntime.lean`)

**Plan ID**: `w6-lean-work-runtime`
**Workflow Mode**: issue-resolution (Wave 6 Lean 4 specification execution; Phase 5 Rust plans remain gated under D17/D21)
**Status**: Completed
**Wave**: 1 (Parallelizable; zero dependencies)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#2-subsystem-1-work-runtime-cratescorenoko-work`, `#71-formalnokospecruntimeworkruntimelean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scope

Author the complete, warning-free, zero-`sorry`, zero-`admit` Lean 4.36.0 formal specification and machine-checked proofs for `NokoSpec.Runtime.WorkRuntime`, governing `crates/core/noko-work` (`impl-plans/active/p5-work-runtime.md`).

### Scope and Write Ownership

- **Depends On**: None
- **Write Paths**: `formal/NokoSpec/Runtime/WorkRuntime.lean`, `impl-plans/active/w6-lean-work-runtime.md`, `formal/.lake/build`
- **Shared Paths**: None
- **Artifact Roots**: `formal/.lake/build` (used strictly by `lake build NokoSpec.Common.Rel` so `import NokoSpec.Common.Rel` compiles cleanly; this is the sole Wave 1 plan writing to `formal/.lake/build`).
- **Non-Goals / Forbidden Changes**:
  - Do NOT edit `formal/NokoSpec/Runtime.lean`, `formal/NokoSpec.lean`, `formal/NokoSpec/Common/*`, `formal/NokoSpec/Foundation/*`, `src/`, `Cargo.toml`, `mise.toml`, `AGENTS.md`, `CLAUDE.md`, `design-docs/*`, `impl-plans/active/p5-*.md`, or read-only reference repos.
  - Do NOT run full `lake build` in Wave 1 (only `lake build NokoSpec.Common.Rel` followed by `lake env lean -DwarningAsError=true NokoSpec/Runtime/WorkRuntime.lean`); Wave 2 `w6-lean-runtime-hub` wires `Runtime.lean`/`NokoSpec.lean` and runs full `lake build`.
  - Do NOT use `sorry`, `admit` (as tactic or identifier — never name a function `admit`), custom `axiom`, `@[implemented_by]`, or Mathlib imports.

### Existing Patterns to Imitate

- `formal/NokoSpec/Common/Rel.lean:Table`, `Table.lookup`, `Table.upsert`, `Table.erase`, `Table.Unique`, `Txn`, `Txn.bind`, `run`, `error_rollback`, `bind_second_error_rollback`.
- `formal/NokoSpec/Common/AssocMap.lean:lookup_insert_same`, `lookup_insert_other`, `lookup_erase_same`, `lookup_erase_other`, `insert_unique`.
- `formal/NokoSpec/Foundation/Flock.lean` — idiomatic state invariants, validity preservation theorems, and `#guard` sanity assertions under Lean 4.36.0 `-DwarningAsError=true`.

---

## 2. Target File, Symbols, and Proof Obligations

### Deliverable: `formal/NokoSpec/Runtime/WorkRuntime.lean` (`namespace NokoSpec.Runtime.WorkRuntime`, imports `NokoSpec.Common.Rel`)

| Category | Required Symbols / Signatures |
|---|---|
| Domain enums | `TaskState` (`draft \| ready \| scheduled \| waiting \| running \| verifying \| needsDecision \| succeeded \| failed \| cancelled \| superseded`, with `TaskState.isTerminal : TaskState -> Bool`), `AttemptState` (`prepared \| running \| terminal \| reconciled`), `LaunchPhase` (`reserved \| authorized \| nodeStarted \| fenced \| terminal`), `DecisionKind` (`start \| resume \| rerun \| recover \| replan \| wait \| proposeWorkflowChange \| accept \| reject \| cancel \| stop \| handover \| answer \| takeover`), `DecisionProducer` (`system \| deterministicDirector \| agentDirector \| human`), `HandoverStatus` (`unsealed \| sealed \| consumed`), `LeaseState` (`active \| fenced \| released`), `FindingSeverity` (`low \| medium \| high \| critical`), `FindingStatus` (`open \| resolved \| dismissed`), `GateOutcome` (`pending \| accepted \| rejected`), `CompletionVerdict` (`satisfied \| unmet`) |
| Relational state (`Rel.Table` / `Rel.Txn`) | Record structures `TaskRec`, `AttemptRec`, `LeaseRec`, `CancellationRec`, `DecisionRec`, `HandoverRec`, `FindingRec`, `GateRequirement`; `WorkState` containing `Rel.Table` maps for `tasks`, `attempts`, `leases`, `cancellations`, `appliedDecisions`, `handovers`, plus `ValidWorkState : WorkState -> Prop` (encoding at most one live `prepared \| running` attempt per task and unique table keys); `WorkTxn R := Rel.Txn WorkState WorkError R` |
| Pure transition functions | `reserveAttempt`, `authorizeLaunch`, `recoverPreLaunch`, `requestCancellation`, `reconcileAttempt`, `fenceOrphan`, `sealHandover`, `applyDecision`, `grantTakeover`, `evaluateCompletion` |
| Required proved theorems (all 7) | 1. **`reserveAttempt_single_live`**: From any `ValidWorkState s`, `reserveAttempt` succeeds only when no live (`prepared \| running`) attempt exists for `taskId`, and preserves the single-live-attempt invariant on the resulting state. 2. **`workTxn_error_rollback`**: For any `txn : WorkTxn R` returning `.error err`, `Rel.run txn s = s` (directly via `Rel.error_rollback`). 3. **`applyDecision_terminal_refused`**: Whenever `task.state.isTerminal = true`, `applyDecision` returns `.error` and never transitions the task to another state. 4. **`applyDecision_idempotent_replay`**: Re-applying an existing `decisionId` with an identical payload returns the stored application result without mutating `WorkState`, while a conflicting payload for the same `decisionId` returns `.error`. 5. **`fenceOrphan_strict_fence_increase` & `takeover_single_winner`**: `fenceOrphan` strictly increases `task.fence` (`task'.fence > task.fence`) and rejects stale-fence heartbeats; `grantTakeover` succeeds for at most one successor per sealed handover (refusing unsealed, already-consumed, unanswered-question, or checkpoint-failed handovers, and failing closed on a second takeover attempt). 6. **`pendingCancellation_blocks_launch_and_reconcile`**: Whenever an unacknowledged cancellation exists for `attemptId`, `authorizeLaunch`, `recoverPreLaunch`, and `reconcileAttempt` all return `.error`. 7. **`evaluateCompletion_blocking_finding_unmet`** (`D21-W6-04`): If any required gate has an open blocking finding (`status = .open` and blocking severity), `evaluateCompletion` never returns `.satisfied` (returns `.unmet`). |

---

## 3. Key Pitfalls and Edge Cases

- **Do NOT use `admit` anywhere**: Avoid naming any constructor, field, or helper `admit` (use `accept` / `reserve` / `allow` instead) so Wave 6 `\b(sorry|admit)\b` grep exits clean.
- **Lean 4.36.0 `-DwarningAsError=true`**: Eliminate all unused hypotheses, unused local variables, and unused `simp` lemmas (`_h` prefix only when genuinely unused in a signature).
- **Idempotent replay equality**: Model `DecisionRec.samePayload` ignoring `createdAt` so `applyDecision_idempotent_replay` proves both same-payload replay (different timestamps allowed) and conflicting-payload rejection.
- **Concrete `#guard` sanity checks**: Include executable `#guard` checks exercising single-live-attempt rejection, terminal-task refusal, idempotent vs conflicting decision replay, orphan fencing + stale heartbeat rejection, single-winner takeover (and refusal on unanswered question / checkpoint failure), cancellation blocking launch & reconcile, and open blocking finding preventing `.satisfied` even when a gate is marked `.accepted`.

---

## 4. Verification Commands and Completion Criteria

Run in foreground from workspace root:

1. `cd formal && lake build NokoSpec.Common.Rel && lake env lean -DwarningAsError=true NokoSpec/Runtime/WorkRuntime.lean` -> exits `0` with zero warnings and zero errors.
2. `(grep -rnE '\b(sorry|admit)\b|^\s*axiom\b|implemented_by' formal/NokoSpec/Runtime/WorkRuntime.lean; s=$?; test "$s" -eq 1)` -> exits `0` (zero matches).

### Completion Criteria

- [x] `formal/NokoSpec/Runtime/WorkRuntime.lean` defines all required types, relational `WorkState` over `NokoSpec.Common.Rel`, transitions, all 7 proved theorems, and `#guard` checks
- [x] Both verification commands exit `0` with zero warnings, zero `sorry`/`admit`, zero custom axioms
- [x] Progress Log below updated by the implementing worker

---

## 5. Progress Log

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Plan authored for Wave 1 parallel fanout execution.
**Notes**: Sole Wave 1 plan authorized to build `NokoSpec.Common.Rel` into `formal/.lake/build` (`artifactRoots`).

### Session: 2026-11-28 (PLAN-WAVE-6 Step 6 implementation)
**Tasks Completed**: Added the relational model, initial transitions, proofs, and executable guards in `formal/NokoSpec/Runtime/WorkRuntime.lean`.
**Remaining**: Strengthen the completion theorem to state the actual required-gate and finding membership condition; model orphan fencing and handover sealing as stateful transactions with their required effects; validate reservation eligibility and add comprehensive transition guards. Formal review and hub integration remain downstream.
**Notes**: The warning-as-error compiler check passes on the initial model; compilation alone does not establish that these semantic obligations are complete.

### Session: 2026-11-28 (PLAN-WAVE-6 Step 6 continuation)
**Tasks Completed**: Added task eligibility checks, stateful orphan fencing and handover sealing, an explicit membership-based completion proof, and executable checks for reservation, sealing and takeover state changes. Fencing advances beyond both task and lease fences.
**Verification**: Scoped warning-as-error Lean compilation and prohibited-token scan pass. Independent review and runtime hub wiring remain downstream.

### Session: 2026-11-28 (W6-WR-TI-001 test-integrity revision)
**Tasks Completed**: Removed the reservation postcondition guard; proved key uniqueness using `Rel.Table.upsert_unique` and single-live preservation from the input invariant and no-live condition. Tightened conflict and cancellation guards to check exact errors with populated records.
**Verification**: `tmp/noko-plan-wave-6/w6-lean-work-runtime/ti-final-build.log` and `tmp/noko-plan-wave-6/w6-lean-work-runtime/ti-final-scan.log` record the scoped Lean build and prohibited-token scan. Independent review remains pending.

## Related Plans

- **Next**: `w6-lean-runtime-hub.md` (Wave 2)
- **Governs**: `p5-work-runtime.md`
