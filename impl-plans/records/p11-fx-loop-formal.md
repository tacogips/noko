# P11-FX-LOOP-FORMAL: loop design and formal alignment

Date: 2026-12-08. Authority: D-P11-RIELA-LOOP-ACCEPT (`p7-decisions.md`).
Specification: `design-docs/specs/design-workflow-runner.md` sections 6 and 8.4.

## Aligned with the runner

| Subject | Runner source (unchanged) | `noko-loop` | Lean (`NokoSpec/Core`) |
| --- | --- | --- | --- |
| Convergence tracker | `loop_guard/tracker.rs` | `convergence::ConvergenceTracker` | `LoopConvergence.recordGateVisit` |
| Gate visit | `loop_guard/gate.rs` | `gate_visit` (new) | `visitDecision`, `normalizeDecision` |
| Publication and advisory guard | `loop_guard/mod.rs` | `convergence::{publication_guard, advisory_guard_fails}` | `publicationGuard`, `advisoryGuardFails` |
| Review routing | `loop_guard/review_routing.rs` | `convergence::reconcile_review_routing` | `reconcileRouting` |
| Corridor and reserve | `loop_guard/corridor.rs` | `corridor::{select_gate_corridor, violation_corridor, should_redirect_to_reserve}` | `selectCorridor`, `violationCorridor`, `shouldRedirectToReserve` |
| Policy selection | `loop_guard/mod.rs` | `policy::effective_convergence_policy` | `LoopPolicy.effectiveConvergencePolicy` |
| Loop budget | `loop_guard/mod.rs` | `budget::enforce_before_step` | `enforceBudget`, `admittedAttempts` |

Conformance: the formal harness replays Lean oracle vectors against `noko-loop`;
`noko-loop/tests/runner_equivalence.rs` compiles the runner `loop_guard` sources
and compares them with `noko-loop`.

## Deliberately distinct (kept)

- `noko_loop::gate::parse_gate`: read-only projection of trusted review
  receipts for `session gates` and GraphQL loop views. It reads the top-level
  output, fails closed on malformed data and never drives routing or
  convergence. The runtime visit is `gate_visit::project_gate_visit`.
- `noko_loop::corridor::select_terminal_corridor`: forward topology query backing
  `WorkflowGraph.lean`. No runtime path uses it.

## Theorem trace (superseded model to current)

The old model (visit cap at equality, skips ignored, no reset, gate-list corridor
exclusion) is removed. Current `LoopConvergence.lean` theorems, by claim:

| Claim | Theorems |
| --- | --- |
| Termination under the guard | `cap_plus_one_blocking_visits_trip`, `blocking_run_trips`, `exceeded_cap_detected`, `repeated_rejected_fingerprints_detect_stall`, `predecessor_is_forced`, `grow_forced`, `corridor_is_forced_path`, `selected_corridor_terminates` |
| Gate stops the loop | `declared_violation_stops_loop`, `default_violation_leaves_revision`, `non_gate_or_clean_publication_unchanged`, `policy_violation_is_never_accepted`, `always_cannot_bypass_revision` |
| Budget bound | `admitted_attempts_bounded`, `attempt_bound_always_fails`, `failing_budget_blocks_next_step`, `within_budget_never_fails`, `reserve_redirect_fits_budget`, `terminal_reserve_at_least_three_and_corridor` |
| Tracker facts and limits | `acceptance_resets`, `non_accepted_visit_counts`, `visit_cap_is_exceed_only`, `stalled_gate_reports_once`, `alternation_never_trips`, `unknown_gate_decision_needs_work`, `ordinary_step_without_gate_payload_has_no_visit` |

`alternation_never_trips` is a limit, not a guarantee: convergence alone does not
bound a run that alternates acceptance and rejection; the step budget does.

## Follow-ups

- P11-FX-RIELA-TOKENS (Bucket A, ratified): `maxTotalTokens` capture,
  `loop.required` preflight, stall and routing events,
  `_nokoDisableDefaultLoopGuard` tamper check.
- Runner delegation (Bucket A): make `noko-runner` `loop_guard` call `noko-loop`
  and drop the duplicate; the module comments in `tracker.rs` and `corridor.rs`
  still say `noko-loop` differs. Runner edits were excluded from this slice.
- Zero convergence bounds (Bucket A): Riela rejects `maxGateVisits` and
  `maxRepeatedFindingRounds` of 0 (`WorkflowLoopValidation.swift`); Noko
  `noko-workflow` `step_policy` does not. Outside this write set.
- Stale plan text (Bucket C): `impl-plans/active/p4-loop-convergence.md` and
  `p4a-06-noko-loop.md` still describe the superseded model. Outside this write
  set; section 6 of the runner design supersedes them.
- Formal coverage gate (Bucket A): `scripts/coverage.sh` stops on the existing
  exclusion `NokoSpec.Services.AutonomousTaskPool.abortMergeCommit`, whose reason
  lacks a required decision reference. Not changed here.
