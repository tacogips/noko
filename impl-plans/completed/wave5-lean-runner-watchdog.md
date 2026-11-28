# Wave 5 Child Plan: Lean 4 Core Specifications for RunnerCore & NodeStallWatchdog (D18)

**Plan ID**: `wave5-lean-runner-watchdog`
**Status**: Completed
**Wave**: 1 (parallel, no dependencies)
**Design References**: `design-docs/specs/design-workflow-runner.md` (§7, §11, §12 `U-P4-10`), `design-docs/specs/design-node-stall-recovery.md` (§4, §5, §6, §7.3, §10, §11), `design-docs/specs/decisions.md` (D17, D18, D19, D21)
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## Intent and Context

Author two complete, sorry-free, warning-free Lean 4.36.0 specification and proof modules:
1. `formal/NokoSpec/Core/RunnerCore.lean` (namespace `NokoSpec.Core.RunnerCore`)
2. `formal/NokoSpec/Core/NodeStallWatchdog.lean` (namespace `NokoSpec.Core.NodeStallWatchdog`)

`NodeStallWatchdog.lean` is a flagship Wave 5 acceptance deliverable (D18 + W5-DES-05) proving bounded nudges (`≤ maxNudges`, default `2`), progress-reset (including progress observed during failed or timed-out follow-up delivery via `decideDeliveryFailureAction`), deterministic escalation to fresh-session handover-prompt restart selecting both `SessionMode.fresh` and `RestartPrompt.handoverSynthesized`, pre-threshold/pre-grace preservation, recovery-ready exhaustion to `.failStalled`, shared restart cap invariant, and resume charge conservation.

Both modules MUST be standalone over `NokoSpec.Common.*` (NO cross-`NokoSpec.Core.*` imports) so Wave 1 typechecks cleanly via `lake env lean -DwarningAsError=true`.

### Existing Code Patterns to Imitate (Read-Only)
- `formal/NokoSpec/Common/{AssocMap,ListLemmas,Rel,WriteRetry}.lean`
- Spec contract: `design-docs/specs/design-node-stall-recovery.md` (§5, §6, §10) and `design-docs/specs/design-workflow-runner.md` (§7, §11).

### Explicit Non-Goals & Forbidden Changes
- Do NOT edit `formal/NokoSpec/Core.lean`, `formal/NokoSpec.lean`, `formal/lakefile.toml`, `formal/NokoSpec/Common/*`, `design-docs/`, `src/`, `Cargo.toml`, or any sibling file.
- Do NOT run `lake build` in Wave 1 (use `lake env lean -DwarningAsError=true` only).
- Zero `sorry`, zero `admit`, zero vacuous theorems, zero warnings under `-DwarningAsError=true`.
- Write in English with zero emojis. Do NOT run git commands.

---

## Deliverables and Exact Theorem Contracts

### Deliverable 1: `formal/NokoSpec/Core/RunnerCore.lean`
- **Namespace**: `NokoSpec.Core.RunnerCore`
- **Modeled Data & Functions**:
  - **Step Budget**: `effectiveBudget (cliMaxSteps : Option Nat) (stepCount maxLoop : Nat) : Nat` (`some n => n`, `none => max 1 (stepCount + maxLoop)`), bounded loop step transition `stepRun` refusing execution once `executed ≥ budget`.
  - **Outcome Race Precedence**: `RaceOutcome` (`parentCancel | supervisorDeadline | normalComplete | watchdogRecovery | pending`), `resolveOutcomeRace (parentCancelled supervisorExpired normalCompleted watchdogClaimed : Bool) : RaceOutcome` implementing strict precedence `parentCancel > supervisorDeadline > normalComplete > watchdogRecovery`.
  - **Staged Publication Replay**: `StepExecState` (`hasPendingRoute`, `hasAcceptedOutput`, `adapterDispatches : Nat`), `replayOrDispatch` replaying staged publication with zero adapter dispatch when `hasPendingRoute && hasAcceptedOutput`, and idempotent on repeated replay.
  - **Prompt Size Spill Compaction**: `spillStep (budget : Nat) (totalBytes : Nat) (candidates : List Nat)` choosing a candidate `c` reducing `totalBytes` (modeling `≥ 4096` byte spillable items down to stub size) and structurally terminating loop `compactPrompt` on `candidates.length`.
- **Mandatory Substantive Theorems**:
  1. `step_count_bounded_by_budget`: starting from `executed = 0`, any trace of `stepRun` preserves `executed ≤ budget`.
  2. `computed_default_budget_ge_one`: `effectiveBudget none stepCount maxLoop ≥ 1`.
  3. `race_parent_cancel_always_wins`: `resolveOutcomeRace true se nc wc = .parentCancel`.
  4. `race_supervisor_beats_normal_and_watchdog`: `resolveOutcomeRace false true nc wc = .supervisorDeadline`.
  5. `race_normal_beats_watchdog`: `resolveOutcomeRace false false true wc = .normalComplete`.
  6. `race_watchdog_only_when_no_higher_priority`: `resolveOutcomeRace pc se nc wc = .watchdogRecovery -> pc = false ∧ se = false ∧ nc = false ∧ wc = true`.
  7. `staged_replay_zero_dispatch_and_idempotent`: when `hasPendingRoute = true ∧ hasAcceptedOutput = true`, `replayOrDispatch` increments `adapterDispatches` by `0` and leaves staged-replay result idempotent.
  8. `prompt_compaction_terminates_and_bounds`: `compactPrompt` terminates in at most `candidates.length` steps, never increases `totalBytes`, and if total reducible bytes exceed `totalBytes - budget`, produces `resultBytes ≤ budget`.

### Deliverable 2: `formal/NokoSpec/Core/NodeStallWatchdog.lean`
- **Namespace**: `NokoSpec.Core.NodeStallWatchdog`
- **Modeled Data & Functions (Exact 1:1 Mirror of `design-node-stall-recovery.md` §10)**:
  - `StallStrategy`: `nudge | rerun`
  - `SessionMode`: `reuse | fresh`
  - `RestartPrompt`: `original | handoverSynthesized`
  - `StallConfig`: `enabled : Bool`, `checkIntervalSeconds`, `stallThresholdSeconds`, `nudgeGraceSeconds`, `strategy : StallStrategy`, `maxNudges : Nat`, `maxHandoverRestarts : Nat`; `defaultConfig` with `maxNudges := 2`, `maxHandoverRestarts := 2`, `checkIntervalSeconds := 30`, `stallThresholdSeconds := 180`, `nudgeGraceSeconds := 90`, `strategy := .nudge`.
  - `StallState`: `idleSeconds`, `idleSinceLastNudgeSeconds`, `consecutiveNudges`, `handoverRestarts : Nat`, `supportsFollowUp`, `progressSinceLastNudge : Bool`, `sessionMode : SessionMode`, `restartPrompt : RestartPrompt`.
  - `StallAction`: `none | resetNudges | nudge | rerun | handoverRestart | failStalled`.
  - `recoveryReady (cfg : StallConfig) (st : StallState) : Prop` and `nudgeEligible (cfg : StallConfig) (st : StallState) : Prop`.
  - `decideStallAction (cfg : StallConfig) (st : StallState) : StallAction` implementing the exact 3-branch rules in `design-node-stall-recovery.md` §5.
  - `decideDeliveryFailureAction (cfg : StallConfig) (st : StallState) (progressedDuringSend : Bool) : StallAction` (W5-DES-05):
    - If `progressedDuringSend = true` -> `.resetNudges`
    - Else if `st.handoverRestarts ≥ cfg.maxHandoverRestarts` -> `.failStalled`
    - Else if `st.consecutiveNudges > 0` -> `.handoverRestart`
    - Else -> `.rerun`
  - `applyAction (act : StallAction) (st : StallState) : StallState`:
    - `.nudge` -> `{ st with consecutiveNudges := st.consecutiveNudges + 1 }`
    - `.resetNudges` -> `{ st with consecutiveNudges := 0 }` (preserves `handoverRestarts`)
    - `.rerun` -> `{ st with consecutiveNudges := 0, handoverRestarts := st.handoverRestarts + 1, restartPrompt := .original }`
    - `.handoverRestart` -> `{ st with consecutiveNudges := 0, handoverRestarts := st.handoverRestarts + 1, sessionMode := .fresh, restartPrompt := .handoverSynthesized }`
    - `.none` / `.failStalled` -> `st`
  - `ExecutionMarker`: `settledRerun | settledHandover | unacceptedRunning | completed | otherFailed`, and `reconstructCharge (markers : List ExecutionMarker) : Nat` counting ONLY `settledRerun` and `settledHandover`.
- **Mandatory Substantive Theorems**:
  1. `disabled_noop`: `cfg.enabled = false -> decideStallAction cfg st = .none`.
  2. `nudge_guard`: `decideStallAction cfg st = .nudge -> st.consecutiveNudges < cfg.maxNudges ∧ st.supportsFollowUp = true ∧ cfg.strategy = .nudge`.
  3. `bounded_nudges_invariant`: single-step preservation (`st.consecutiveNudges ≤ cfg.maxNudges -> (applyAction (decideStallAction cfg st) st).consecutiveNudges ≤ cfg.maxNudges`) AND inductive trace theorem starting from `consecutiveNudges = 0` (plus specialization `≤ 2` under `defaultConfig`).
  4. `progress_reset_decides_reset`: `cfg.enabled = true -> st.consecutiveNudges > 0 -> st.progressSinceLastNudge = true -> decideStallAction cfg st = .resetNudges`.
  5. `delivery_failure_progress_resets_without_charge` (W5-DES-05): `decideDeliveryFailureAction cfg st true = .resetNudges` AND `(applyAction (decideDeliveryFailureAction cfg st true) st).consecutiveNudges = 0 ∧ (applyAction (decideDeliveryFailureAction cfg st true) st).handoverRestarts = st.handoverRestarts` (even when `st.handoverRestarts ≥ cfg.maxHandoverRestarts`).
  6. `delivery_failure_no_progress_fallback`: `decideDeliveryFailureAction cfg st false` selects `.failStalled` when `handoverRestarts ≥ maxHandoverRestarts`, `.handoverRestart` when below cap and `consecutiveNudges > 0`, and `.rerun` when below cap and `consecutiveNudges = 0`.
  7. `deterministic_escalation_to_handover_fresh_session`: when `cfg.enabled = true`, `st.consecutiveNudges > 0`, `st.progressSinceLastNudge = false`, `st.idleSinceLastNudgeSeconds ≥ cfg.nudgeGraceSeconds`, `st.consecutiveNudges ≥ cfg.maxNudges`, and `st.handoverRestarts < cfg.maxHandoverRestarts`, `decideStallAction cfg st = .handoverRestart`, and `applyAction .handoverRestart st` produces `consecutiveNudges = 0`, `handoverRestarts = st.handoverRestarts + 1`, `sessionMode = .fresh`, AND `restartPrompt = .handoverSynthesized` (contrasted with `(applyAction .rerun st).restartPrompt = .original`).
  8. `pre_threshold_and_pre_grace_preserve_none`: even when `st.handoverRestarts ≥ cfg.maxHandoverRestarts`, `idleSeconds < stallThresholdSeconds` (with `consecutiveNudges = 0`) or `idleSinceLastNudgeSeconds < nudgeGraceSeconds` (with `consecutiveNudges > 0 ∧ progressSinceLastNudge = false`) yields `.none`.
  9. `recovery_ready_exhaustion_fails_stalled`: `recoveryReady cfg st -> ¬ nudgeEligible cfg st -> st.handoverRestarts ≥ cfg.maxHandoverRestarts -> decideStallAction cfg st = .failStalled`.
  10. `shared_restart_cap_invariant`: inductive trace theorem proving `st.handoverRestarts ≤ cfg.maxHandoverRestarts` starting from `handoverRestarts = 0`.
  11. `resume_charge_ignores_unaccepted_running`: appending `.unacceptedRunning` to a marker list does not change `reconstructCharge`, while appending `.settledRerun` or `.settledHandover` increments `reconstructCharge` by `1`.

---

## Verification Commands and Required Evidence

```bash
cd formal \
  && lake env lean -DwarningAsError=true NokoSpec/Core/RunnerCore.lean \
  && lake env lean -DwarningAsError=true NokoSpec/Core/NodeStallWatchdog.lean \
  && ! grep -rnE '\b(sorry|admit)\b' NokoSpec/Core/RunnerCore.lean NokoSpec/Core/NodeStallWatchdog.lean
```
Expected evidence: exit status `0`, zero warnings/errors, zero `sorry`/`admit`.

---

## Completion Criteria
- [x] `formal/NokoSpec/Core/RunnerCore.lean` authored with all mandatory theorems proved cleanly.
- [x] `formal/NokoSpec/Core/NodeStallWatchdog.lean` authored with all 11 mandatory theorem families proved cleanly (including W5-DES-05 `decideDeliveryFailureAction`).
- [x] Both files pass `lake env lean -DwarningAsError=true` with zero warnings and zero `sorry`/`admit`.
- [x] Progress Log updated.

## Progress Log

### Session: 2026-11-28 (Plan Created)
**Tasks Completed**: Plan authored in Step 4.
**Tasks In Progress**: Ready for Wave 1 fanout execution.
**Blockers**: None.

### Session: 2026-11-28 (Implementation)
**Tasks Completed**: Implemented the watchdog decision and delivery-failure model and its theorem families. Implemented runner budget, outcome race, replay, spill selection, and compaction termination/nonincrease.
**Tasks In Progress**: Prove the prompt-compaction budget bound from a substantive total-reducible-bytes premise, and combine it with the other compaction properties in the required theorem. Runner completion remains unchecked.
**Verification**: The plan standalone Lean command passed with exit status 0; rerun it after completing the missing proof.
**Blockers**: None identified; proof work remains.

### Session: 2026-11-28 (Compaction Proof Continuation)
**Tasks Completed**: Proved spill selection eligibility and provenance, reducible-byte conservation across removal, and the budget bound when total eligible reductions cover the excess. Combined the bound with termination and nonincrease in `prompt_compaction_terminates_and_bounds`.
**Tasks In Progress**: None in this implementation phase. Formal review and downstream wiring remain pending.
**Verification**: The standalone Lean command passed on the completed source with exit status 0 and no warnings or forbidden tokens.
**Blockers**: None.
