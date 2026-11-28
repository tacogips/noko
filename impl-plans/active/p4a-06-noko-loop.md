# IMPL-04A Wave 4: noko-loop Implementation Plan

**Plan ID**: `p4a-06-noko-loop`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p4-loop-convergence.md`
**Depends On**: `p4a-02-noko-workflow`, `p4a-04-noko-session`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§6); `design-docs/specs/decisions.md` (`D12`, `D15`, `D19`, `D21`); `formal/NokoSpec/Core/LoopPolicy.lean`; `formal/NokoSpec/Core/LoopConvergence.lean`; `formal/NokoSpec/Core/WorkflowGraph.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-loop` as pure, deterministic, side-effect-free loop engineering engines over `noko-workflow` and `noko-session` types (zero SQLite, zero I/O, zero process spawning): review-gate parsing and finding fingerprinting, `ConvergenceTracker`, completion-review routing reconciliation, terminal corridor selection and reserve calculation, effective convergence policy, preflight/step loop policy and boundary-aware nested-process detection, monotonic budgets, saturating cost accounting, recovery lineage, evidence projection, structural JSON diff, regression verdicts, notifications, session overview, and workflow stats.

**Binding Override (`IMPL-04A-DES-03`)**: `formal/NokoSpec/Core/LoopConvergence.lean` (`recordGateVisit`) and `design-docs/specs/design-workflow-runner.md` §6 **explicitly supersede** the two conflicting sentences in `impl-plans/active/p4-loop-convergence.md:44`:
1. `Skipped` visits leave `blocking_visit_count`, `repeated_rounds`, and `last_rejected_fingerprints` unchanged and emit no violation (do NOT count `Skipped` toward the blocking visit cap).
2. `Rejected` and `NeedsWork` visits fire `ConvergenceViolation::GateVisitsExceeded` at **equality** (`blocking_visit_count >= max_gate_visits`, NOT strictly `>`), taking precedence over `RepeatedFindingsStall`, at most once per gate.

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p4a-01-workspace-scaffolds-sqlitex`). This worker edits ONLY `crates/core/noko-loop/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/core/noko-loop/src`, `crates/core/noko-loop/tests`, `impl-plans/active/p4a-06-noko-loop.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or any other crate.
- Do NOT redefine `noko_workflow::loop_model`, `noko_workflow::loop_evidence`, or `noko_workflow::review_finding` leaf types; import and re-export them.
- Do NOT perform any I/O, SQLite access, process spawning, or `std::env` calls.
- Do NOT follow the superseded `Skipped`-counting or exceed-only `>` wording from `impl-plans/active/p4-loop-convergence.md:44` (`IMPL-04A-DES-03`).
- Do NOT use `unsafe` or `"gateway"` in diagnostics.
- Keep every `.rs` file (including tests) strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Re-exported leaf types: `crates/core/noko-workflow/src/{loop_model.rs,loop_evidence.rs,review_finding.rs}`.
- Session snapshots: `crates/core/noko-session/src/model.rs`.
- Formal specifications: `formal/NokoSpec/Core/LoopPolicy.lean:1-228`, `formal/NokoSpec/Core/LoopConvergence.lean:1-86`, `formal/NokoSpec/Core/WorkflowGraph.lean:56-189`.
- Umbrella contract: `impl-plans/active/p4-loop-convergence.md` (subject to the explicit `IMPL-04A-DES-03` override above).

---

## 3. Deliverables and Contracts

Split modules cleanly under `crates/core/noko-loop/src/` (every file `< 1000` lines):

### 3.1 Gate Parsing & Fingerprinting (`gate.rs`, `fingerprint.rs`)

- Re-export `noko_workflow::loop_model::{Metadata, StepMetadata, Policies, Convergence, Budget, Concurrency, Notifications, SelfEvolution, Gate, AcceptWhen, EvidenceRequirement}`, `noko_workflow::loop_evidence::{GateDecision, GateResult, RecoveryLineage, EvidenceManifest}`, and `noko_workflow::review_finding::ReviewFinding`.
- `parse_gate(output: &serde_json::Value, state: StepOutcome, policy: &AcceptWhen) -> GateResult`:
  - Missing or unknown decision defaults to `GateDecision::NeedsWork`; advisory-failed or skipped step yields `GateDecision::Skipped`.
  - `AcceptWhen` violations synthesize blocking findings with IDs `gate-policy-decision`, `gate-policy-max-high-findings`, `gate-policy-max-medium-findings`.
- `fingerprint(finding: &ReviewFinding) -> String`:
  - `format!("id:{}", finding.id)` unless `finding.id` is empty or starts with `"gate-policy-"`; otherwise `format!("message:{}\0{}", finding.file_path, collapse_whitespace(&finding.message))` so synthetic policy findings remain distinct.

### 3.2 Convergence Tracker & Routing Reconciliation (`convergence.rs`, `routing.rs`)

- `ConvergenceTracker`, `ConvergenceViolationKind::{GateVisitsExceeded, RepeatedFindingsStall}`, `ConvergenceViolation { kind, gate_id, fingerprints }`.
- `ConvergenceTracker::observe(&mut self, gate_id: &str, result: &GateResult, policy: &Convergence) -> Option<ConvergenceViolation>` (1:1 with `LoopConvergence.lean:20-34`, `IMPL-04A-DES-03`):
  - Track per-gate `total_visits`, `blocking_visit_count`, `repeated_rounds`, `last_rejected_fingerprints: Option<BTreeSet<String>>`, and `triggered: bool`.
  - `Accepted`: does NOT increment `blocking_visit_count`, resets `repeated_rounds = 0` and `last_rejected_fingerprints = None`, returns `None`.
  - `Skipped`: leaves `blocking_visit_count`, `repeated_rounds`, and `last_rejected_fingerprints` unchanged, returns `None`.
  - `Rejected` | `NeedsWork`: increments `blocking_visit_count += 1`; compares finding fingerprint set by set equality (`BTreeSet` — order-insensitive) setting `repeated_rounds = prev + 1` on repeat else `1`; fires `GateVisitsExceeded` when `blocking_visit_count >= policy.max_gate_visits` (precedence), else `RepeatedFindingsStall` when `repeated_rounds >= policy.max_repeated_finding_rounds`. Each gate triggers at most once; diagnostics include at most `8` sorted fingerprints.
- `reconcile_review_routing(output: &serde_json::Value, flags: &RoutingFlags) -> RoutingReconciliation`:
  - Reconciles `goalAchieved` and `needs_work`/`needs_replan`/`accepted` with routing flags; whenever `needs_work` or `needs_replan` is active, forces `flags.always = false` (`LoopConvergence.lean:63-72`), recording one diagnostic per correction and leaving already-consistent flags untouched.

### 3.3 Terminal Corridor, Loop Policy, and Budgets (`corridor.rs`, `policy.rs`, `budget.rs`)

- `corridor.rs` (matching `WorkflowGraph.lean:56-189` and `LoopConvergence.lean:74-85`):
  - `TerminalCorridor { entry_step_id, steps }`, `select_terminal_corridor(graph, from, selected) -> Option<TerminalCorridor>`: unique common linear chain of unconditional local steps (label absent, `"always"`, or `"true"`) ending at a transition-less sink; excludes gates, cycles, branching ambiguities, and reachable cross-workflow/resume/fanout dispatch boundaries while respecting `selected` overrides.
  - `acyclic_remaining_step_bound(graph, from) -> Option<usize>`: longest remaining local path length when no reachable cycle exists (`None` on cycle).
  - `has_reachable_dispatch_boundary(graph, from, selected) -> bool`.
  - `terminal_reserve(corridor_len: usize) -> usize`: `3.max(corridor_len)`; `should_redirect_to_reserve(remaining_budget, corridor_len) -> bool`: `remaining_budget <= terminal_reserve(corridor_len)`.
- `policy.rs` (matching `LoopPolicy.lean:5-60, 109-227`):
  - `EffectiveConvergencePolicy::{Authored(Convergence), Default(Convergence), Disabled, Inactive}`, `effective_convergence_policy(metadata, context)`: inactive if no review gate; default `(4, 2)` when `enabled == None`; authored when `Some(true)`; disabled when `Some(false)`.
  - `evaluate_preflight(policy, request) -> Vec<PolicyViolation>`, `evaluate_step(policy, step) -> Vec<PolicyViolation>`: component-wise write-root allowlist checks (rejecting sibling prefixes like `/repo-evil` for `/repo` and `..` traversal), allowed backends, network, redaction.
  - `contains_nested_process(command: &str, name: &str) -> bool`: exact boundary-aware case-insensitive literal token scan matching `LoopPolicy.lean` delimiters (whitespace, `;`, `&`, `|`, `(`, `)`); treats `name` strictly as a literal (never regex syntax) and rejects embedded substrings (`my_noko_tool`, `xNOKOy`).
- `budget.rs` (matching `LoopPolicy.lean:61-107`):
  - `evaluate_budget(budget, usage, state) -> Option<BudgetViolation>`: entry attempt budget and step-boundary token/wall budgets (`>` threshold, absent usage never trips); `Fail`/`Warn` classification; monotonic single-trigger `BudgetState` (`emitted` never resets to `false` and fires at most once).

### 3.4 Supporting Pure Engines (`cost.rs`, `evidence.rs`, `diff.rs`, `regression.rs`, `notify.rs`, `stats.rs`)

- `CostAccumulator { pub tokens: i64, pub cost: i64 }` with saturating `add` (`saturating_add` at `i64::MAX`/`i64::MIN`).
- `project_evidence(snapshot, requirements) -> EvidenceManifest` (deterministic ordering, preserving `RecoveryLineage`).
- `structural_diff(before, after) -> Vec<JsonChange>` (deterministic sorted-key recursive structural JSON diff).
- `RegressionVerdict::{Improved, Unchanged, Regressed}` + `regression_verdict(before, after)`.
- `build_notification(outcome, config) -> Notification`, `session_overview(snapshot) -> SessionOverview`, `workflow_stats(snapshots) -> WorkflowStats`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT count `Skipped` as a blocking visit and do NOT use strict `>` for `max_gate_visits` (`IMPL-04A-DES-03`).
  - Do NOT check write-root allowlists with `str::starts_with` (use `Path::components` so `/tmp/work2` is never matched by `/tmp/work`).
  - Do NOT compile `name` as a regex in `contains_nested_process` (names like `c++` or `foo.bar` must match literally).
  - Do NOT mutate the workflow graph during corridor/bound queries.
- **Test cases (input -> expected)**:
  - **Mandatory `IMPL-04A-DES-03` traces**:
    - `max_gate_visits = 2`, `max_repeated_finding_rounds = 5`, trace `[Skipped, Rejected, NeedsWork]` -> blocking counts `0, 1, 2`, outputs `[None, None, Some(GateVisitsExceeded)]` (first emitting on `NeedsWork`).
    - `max_gate_visits = 2`, `max_repeated_finding_rounds = 5`, trace `[Rejected, NeedsWork]` (no skip) -> blocking counts `1, 2`, outputs `[None, Some(GateVisitsExceeded)]`.
    - `max_gate_visits = 2`, `max_repeated_finding_rounds = 2`, identical fingerprints on 2nd blocking visit -> `GateVisitsExceeded` takes precedence over `RepeatedFindingsStall`, and a 3rd blocking visit returns `None` (triggers at most once per gate).
  - Gates & fingerprints: all 4 decisions, unknown/missing -> `NeedsWork`, advisory failure -> `Skipped`, each `AcceptWhen` limit synthesizes distinct `gate-policy-*` message fingerprints, whitespace collapse stability.
  - Convergence: `Accepted` preserves `blocking_visit_count` and resets `repeated_rounds = 0`; equal fingerprint sets in different orders increment `repeated_rounds`; changed sets reset `repeated_rounds = 1`; independent gate IDs; diagnostic list sorted & capped at `8`.
  - Routing: `goalAchieved` + conflicting `when` flags; `needs_work`/`needs_replan` suppress `always: true` with 1 diagnostic per correction; consistent flags unchanged.
  - Corridor & reserve: linear sink, branching common chain, ambiguous chains -> `None`, conditional edges, local cycle -> `None` bound, dispatch boundary exclusion, gate exclusion, `selected` override, `terminal_reserve` = `max(3, len)` for `len` in `0..=5`.
  - Policy & budget: `contains_nested_process` matches `"noko"`, `"echo;NOKO --help"`, `"(noko)"`, `"a|noko&b"` and rejects `"my_noko_tool"`, `"xNOKOy"`, handles literal regex metacharacters (`a+b`, `foo.bar`); component-wise write-root check rejects `/root2` and `..`; `effective_convergence_policy` all 4 variants; budget threshold below/at/above, absent usage never trips, monotonic once-only emit.
  - Supporting: `i64::MAX` saturation, deterministic evidence ordering, nested structural JSON diff, all 3 regression verdicts, notifications, overview, aggregate stats.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-loop --lib --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-loop -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-loop --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-loop --locked`
- `CARGO_TERM_QUIET=true cargo tree -p noko-loop -e normal` -> confirms zero SQLite/`noko-memory`/`noko-store-sqlite` dependencies.

### Completion Criteria

- [ ] All pure `noko-loop` modules implemented with zero I/O or SQLite dependencies
- [ ] `ConvergenceTracker` matches `LoopConvergence.lean` (`recordGateVisit`) and passes both `IMPL-04A-DES-03` traces (`[Skipped, Rejected, NeedsWork]` and `[Rejected, NeedsWork]`)
- [ ] Policy, boundary matcher, corridor/reserve, and budget behavior match `LoopPolicy.lean`, `LoopConvergence.lean`, and `WorkflowGraph.lean`
- [ ] Every `.rs` file is strictly `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env`, zero `"gateway"` in diagnostics
- [ ] All scoped verification commands pass with exit code `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-workflow-runner.md` (§6), `p4-loop-convergence.md`, `LoopPolicy.lean`, `LoopConvergence.lean`, and `IMPL-04A-DES-03`.
- Pending Wave 4 execution in parallel with `p4a-05-noko-store-sqlite` after `p4a-02-noko-workflow` and `p4a-04-noko-session`.
