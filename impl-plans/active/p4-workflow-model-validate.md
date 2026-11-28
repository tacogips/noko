# Phase 4 Workflow Model and Validation Implementation Plan

**Status**: Ready  
**Design Reference**: [workflow runner §§2–3, 12–13](../../design-docs/specs/design-workflow-runner.md), [stall recovery §§2–3](../../design-docs/specs/design-node-stall-recovery.md), [decisions D12, D16–D21](../../design-docs/specs/decisions.md)  
**Created / Last Updated**: 2026-11-28

## Scope and dependencies

Implement `noko-workflow` as the cycle-free foundation for authored workflows, materialization, validation and deterministic evaluation. Keep SQLite, runner and session implementation out of this crate; `noko-session` consumes its leaf types, with concrete storage in `noko-store-sqlite` (D19). No production code is implemented by this plan. The runner owns request preflight and dispatch, and the stall plan owns watchdog execution. Trace graph and validation invariants to `formal/NokoSpec/Core/WorkflowGraph.lean` and `formal/NokoSpec/Core/WorkflowValidate.lean`.

## Modules and contracts

Paths below are relative to `crates/noko-workflow/src/`. Split each group into files below 1,000 lines; the groups are work units, not a mandate for a monolithic file. All definitions below are public API sketches; supporting data types and errors must be defined at their owning boundary.

### TASK-001: Leaf types and models

**Parallelizable**: Yes; model foundations precede other tasks. **Status**: Not started.

- `placement.rs`, `loop_model.rs`, `loop_evidence.rs`, `handover.rs`, `review_finding.rs`: own placement, authored loop metadata and step roles, evidence requirements and records, handover declaration/contract, and review findings/fingerprints. No dependency on session, loop, runner, SQLite or bot crates. Preserve policies, convergence, budgets, concurrency, notifications, gates and self-evolution metadata from design §6.
- `model/{ids,authored,definition,node,transition,policy}.rs`: validated nonempty identifier newtypes `WorkflowId`, `NodeId`, `StepId`, `TransitionLabel`, `PluginId`; reject invalid IDs at construction. Authored defaults, nodes, optional steps, transitions, extends, loop metadata, trigger defaults and admission are distinct from immutable materialized definition. When steps are absent synthesize one step per node, copying node policy and IDs.

```rust
pub struct AuthoredWorkflow { pub id: WorkflowId, pub extends: Option<WorkflowId>, pub defaults: WorkflowDefaults, pub nodes: Vec<NodeRef>, pub steps: Option<Vec<StepRef>>, pub transitions: Vec<Transition>, pub loop_metadata: Option<LoopMetadata>, pub trigger_defaults: TriggerDefaults, pub admission: Option<Admission> }
pub struct WorkflowDefinition { /* private immutable validated graph and policies */ }
pub enum NodeKind { Agent(AgentNode), Command(CommandNode), Container(ContainerNode), Plugin(PluginNode), Projection(ProjectionNode), Sleep(SleepNode) }
pub enum TransitionTarget {
    Local { to_step_id: StepId, condition: Option<Expression>, label: Option<TransitionLabel> },
    CrossWorkflow { workflow_id: WorkflowId, entry_step_id: Option<StepId>, resume_step_id: Option<StepId>, condition: Option<Expression>, label: Option<TransitionLabel> },
    DynamicWorkflow { resume_step_id: Option<StepId>, policy: DynamicPolicy, condition: Option<Expression>, label: Option<TransitionLabel> },
    Fanout { fanout_decl: FanoutDeclaration, target_step_id: StepId, join_step_id: StepId, external_workflow_id: Option<WorkflowId>, condition: Option<Expression>, label: Option<TransitionLabel> },
}
pub struct StallRecoveryPolicy { pub enabled: Option<bool>, pub check_interval_seconds: Option<u64>, pub stall_threshold_seconds: Option<u64>, pub nudge_grace_seconds: Option<u64>, pub strategy: Option<StallStrategy>, pub nudge_prompt: Option<String>, pub max_nudges: Option<u32>, pub max_handover_restarts: Option<u32>, pub handover_prompt_template: Option<String> }
pub struct ResolvedStallPolicy { pub enabled: bool, pub check_interval_seconds: u64, pub stall_threshold_seconds: u64, pub nudge_grace_seconds: u64, pub strategy: StallStrategy, pub nudge_prompt: String, pub max_nudges: u32, pub max_handover_restarts: u32, pub handover_prompt_template: String }
pub enum StallStrategy { Nudge, Rerun }
pub fn resolve_stall_recovery(defaults: Option<&StallRecoveryPolicy>, node: Option<&StallRecoveryPolicy>, step: Option<&StallRecoveryPolicy>, request: Option<&StallRecoveryPolicy>) -> ResolvedStallPolicy;
```

Use `serde` camelCase and omit `None`; accept `addon` and `addonId` only when deserializing, normalize legacy `vemna/` and `riela/` to `noko/` at that boundary. Serialize canonical `plugin` only. Reject `kaiba/*` and standalone Apple commands (D16); `PluginContainerPolicy`, sandbox, locks, backend, diagnostics, memory, filters, placement, handover, retry and loop metadata remain typed node contracts. Resolve each policy field request > step > node > defaults > built-in: disabled, 30s interval, 180s threshold, 90s grace, nudge, `continue`, 2 nudges, 2 shared restarts, built-in template.

### TASK-002: Validation and trusted plugin binding

**Depends on**: TASK-001. **Status**: Not started.

`validate/{raw,authored,semantic,plugin,schema}.rs` exposes the following boundaries. Diagnostics carry stable path, code and message; do not use legacy terminology in user-facing prose.

```rust
pub fn validate_authored_bytes(bytes: &[u8]) -> Result<AuthoredWorkflow, Vec<ValidationIssue>>;
pub fn validate_authored_typed(workflow: &AuthoredWorkflow) -> Result<(), Vec<ValidationIssue>>;
pub struct ResolvedPluginAction { pub canonical_id: PluginId, pub package_id: String, pub action_name: String, pub version: String, pub integrity_digest: String, pub manifest_root: PathBuf, pub entrypoint: PathBuf, pub enabled: bool }
pub enum AuthorizedPluginTarget { BuiltIn { canonical_id: PluginId }, ManifestAction { package_id: String, action_name: String, version: String, integrity_digest: String } }
pub struct ValidationContext<'a> { pub catalog: &'a PluginCatalog, pub actions: &'a [ResolvedPluginAction] }
pub struct ValidatedStep { pub step: StepRef, pub plugin_target: Option<AuthorizedPluginTarget> }
pub struct ValidatedWorkflow { pub definition: WorkflowDefinition, pub steps: Vec<ValidatedStep> }
pub struct DefaultValidator;
impl DefaultValidator {
    pub fn validate(&self, definition: WorkflowDefinition, context: &ValidationContext<'_>) -> Result<ValidatedWorkflow, Vec<ValidationIssue>>;
    pub fn validate_with_payloads(&self, definition: WorkflowDefinition, payloads: &NodePayloads, context: &ValidationContext<'_>) -> Result<ValidatedWorkflow, Vec<ValidationIssue>>;
}
```

- Raw `serde_json::Value` inspection distinguishes absent and explicit null, integers and floats, strict booleans and unknown keys in nodes, steps, sessionPolicy, nodeRef, inputFilters, memories, retry, triggerDefaults and stallRecovery. Validate before lossy deserialization.
- Typed validation enforces interval and threshold >= 5, grace >= 1, nonnegative nudge/restart caps, strategy `nudge|rerun`, nonblank trimmed prompt, valid nonempty Rust-native handover template, fanout, overlap and session policy constraints, including disabled policies. Cross-field comparison belongs only after materialization.
- Semantic validation reports every duplicate node/step occurrence and validates entry, manager, local target, resume and join reference closure. Reject sandbox plus container, projection plus remote placement, and incompatible native structured output plus session reuse. Validate output schema `jsonSchema`/`jsonSchemaFrom`, reserved `handover`, conditional-label schema and fresh/resume/rerun exclusivity. Walk literal plugin template dependencies stopping at `git-commit`, `git-push`, `git-publish-branch`.
- Resolve stall policy per materialized step, including synthesized steps; threshold >= interval even when disabled. A bad default pair is allowed if every step overrides it into validity. Expose the same field and resolved check to runner request preflight, which must reject before store mutation.
- The host supplies a trusted catalog and pre-resolved manifest actions; no node-side discovery or Swift bundle ABI. Require an allowed built-in/official entry with tier checks, or exactly one enabled action matching action name or package/action, declared version and integrity commitments. Reject missing, disabled, ambiguous, mismatched version or digest, forbidden namespace and Apple action before dispatch. Bind `AuthorizedPluginTarget` to each validated step; runner must consume this exact identity without name-only re-resolution. Preserve the uniqueness/integrity intent of read-only `riela/Sources/RielaCLI/WorkflowInstalledAddonRequirements.swift`.

### TASK-003: Resolution and evaluation

**Depends on**: TASK-001; semantic preflight consumes these results. **Status**: Not started.

- `inherit.rs`: `resolve_extends` traverses acyclic parents, merging defaults, registries, steps and replacements deterministically with conflict/cycle diagnostics.
- `requirements.rs`: `unsupported_features(def, supports_live_cross_workflow)` derives required backends, environment and capabilities.
- `expr.rs`, `inputfilter.rs`: tokenize and recursively parse/evaluate comparisons, membership, null, boolean operators and payload/routing flags; deterministic mention/channel filtering and injected `JsEvaluator` return allow or skip with structured issue logging.
- `retry.rs`: retry classification, exponential backoff with injected deterministic jitter, `[rielaRetry ...]` suffix and template reference classification.
- `fanout.rs`: RFC 6901 pointer extraction for `items_from`/`context_from`, dependency-ready `select_wave`, `ChangeEvidence` snapshots and reduction; reject invalid pointers and cyclic dependencies.
- `dynamic.rs`, `resolve.rs`, `instance.rs`: dynamic bounds/allowlists, temporary payload decode and materialization, overlays and instance patches; fail closed on invalid inputs.
- `cron.rs`, `overlap.rs`, `diagnostics.rs`: six-field cron, `PreviousOccurrence` with DST and up to nine-year lookback, `MaximumCatchUpSeconds = 3600`, `ExpressionEvery`, deterministic failure diagnostics; overlap precedence binding > workflow > default with Skip, CancelRunning, Queue(max_queued), Concurrent(max_concurrent).

```rust
pub trait JsEvaluator: Send + Sync { fn evaluate(&self, expression: &str, input: &serde_json::Value) -> Result<bool, FilterError>; }
pub fn select_wave(branches: &[Branch], completed: &BTreeSet<BranchId>) -> Result<Vec<BranchId>, FanoutError>;
pub fn previous_occurrence(expr: &CronExpression, before: DateTime<Utc>, zone: Tz) -> Result<Option<DateTime<Utc>>, CronError>;
pub fn unsupported_features(def: &WorkflowDefinition, supports_live_cross_workflow: bool) -> Vec<Requirement>;
```

## Test matrix and completion criteria

| Area | Required cases |
|---|---|
| Graph | duplicate IDs and each unresolved entry/manager/target/resume/join; omitted steps synthesize one per node; all transition variants and cycle-free crate tree |
| Raw / typed | absent vs null, float vs integer, wrong bool, unknown strict key, every stall field floor and malformed template even when disabled; canonical serialization and legacy alias decoding |
| Inheritance | (interval, threshold) `(5,10)` valid, `(60,45)` invalid, `(240,300)` valid, inherited `(240,180)` invalid; override-invalid-default-to-valid, synthesized step, run override rejected before writes |
| Plugin | built-in and unique enabled action accepted and target retained; missing, disabled, duplicate, version/digest mismatch, forbidden namespace and Apple denied before dispatch; no registry access |
| Semantic | policy exclusions, structured-output reuse, reserved handover, conditional labels, literal dependency stop set and entry-mode exclusivity |
| Engines | expression precedence/errors, filters and JS failure, deterministic jitter, escaped JSON pointers, dependency waves/cycles, dynamic allowlist, DST and nine-year cron bound, overlap precedence and diagnostics |

- [ ] Implement all modules and contracts with deterministic diagnostics and no forbidden crate dependency.
- [ ] Execute unit and integration cases above and compare graph/validation behavior to the Lean models.
- [ ] Verify crate tests, formatting, lint and runner dependency isolation after workspace wiring.

## Verification commands (Phase 4 implementation)

```sh
CARGO_TERM_QUIET=true cargo test -p noko-workflow
CARGO_TERM_QUIET=true cargo clippy -p noko-workflow --all-targets -- -D warnings
CARGO_TERM_QUIET=true cargo fmt --all -- --check
CARGO_TERM_QUIET=true cargo tree -p noko-runner -e normal
```

Inspect the last command for absence of SQLite, `noko-memory` and bot dependencies from the runner normal dependency tree. Commands require Phase 4 workspace wiring; they are not executable as part of this planning-only wave.

## Progress Log

### 2026-11-28
Plan authored; Rust implementation and its verification remain Phase 4 work.
