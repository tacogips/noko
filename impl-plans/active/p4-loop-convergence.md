# Phase 4 Loop Convergence Implementation Plan

> **SUPERSEDED (D-P11-LOOP-FORMAL-ACCEPT, 2026-12-10):** the loop model in this plan is superseded by the
> ratified Riela loop model (loops are expressed as workflow transitions/steps run by the Riela-compatible
> runner, with Lean proofs under `formal/NokoSpec/Services/`). Sections below are historical; do not implement
> from them without re-checking `target/IMPL-07/p7-decisions.md` (D-P11-LOOP-FORMAL-ACCEPT).


**Status**: Ready  
**Design Reference**: [Workflow runner §§2, 6, 8.4, 11–13](../../design-docs/specs/design-workflow-runner.md), [decisions D15, D19, D21](../../design-docs/specs/decisions.md)  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement `noko-loop` as deterministic, side-effect-free engines over `noko-workflow` and `noko-session` types. Consume or re-export `noko_workflow::loop_model` and `noko_workflow::loop_evidence` leaf types rather than redefining them, preserving the acyclic crate DAG. Runner execution, dispatch and event publication remain with their respective plans. Trace policy and budget obligations to `formal/NokoSpec/Core/LoopPolicy.lean`, and convergence, routing and reserve to `formal/NokoSpec/Core/LoopConvergence.lean`. Phase 4 code starts only after D17 review.

## Tasks and module ownership

| Task | Module groups under `crates/noko-loop/src/` | Depends on | Status |
|---|---|---|---|
| L1 | `gate.rs`, `fingerprint.rs` (workflow leaf types imported) | workflow and session models | NOT_STARTED |
| L2 | `convergence.rs`, `routing.rs` | L1 | NOT_STARTED |
| L3 | `corridor.rs`, `policy.rs` | workflow graph, L1 | NOT_STARTED |
| L4 | `cost.rs`, `lineage.rs`, `evidence.rs`, `diff.rs`, `regression.rs`, `notify.rs`, `stats.rs` | L1 | NOT_STARTED |
| L5 | tests and Lean traceability | L1–L4 | NOT_STARTED |

Group related files into at most eight ownership modules, splitting submodules as needed. L2, L3 and L4 can proceed in parallel after L1 with disjoint files.

### L1: metadata, gate parsing and fingerprints

```rust
pub use noko_workflow::loop_model::{Metadata, StepMetadata, Policies, Convergence, Budget, Concurrency, Notifications, SelfEvolution, Gate, AcceptWhen, EvidenceRequirement};
pub use noko_workflow::loop_evidence::{GateDecision, GateResult, RecoveryLineage, EvidenceManifest};
pub fn parse_gate(output: &serde_json::Value, state: StepOutcome, policy: &AcceptWhen) -> GateResult;
pub fn fingerprint(finding: &ReviewFinding) -> String;
```

Model evidence requirements, mutation/process/network/redaction policies, convergence enabled/caps/on-stall, token/wall/attempt budgets and on-exceeded, concurrency maximum/on-busy, notifications, gate acceptance and self-evolution. Missing or unknown decisions default to NeedsWork; advisory-failed or skipped steps produce Skipped. `accept_when` synthesizes blocking findings `gate-policy-decision`, `gate-policy-max-high-findings`, `gate-policy-max-medium-findings` when their constraints fail. Use `id:<id>` unless ID begins `gate-policy-`; otherwise use `message:<file_path>\0<whitespace_collapsed_message>` so generated policy IDs do not collapse distinct findings.

### L2: convergence and routing

```rust
pub struct ConvergenceTracker;
pub enum ConvergenceViolationKind { GateVisitsExceeded, RepeatedFindingsStall }
pub struct ConvergenceViolation { pub kind: ConvergenceViolationKind, pub gate_id: String, pub fingerprints: Vec<String> }
impl ConvergenceTracker { pub fn observe(&mut self, gate_id: &str, result: &GateResult, policy: &Convergence) -> Option<ConvergenceViolation>; }
pub fn reconcile_review_routing(output: &serde_json::Value, flags: &RoutingFlags) -> RoutingReconciliation;
```

Maintain per-gate visits, blocking visits and consecutive rejection streak separately. Accepted never increments blocking visits and clears the rejection streak. Compare rejected/needs-work fingerprint sets by set equality and increment `repeated_rounds` for repeats; skipped counts toward the blocking cap but does not extend a rejection streak. Gate visit cap fires when blocking visits exceed the limit; repeated stall fires at its threshold; visit-cap violation takes precedence and each gate triggers at most once. Diagnostics include at most eight sorted fingerprints. Reconcile completion-review `goalAchieved` and `needs_work`/`needs_replan`/`accepted` decisions with flags; suppress `always: true` whenever needs-work or needs-replan is active and record one diagnostic per correction.

### L3: terminal corridor and policy

```rust
pub struct TerminalCorridor { pub entry_step_id: StepId, pub steps: Vec<StepId> }
pub fn select_terminal_corridor(graph: &WorkflowGraph, from: &StepId, selected: Option<&[TransitionTarget]>) -> Option<TerminalCorridor>;
pub fn acyclic_remaining_step_bound(graph: &WorkflowGraph, from: &StepId) -> Option<usize>;
pub fn has_reachable_dispatch_boundary(graph: &WorkflowGraph, from: &StepId, selected: Option<&[TransitionTarget]>) -> bool;
pub enum EffectiveConvergencePolicy { Authored(Convergence), Default(Convergence), Disabled, Inactive }
pub fn effective_convergence_policy(metadata: &Metadata, context: &PolicyContext) -> EffectiveConvergencePolicy;
pub fn evaluate_preflight(policy: &Policies, request: &PreflightRequest) -> Vec<PolicyViolation>;
pub fn evaluate_step(policy: &Policies, step: &StepPolicyInput) -> Vec<PolicyViolation>;
pub fn contains_nested_process(command: &str, name: &str) -> bool;
pub fn evaluate_budget(budget: &Budget, usage: &Usage, state: &BudgetState) -> Option<BudgetViolation>;
```

Select a unique common linear chain of unconditional local steps (label absent, `always`, or `true`) ending at a transition-less sink; exclude gates and reachable workflow/resume/fanout dispatch boundaries, respecting selected-transition overrides. Return an acyclic longest remaining local-path bound only when no reachable cycle exists. Default convergence is (4 visits, 2 repeated rounds); distinguish authored, disabled and inactive. On default stall, runner may route to corridor or emit `loop_stall`; reserve `max(3, corridor length)` steps and preserve that corridor, with runner owning routing and publication. Check entry attempt budget and step-boundary token/wall budget; classify violation with fail/warn policy and trigger at most once monotonically.

Preflight and per-step checks cover write-root allowlists, allowed backends, redaction and process/network policies. Nested-process matcher is case-insensitive and boundary-aware: `(^|[\s;&|()])<name>($|[\s;&|()])`; treat command name as literal, not regex syntax. Ensure root checks use path components rather than string prefixes; no side effects or process spawning.

### L4: supporting pure engines

```rust
pub struct CostAccumulator { pub tokens: i64, pub cost: i64 }
impl CostAccumulator { pub fn add(&mut self, tokens: i64, cost: i64); }
// RecoveryLineage and EvidenceManifest are re-exported from noko_workflow::loop_evidence above.
pub fn project_evidence(snapshot: &SessionSnapshot, requirements: &[EvidenceRequirement]) -> EvidenceManifest;
pub fn structural_diff(before: &serde_json::Value, after: &serde_json::Value) -> Vec<JsonChange>;
pub enum RegressionVerdict { Improved, Unchanged, Regressed }
pub fn regression_verdict(before: &GateResult, after: &GateResult) -> RegressionVerdict;
pub fn build_notification(outcome: &LoopOutcome, config: &Notifications) -> Notification;
pub fn session_overview(snapshot: &SessionSnapshot) -> SessionOverview;
pub fn workflow_stats(snapshots: &[SessionSnapshot]) -> WorkflowStats;
```

Use saturating `i64` accumulation; preserve recovery lineage, deterministic evidence ordering and structural JSON differences. Compute regression verdict, outcome notification, overview and statistics without I/O. Define concrete supporting domain types and their failure cases from upstream capability references in implementation, without pulling orchestration into this crate.

## Test matrix

| Area | Required cases and expected result |
|---|---|
| Gates | All decisions, unknown/missing default, advisory failure and skipped; each acceptance limit; synthetic policy findings retain distinct message fingerprints; stable whitespace normalization and IDs. |
| Convergence | Accepted never consumes blocking count and clears streak; equal sets with different ordering repeat, changed sets reset; cap boundaries and precedence; skipped behavior; independent gate state, single trigger and sorted maximum eight diagnostics. |
| Routing | `goalAchieved` and each review decision with conflicting flags; needs-work/replan suppress always; one diagnostic for each correction, already consistent flags unchanged. |
| Corridor | Linear sink, branching common chain, ambiguous chains, conditional edges, local cycles, dispatch boundaries, gates and selected transition; acyclic bound and reserve `max(3,len)` including short/long chains. |
| Policy | Case-insensitive process name at each permitted boundary, embedded substrings and literal metacharacters; allowed/denied roots including sibling prefix and traversal; backend, network and redaction outcomes; authored/default/disabled/inactive. |
| Budget | Entry attempts and boundary token/wall limits below/at/above threshold; fail/warn classification, overflow, and once-only monotonic trigger. |
| Supporting | Saturation at i64 bounds, lineage, deterministic evidence order, nested structural JSON diff, all verdicts, notifications and aggregate stats. |

Pitfalls: avoid mutating the graph during evaluation, counting accepted visits as blocking, using set ordering as equality, allowing `always` to bypass review, or matching nested commands as substrings. Runner owns dispatch and terminal effects; pure policy decisions must be reproducible.

## Phase 4 verification

```sh
CARGO_TERM_QUIET=true cargo test -p noko-loop
CARGO_TERM_QUIET=true cargo clippy -p noko-loop --all-targets -- -D warnings
cd formal && lake build
```

Compare boundary and threshold tests to `LoopPolicy.lean` and `LoopConvergence.lean`; full serial Lean wiring belongs to the downstream formal plan.

## Completion criteria

- [ ] L1–L4 pure engines and data types implemented with no I/O.
- [ ] Test matrix and Phase 4 verification pass.
- [ ] Policy, convergence, routing and reserve traced to Lean obligations.

## Progress Log

### 2026-11-28
Plan authored; Phase 4 implementation has not started.
