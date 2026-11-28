# IMPL-04A Wave 2: noko-workflow Implementation Plan

**Plan ID**: `p4a-02-noko-workflow`
**Status**: Ready
**Parent Umbrella**: `impl-plans/active/p4-workflow-model-validate.md`
**Depends On**: `p4a-01-workspace-scaffolds-sqlitex`
**Design Reference**: `design-docs/specs/design-workflow-runner.md` (§§2–3, §2 Rule 5); `design-docs/specs/design-node-stall-recovery.md` (§§2–3); `design-docs/specs/decisions.md` (`D12`, `D14`, `D16`, `D18`, `D19`, `D20`, `D21`); `formal/NokoSpec/Core/WorkflowGraph.lean`; `formal/NokoSpec/Core/WorkflowValidate.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/core/noko-workflow`, the cycle-free foundation for authored workflows (JSON, TOML, and fail-closed YAML 1.2 Core Schema subset), materialization, three-boundary validation (raw, typed, semantic + trusted plugin action binding), `D18` `StallRecoveryPolicy` inheritance and validation, `extends` inheritance, requirements, retry policies, branch expressions, input filters, fanout dependency waves, dynamic policy/instances, and `noko-cron`/`noko-routine` wrappers.

`Cargo.toml` and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p4a-01-workspace-scaffolds-sqlitex`). This worker edits ONLY `crates/core/noko-workflow/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/core/noko-workflow/src`, `crates/core/noko-workflow/tests`, `impl-plans/active/p4a-02-noko-workflow.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or any other crate.
- Do NOT use `unsafe`, `std::env`, SQLite, or the word `"gateway"` in user-facing diagnostics.
- Do NOT duplicate cron or overlap algorithms; wrap `noko_cron` and `noko_routine::overlap`.
- Do NOT perform filesystem or registry discovery for plugins inside `noko-workflow`; consume only the caller-supplied `ValidationContext`.
- Keep every `.rs` file (including test files) strictly `< 1000` lines.

---

## 2. Repository Patterns to Follow

- Validated newtypes & camelCase serde: `crates/foundation/noko-routine/src/{overlap.rs,record.rs}`.
- Typed `thiserror` errors & submodule re-exports: `crates/foundation/noko-cron/src/lib.rs`, `crates/foundation/noko-jsengine/src/lib.rs`.
- Formal contracts: `formal/NokoSpec/Core/WorkflowGraph.lean`, `formal/NokoSpec/Core/WorkflowValidate.lean`.
- Umbrella API contract: `impl-plans/active/p4-workflow-model-validate.md`.

---

## 3. Deliverables and Contracts

All files under `crates/core/noko-workflow/src/` (split submodules so every file stays strictly `< 1000` lines):

### 3.1 Cycle-Free Leaf Types (Consumed by `noko-session` and `noko-loop`)

- `placement.rs`: `Placement`, `PlacementTarget`, remote/local placement helpers.
- `loop_model.rs`: `Metadata`, `StepMetadata`, `StepRole`, `Policies` (`Mutation`, `Process`, `Network`, `Redaction`), `Convergence` (`enabled: Option<bool>`, `max_gate_visits`, `max_repeated_finding_rounds`, `on_stall`), `Budget` (`max_total_tokens`, `max_wall_clock_ms`, `max_session_attempts`, `on_exceeded`), `Concurrency` (`max_active`, `on_busy`), `Notifications`, `Gate`, `AcceptWhen`, `EvidenceRequirement`, `SelfEvolution`.
- `loop_evidence.rs`: `GateDecision` (`Accepted | Rejected | NeedsWork | Skipped`), `SeverityCounts`, `GateResult`, `RecoveryLineage`, `EvidenceManifest`.
- `handover.rs`: `HandoverDeclaration`, handover configuration contract.
- `review_finding.rs`: `ReviewFinding` (`id`, `severity`, `file_path`, `line`, `message`, `suggestion`, etc.) — canonical leaf type re-exported by `noko-session` and `noko-loop`.

### 3.2 Workflow Models and D18 Stall Policy (`model/{mod,ids,authored,definition,node,transition,policy}.rs`)

- Validated non-empty identifier newtypes rejecting empty/whitespace/invalid values at construction: `WorkflowId`, `NodeId`, `StepId`, `TransitionLabel`, `PluginId`.
- Built-in plugin ID normalization: accept legacy `vemna/<name>` and `riela/<name>` at deserialization, normalize to `noko/<name>`; serialize canonical `plugin` / `noko/<name>` only; accept `"addon"` and `"addonId"` ONLY as deserialization aliases; reject `kaiba/*` and standalone Apple (`noko-apple-*`) commands (`D16`/`D20`).
- `AuthoredWorkflow` (id, extends, defaults, nodes, node_registry, steps: `Option<Vec<StepRef>>`, transitions, memories, loop_metadata, trigger_defaults, admission) vs. immutable materialized `WorkflowDefinition` (when `steps` is `None`, synthesize 1:1 steps from `nodes`, copying node policies including `stall_recovery` and IDs).
- `NodeKind::{Agent(AgentNode), Command(CommandNode), Container(ContainerNode), Plugin(PluginNode), Projection(ProjectionNode), Sleep(SleepNode)}`.
- `TransitionTarget::{Local { to_step_id, condition, label }, CrossWorkflow { workflow_id, entry_step_id, resume_step_id, condition, label }, DynamicWorkflow { resume_step_id, policy, condition, label }, Fanout { fanout_decl, target_step_id, join_step_id, external_workflow_id, condition, label }}`.
- D18 `StallRecoveryPolicy`, `ResolvedStallPolicy`, `StallStrategy::{Nudge, Rerun}`, and `resolve_stall_recovery(defaults, node, step, request) -> ResolvedStallPolicy` with exact precedence `request > step > node > defaults > built-in` (`enabled: false`, `check_interval_seconds: 30`, `stall_threshold_seconds: 180`, `nudge_grace_seconds: 90`, `strategy: Nudge`, `nudge_prompt: "continue"`, `max_nudges: 2`, `max_handover_restarts: 2`, built-in template).
- Pure-Rust strict `{{ placeholder }}` handover template validator and renderer supporting the 8 fields (`original_prompt`, `step_id`, `node_id`, `consecutive_nudges`, `handover_restart_index`, `previous_execution_id`, `recent_events`, `workspace_summary`) and their `camelCase` aliases, rejecting unclosed braces and unknown placeholders.
- `WorkflowGraph` view exposing `steps`, `transitions`, `out_transitions`, `is_unconditional_label` (absent, `"always"`, `"true"`), and `next_unconditional_local` matching `WorkflowGraph.lean` (consumed by `noko-loop`).

### 3.3 Format Decoding and Three-Boundary Validation (`decode/{mod,toml,yaml}.rs`, `validate/{mod,raw,authored,semantic,plugin,schema}.rs`)

- **Decode layer**:
  - JSON (`validate_authored_bytes`): parse UTF-8 bytes into `serde_json::Value` and detect duplicate keys before lossy map construction or via raw scanner.
  - TOML (`decode_authored_toml` / `validate_authored_toml`): parse via `toml = "=0.8.2"`, fail closed on TOML datetime scalars before shared raw structural validation.
  - YAML 1.2 Core Schema subset (`decode_authored_yaml` / `validate_authored_yaml`): follow `design-workflow-runner.md` §3.2 verbatim — single-document UTF-8, `#` comments, space-indented block mappings/sequences (including `- id: step-a`), JSON-compatible flow `{...}`/`[...]`, single/double-quoted strings, plain scalars, `|`/`|-` literal block scalars; reject duplicate keys (including quoted vs. unquoted equivalents) BEFORE inserting into `serde_json::Map` with path + line diagnostic; strict YAML 1.2 scalar typing (`true`/`false` only, YAML 1.1 `yes`/`no`/`on`/`off`/`True` stay `String`, integer vs float preserved, `.inf`/`.nan` rejected); fail closed on `&anchor`, `*alias`, `<<`, `!tag`, multi-document `---`, complex/non-string keys, leading tabs, unclosed quotes/brackets, folded `>`.
- **Raw structural boundary (`validate_authored_bytes`, `validate_raw_value`)**: distinguish absent vs explicit `null`, strict integer vs float, strict bool, and unknown keys inside strict objects (`nodes`, `steps`, `sessionPolicy`, `nodeRef`, `inputFilters`, `memories`, `retry`, `triggerDefaults`, `stallRecovery`).
- **Typed boundary (`validate_authored_typed`, `validate_stall_policy_fields`)**: enforce field-local bounds even when `enabled == false` (`check_interval_seconds >= 5`, `stall_threshold_seconds >= 5`, `nudge_grace_seconds >= 1`, `nudge_prompt` non-blank after trim, valid non-empty handover template), fanout, overlap, and session policy constraints. Do NOT enforce cross-field `stall_threshold_seconds >= check_interval_seconds` at the raw/typed boundary (that runs post-materialization).
- **Materialized semantic & trusted plugin boundary (`DefaultValidator::validate`, `DefaultValidator::validate_with_payloads`, `validate_resolved_stall_policy`)**:
  - Types: `ValidationIssue { path, code, message }`, `PluginCatalog`, `ResolvedPluginAction`, `AuthorizedPluginTarget::{BuiltIn { canonical_id }, ManifestAction { package_id, action_name, version, integrity_digest }}`, `ValidationContext<'a>`, `ValidatedStep`, `ValidatedWorkflow`, `NodePayloads`.
  - Report every duplicate node/step ID occurrence; verify reference closure (`entry_step_id`, manager, local `to_step_id`, `resume_step_id`, `join_step_id`); reject `plugin.sandbox + plugin.container`, `projection + remote placement`, incompatible native structured output + session reuse; validate output schema (`jsonSchema`/`jsonSchemaFrom`, reserved `handover`, conditional-label schema), literal plugin template dependency stop set (`git-commit`, `git-push`, `git-publish-branch`), and mutually exclusive entry modes (`fresh`/`resume`/`rerun`).
  - Resolve `stallRecovery` per materialized step (including synthesized 1:1 steps) and enforce `resolved.stall_threshold_seconds >= resolved.check_interval_seconds` even when `enabled == false`; expose the same check for runner request preflight (`validate_request_stall_override`).
  - Trusted plugin binding: require an allowed built-in/official catalog entry (tier + D16/kaiba checks) OR exactly one (`matches.len() == 1`) enabled `ResolvedPluginAction` matching `action_name` or `<package_id>/<action_name>`, declared `version`, and `integrity_digest`; attach `AuthorizedPluginTarget` to `ValidatedStep`.

### 3.4 Resolution and Evaluation Engines

- `inherit.rs`: `resolve_extends` acyclic inheritance merging defaults, node registries, steps, and replacements with cycle/conflict diagnostics.
- `requirements.rs`: `unsupported_features(def: &WorkflowDefinition, supports_live_cross_workflow: bool) -> Vec<Requirement>`.
- `expr.rs`: pure lexer + recursive-descent parser/evaluator (`==`, `!=`, `<`, `<=`, `>`, `>=`, `&&`, `||`, `!`, `in`, null checks, routing flags & payload paths).
- `inputfilter.rs`: mention/channel filters + `JsEvaluator` trait (`fn evaluate(&self, expression: &str, input: &serde_json::Value) -> Result<bool, FilterError>`) + `BoaJsEvaluator` adapter over `noko_jsengine::BoaFilterEngine`.
- `retry.rs`: retry classification, deterministic jitter exponential backoff, `[rielaRetry ...]` suffix, template reference classification.
- `fanout.rs`: RFC 6901 JSON Pointer extraction (`items_from`, `context_from`), `select_wave(branches, completed) -> Result<Vec<BranchId>, FanoutError>` with cycle rejection, `ChangeEvidence` snapshots/reduction.
- `dynamic.rs`, `resolve.rs`, `instance.rs`: dynamic bounds/allowlists, temporary payload decode/materialization, overlays, instance patches (fail closed).
- `cron.rs`, `overlap.rs`, `diagnostics.rs`: thin wrappers/re-exports over `noko_cron` (`previous_occurrence`, `expression_every`, `MAXIMUM_CATCH_UP_SECONDS = 3600`) and `noko_routine::overlap` (`resolve_overlap`), plus deterministic failure diagnostics.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Do NOT reject `defaults.checkIntervalSeconds = 240` at the authored boundary if every materialized step overrides `stallThresholdSeconds = 300` -> valid; whereas inheriting default `180` yields `(240, 180)` -> invalid!
  - Do NOT let `serde_json::Map` silently overwrite duplicate YAML keys; detect duplicates in the YAML parser BEFORE inserting into the map.
  - Do NOT treat YAML 1.1 `yes`/`no`/`on`/`off`/`True` as booleans.
  - Do NOT serialize legacy `"addon"` or `"vemna/"`/`"riela/"` — serialize canonical `"plugin"` / `"noko/"` only.
  - Do NOT allow ambiguous (`matches.len() > 1`), disabled, version-mismatched, or digest-mismatched `ResolvedPluginAction` bindings.
- **Test cases (input -> expected)**:
  - Graph & materialization: omitted `steps` synthesizes 1:1 steps copying `stallRecovery`; duplicate node/step IDs report every occurrence; missing entry/manager/target/resume/join fails validation; all 4 `TransitionTarget` variants round-trip.
  - Raw/typed/format decode: absent vs `null`, `30.0` float rejected for integer field, wrong bool rejected, unknown strict key rejected, legacy `addon`/`vemna/`/`riela/` deserializes to canonical `plugin`/`noko/` and serializes canonical only.
  - YAML 1.2 equivalence & negatives: minimal JSON & YAML example in `design-workflow-runner.md` §3.2 decodes to equal `serde_json::Value` and equal `WorkflowDefinition`; duplicate `checkIntervalSeconds` (including quoted vs unquoted), `30.0`, `enabled: yes`, `&a`/`*a`/`<<`/`!tag`/multi-doc/tab-indent all fail closed.
  - TOML decode: valid TOML workflow matches JSON; TOML datetime scalar rejected fail closed.
  - D18 stall inheritance pinned matrix: `(5, 10)` valid, `(60, 45)` invalid, `(240, 300)` valid, inherited `(240, 180)` invalid; invalid default overridden by every step -> valid; synthesized step inherits node policy; run-request override validation rejects bad `(interval, threshold)` even when `enabled == false`; malformed handover template fails even when disabled.
  - Trusted plugin binding: built-in allowed and bound; unique enabled manifest action with matching version & digest accepted and `AuthorizedPluginTarget::ManifestAction` attached; missing, disabled, duplicate, version mismatch, digest mismatch, `kaiba/*`, `noko-apple-*` all rejected.
  - Semantic exclusions: sandbox+container rejected, remote projection rejected, structured-output+reuse rejected, reserved `handover` rejected, literal stop-set (`git-commit`/`git-push`/`git-publish-branch`), entry-mode exclusivity.
  - Engines: `resolve_extends` cycle rejection & deterministic merge; `expr` precedence/type errors; `inputfilter` + `BoaJsEvaluator` allow/skip/error; `fanout` escaped JSON pointers (`~0`, `~1`) and `select_wave` cycle rejection; `cron` F9 DST & 9-year lookback via `noko-cron`; `overlap` precedence via `noko-routine`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-workflow --lib --locked`
- `CARGO_TERM_QUIET=true cargo fmt -p noko-workflow -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-workflow --all-targets --locked -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-workflow --locked`
- `CARGO_TERM_QUIET=true cargo tree -p noko-workflow -e normal` -> confirms zero SQLite/`noko-memory`/`noko-session` dependencies.

### Completion Criteria

- [ ] All `noko-workflow` leaf types, models, decode (JSON/TOML/YAML 1.2), 3-boundary validation, trusted plugin binding, D18 stall policy, and evaluation engines implemented
- [ ] Every test case in Section 4 passes and aligns with `WorkflowGraph.lean` and `WorkflowValidate.lean`
- [ ] Every `.rs` file is strictly `< 1000` lines, `unsafe_code = "forbid"`, zero `std::env`, zero `"gateway"` in diagnostics
- [ ] All scoped verification commands pass with exit code `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (Step 4 Plan Creation)
- Plan authored against accepted `design-workflow-runner.md` §§2–3, `design-node-stall-recovery.md` §§2–3, `p4-workflow-model-validate.md`, and `WorkflowGraph.lean` / `WorkflowValidate.lean`.
- Pending Wave 2 execution after `p4a-01-workspace-scaffolds-sqlitex`.

### Session: 2026-11-29 (Step 6 Partial Implementation)
- Implemented partial models, D18 policy, decoding, validation, plugin binding, graph and evaluation helpers in `crates/core/noko-workflow/src/`. These are not yet complete implementations of the assigned contracts.
- Outstanding: complete typed leaf and node contracts, full three-boundary validation and trusted catalog integration, inheritance, requirements, retry, dynamic and instance engines, filters, change evidence, YAML profile and Section 4 test matrix. The preliminary validator fails closed on unsupported inputs.
- Scoped verification is recorded in the plan-local evidence directory; completion criteria remain unchecked pending implementation and final verification.

### Session: 2026-11-29 (Step 6 Continuation 1)
- Expanded semantic validation, inheritance, dynamic and fanout policies, retry, input filters, placement and handover contracts, and focused regression coverage.
- Still incomplete: typed node and payload contracts, registry and transition parity, strict nested and output-schema validation, catalog tiers, instance patches, change evidence, YAML edge cases, and Section 4 test matrix. Supported settings may still be rejected.
- Final continuation verification is recorded in the plan-local evidence directory; completion criteria remain unchecked.

### Session: 2026-11-29 (Step 6 Continuation 2)
- Expanded registry references, payload validation, admission, instance patches and dynamic limits, with focused tests.
- Remaining: full typed node and payload contracts, registry execution semantics, output schema and provider validation, YAML and change-evidence parity, and the complete Section 4 test matrix. Some supported settings remain rejected.
- Scoped verification is recorded in the plan-local evidence directory. Completion criteria remain unchecked.
