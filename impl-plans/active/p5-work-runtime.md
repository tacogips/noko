# P5 Work Runtime (`crates/core/noko-work`) Implementation Plan

**Plan ID**: `p5-work-runtime`
**Status**: Planning (Gated by Global D17 & D21 Prerequisite)
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md#1-crate-topology-dependency-dag-and-cross-cutting-invariants`, `#2-subsystem-1-work-runtime-cratescorenoko-work`, `#71-formalnokospecruntimeworkruntimelean`, `#8-phase-5-implementation-plan-partitioning-and-child-task-sizing`, `#9-upstream-defect-remediation-ledger-d21-and-intentional-divergences-d15-d19-d20`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Global D17/D21 Gate

This plan specifies the Rust-native **Work Runtime** crate (`crates/core/noko-work`), delivering 100% capability parity with `vemna/impl-plans/active/p5-{work-model,work-store,work-logic,work-handover}.md` and `riela/Sources/RielaWork/` using algebraic Rust state machines (`D19`), `noko`/`noko-*` naming (`D14`), D20 plugin producer alignment (`D20`), and upstream defect remediations (`D21-W6-01`..`D21-W6-04`), governed by `formal/NokoSpec/Runtime/WorkRuntime.lean`.

**Global D17 & D21 Production Start Gate**: Per `design-docs/specs/decisions.md` (`D17`, `D21`), **no Rust code or `Cargo.toml` edit in this plan executes during PLAN-WAVE-6**. Implementation begins only after the global cross-domain planning and Lean 4 specification gate (`formal/NokoSpec/Runtime/WorkRuntime.lean` compiled with zero `sorry`/warnings) and Phase 0-4 prerequisites (`noko-fsafe`, `noko-flock`, `noko-sqlitex`, `noko-procrun`, `noko-clock`, `noko-redact`, `noko-workflow`, `noko-session`, `noko-store`) land.

### Scope and Write Ownership (Phase 5 Execution)

- **Included**: `crates/core/noko-work/Cargo.toml` and `crates/core/noko-work/src/{lib.rs,error.rs,ids.rs,enums.rs,records.rs,handover_model.rs,codec.rs,workspace.rs,deliverables.rs,decide/*,evidence/*,placement/*,workstore/*,handover/*,dispatch.rs,guard_coordinator.rs}` plus unit/integration tests under `crates/core/noko-work/tests/`.
- **Excluded**: Layer 0 Foundation crates, Phase 4 `noko-store`/`noko-session`/`noko-retention` internals, Phase 5 `noko-registry`/`noko-pkgmanager`, Phase 6 `noko-graphql`/`noko-plugin`, and all legacy `kaiba`/`monja`/Apple integrations (`D1`-`D13`, `D16`).

### Existing Patterns to Imitate

- `impl-plans/active/p0-foundation-sqlite-process.md`: `noko-sqlitex` `OpenMode::{ReadWrite, ReadOnly, StrictReadOnly}`, `Querier` transaction trait, and argv-only `noko-procrun` injection.
- `impl-plans/active/p0-foundation-fs-flock.md`: `thiserror::Error` hierarchies, injected `Clock`, `unsafe_code = "forbid"`, zero ambient env/clock reads.
- `formal/NokoSpec/Runtime/WorkRuntime.lean`: executable relational state model over `NokoSpec.Common.Rel` (`reserveAttempt`, `authorizeLaunch`, `recoverPreLaunch`, `requestCancellation`, `fenceOrphan`, `sealHandover`, `applyDecision`, `grantTakeover`, `evaluateCompletion`).

### Non-Goals and Pitfalls to Avoid

- NEVER silently delete or recreate `runtime-message-log.sqlite` when `PRAGMA user_version` mismatches; fail closed with `WorkStoreError::IncompatibleSchemaGeneration { found, expected, path }` (`D21-W6-01`).
- NEVER open SQLite writable in read APIs (`current_completion_verdict`, `attempt_cancellation`, `latest_answer`, `load_*`, `list_*`, `preview`); open strictly read-only (`ReadOnly`/`StrictReadOnly`) without creating DB or WAL sidecars (`D21-W6-02`).
- NEVER call `SystemTime::now()`, `Utc::now()`, `std::env::var`, or shell commands (`sh -c`) inside `noko-work`; inject `Arc<dyn Clock>`, `IdGenerator`, `Redactor`, and `WorkspaceRuntime`.
- NEVER allow `evaluate_completion` to return `Satisfied` when any required gate has an open blocking finding (`D21-W6-04`).
- NEVER truncate excerpts or briefs before running `RedactionRules` (a secret straddling a 4 KiB boundary would survive truncation).
- NEVER exceed 1,000 lines in any Rust source file; keep `[lints] workspace = true` (`unsafe_code = "forbid"`).
- NEVER write or parse `kaiba/*` handover sinks, deliverables, or notes, and never emit `"gateway"` in user-facing text (`D12`).

---

## 2. Subtasks and Deliverable Specifications

### T1: Domain Model, Typed IDs, Algebraic Enums, and Canonical/Store Codecs
**Parallelizable**: Yes (zero internal crate dependencies)
**Files**: `crates/core/noko-work/Cargo.toml`, `crates/core/noko-work/src/{lib.rs,error.rs,ids.rs,enums.rs,records.rs,handover_model.rs,codec.rs}`

- **Typed Newtypes (`ids.rs`)**: `IntentId`, `TaskId`, `AttemptId`, `DecisionId`, `EvidenceId`, `HandoverId` — non-empty validated `String` wrappers serializing as bare JSON strings, generated via injected `IdGenerator` (`<prefix>-<lowercase-uuid>`) while accepting imported legacy `riela` ID strings on decode.
- **Lifecycle Enums (`enums.rs`)**: `WorkOrigin { Cli, Chat, Tracker, Schedule, Api }`, `IntentState { Open, Fulfilled, Abandoned }`, `TaskState { Draft, Ready, Scheduled, Waiting, Running, Verifying, NeedsDecision, Succeeded, Failed, Cancelled, Superseded }` (`is_terminal()` iff in `{Succeeded, Failed, Cancelled, Superseded}`), `AttemptState { Prepared, Running, Terminal, Reconciled }`, `LaunchPhase { Reserved, Authorized, NodeStarted, Fenced, Terminal }`, `ViolationAction { Fail, Warn, AskDirector }`, `RepositoryIsolation { Shared, Worktree }`.
- **Core Records & Tagged Algebraic Unions (`records.rs`, `handover_model.rs`)**:
  - `Intent`, `Task` (defaults: `Draft`, `version = 1`, `fence = 0`, `TaskTrigger::Manual`; `#[serde(rename = "guard")]`), `Attempt`, `Decision` (with `equal_ignoring_created_at(&self, other: &Self) -> bool`), 14-variant `DecisionKind` including typed `Answer { handover_id: HandoverId, question_id: String, answer: HandoverAnswer }` (`D21-W6-03`) and `Takeover { handover_id: HandoverId, placement: TakeoverPlacement }`, `Evidence` with `EvidenceProducer::Plugin { plugin }` (accepting legacy `"addon"` on read), `Finding` with `blocks_completion() -> bool`, `HandoverPacket` (`version = 1`, `"guardPolicy"` key, `canonical_digest()` hashes copy with `sinks = []` and `digest = ""`, `sealed()` sets `digest`).
  - Packet size constants: `ACCEPTED_OUTPUT = 32 KiB`, `RESPONSE_EXCERPT = 4 KiB`, `HISTORY = 2 MiB`, `VARIABLES = 256 KiB`, `BRIEF = 64 KiB`, `PACKET = 4 MiB`, `PROGRESS_NOTE = 8 KiB`, `ARTIFACT_FILES = 16`, `ARTIFACT_BYTES = 512 KiB`.
  - Default policies: `LeasePolicy { ttl_ms: 300_000, heartbeat_ms: 15_000 }`, `PublicationPolicy { branch_template: "noko/task/{taskId}/g{generation}", branch_allowlist: "noko/task/*", .. }`.
- **Codecs (`codec.rs`)**:
  - Store JSON: deterministic `BTreeMap` sorted keys, ISO-8601 UTC whole-second timestamps (`YYYY-MM-DDTHH:MM:SSZ`) in JSON and millisecond UTC (`YYYY-MM-DDTHH:MM:SS.SSSZ`) in SQLite columns; strict enum/required-field decode; tolerate unknown extra object keys; omit `None` optionals.
  - Canonical Digest JSON: UTF-8 byte-sorted compact JSON (no whitespace, minimal escaping, millisecond UTC timestamps, integer vs float distinction) for SHA-256 digests (`HandoverPacket`, `SinkRef`, `IsolationRef`, `OwnerLossEvidence`).

### T2: Workspace/Worktree Runtime Trait and Deliverable Collector
**Parallelizable**: Yes (depends on T1)
**Files**: `crates/core/noko-work/src/{workspace.rs,deliverables.rs}`

- **Repository Isolation & Trait (`workspace.rs`)**:
  - `ContextBinding::Repository { root: PathBuf, base_revision: Option<String>, isolation: RepositoryIsolation, write_scopes: Vec<String> }`, `IsolationRef { path: PathBuf, branch: Option<String>, base_revision: Option<String> }`, `CheckpointPolicy { None, StepBoundary, EveryMs(u64) }`, `PublicationState { Published, CheckpointFailed { reason: String }, Unpublished }`.
  - Async trait `WorkspaceRuntime: Send + Sync` (`ensure_branch`, `checkpoint`, `publish`, `materialize`, `dirty_paths`): enforces `branch_allowlist` before push; refuses `materialize` fail-closed on `PublicationState::CheckpointFailed`.
- **Deliverables (`deliverables.rs`)**:
  - `DeliverableCollector`: collects generic `output.deliverables` projections (`idFields`, `instanceField`, `store`) and local store deliverables for `noko/memory-*`, `noko/kv-*` (plus legacy `riela/memory-*`, `riela/kv-*`) in deterministic sorted order; excludes `kaiba/*`.

### T3: Pure Decision Logic, Evidence Projection, and Capability Placement
**Parallelizable**: Yes (depends on T1)
**Files**: `crates/core/noko-work/src/decide/{mod.rs,guard.rs,completion.rs,finding_merge.rs,applier.rs,deterministic.rs,agent_director.rs}`, `crates/core/noko-work/src/evidence/{mod.rs,projector.rs}`, `crates/core/noko-work/src/placement/{mod.rs,resolver.rs}`

- `evaluate_guards(policy, snapshot) -> Vec<GuardViolation>`: deterministic order — budget (`tokens`, `wall_clock`, `proposals` where `used >= limit`), gate visits (`visits > limit`, sorted by `gate_id`), repeated finding rounds (`rounds >= limit`, sorted by `gate_id`), inactivity (`idle_ms >= stall_timeout_ms`, suppressed for `official/*-sdk` or non-heartbeat backends).
- `evaluate_completion(contract, outcome, ledger) -> CompletionVerdict`: required gates, last-wins verification requirements, open blocking findings, gate acceptance judgement (`D21-W6-04`: open blocking finding on a required gate MUST yield `UnmetRequirement::GateNotAccepted`), and `requires_human_accept`.
- `merge_findings`: deduplicates by `FindingFingerprint` in first-seen order; highest severity wins (unknown severity -> fail-closed `High`); `Open` wins over resolved/dismissed; backfills `None` fields.
- `apply_decision(decision, task, attempt, completion) -> Result<DecisionApplication, ApplicationError>`: rejects terminal tasks, mismatched IDs, and `Answer`/`Takeover`; `Accept` requires `Satisfied` or `(Human && is_only_human_accept_required())`.
- `DeterministicDirector` (9-step ordered policy), `AgentDirectorValidator` (strict unknown-key rejection, `WaitReason::Human` only, `remaining_attempts > 0` for rerun/recover, `caused_by` scoped to `judged_attempt`), `EvidenceProjector` (deterministic `evidence-<attemptId>-<kind>-<index>` and `decision-<attemptId>-lineage`), and `PlacementResolver` (`Local` default cap `1` then sorted `Workers` default cap `0`, freshness `0 <= age < maximum_age`, canonical fail-closed error prefixes `host-traits-unavailable: `, `plugin-executable-unavailable: `, `backend-unavailable: `).

### T4: Unified SQLite Work Store (`workstore`)
**Parallelizable**: No (depends on T1, T3)
**Files**: `crates/core/noko-work/src/workstore/{mod.rs,schema.rs,crud.rs,reservation.rs,launch.rs,cancel.rs,lease.rs,decisions.rs,adopt.rs}`

- **Shared Runtime DB & Invariants**: 13 `work_*` tables in `<root>/runtime-message-log.sqlite` (`user_version = 13` managed by `noko-store`; `noko-work` never alters `user_version` and fails closed with `IncompatibleSchemaGeneration` on mismatch per `D21-W6-01`). Partial unique indexes enforce `one_live_per_task`, `one_unconsumed_task`, and one unconsumed handover request per attempt. Scalar `json_*` subqueries wrap with `json(COALESCE((SELECT ...), '[]'))`.
- **Read-Only Contract (`D21-W6-02`)**: All read APIs open `ReadOnly`/`StrictReadOnly` and return `None`/empty if DB or table is absent; zero WAL/DB creation on read; all timestamps from injected `Clock`.
- **Transactional Operations (shared `BEGIN IMMEDIATE` `Querier` with `noko-store::session`, foreign pins recorded strictly before `BEGIN IMMEDIATE`)**:
  - 14-step `reserve_attempt` (version CAS, no live attempt, eligible state, valid plan, handover context, director rules, satisfied deps, budget admission with deduplicated `<attemptId>\0<stepExecutionId>` tokens and saturating wall clock, pending reservation consumption, unique `session_id`, `Prepared` + `Reserved` + SHA-256 `launch_token_digest`, lease with `fence = task.fence + 1`, placement evidence, `created` session snapshot, takeover successor link).
  - Launch fencing: `authorize_launch_issuing_lease_credential` (single-use launch token -> `Authorized` + rotated one-time `lease_credential` via lease CAS, blocked by pending cancellation), `mark_node_started`, `recover_pre_launch` (`Reserved` only), `reconcile_attempt` (idempotent for lease-fenced, blocked by pending cancellation, verifies caller outcome equals `evidence::outcome`).
  - Cancellation protocol (`Cancel|Stop|Reject|Rerun|Recover|Handover`): blocks launch/start/recover/reconcile/reissue while unacknowledged; `persist_pre_launch_cancellation`, `persist_joined_cancellation` (`selected_host_stop_proven` when remote), `acknowledge_attempt_cancellation`.
  - Lease & orphan fencing: `heartbeat` (fence check), `claim_lease_for_report` (single-use credential), `fence_orphan` (`expires_at < now`, marks predecessor `Failed`/`LeaseLost` + `superseded_by_fence`, increments `fence` & `version`, writes `OwnerLossEvidence`).
  - Idempotent `apply_decision` (replays equal `DecisionId` ignoring `created_at`; rejects conflicting payload; enforces `LiveInactivityObservation` causality) and `adopt_session`.

### T5: Handover Store, Redaction, Brief/Packet Builder, Coordinator, Dispatcher, and Guard Coordinator
**Parallelizable**: No (depends on T2, T4)
**Files**: `crates/core/noko-work/src/workstore/handover.rs`, `crates/core/noko-work/src/handover/{mod.rs,redact.rs,brief.rs,builder.rs,coordinator.rs,sinks.rs}`, `crates/core/noko-work/src/{dispatch.rs,guard_coordinator.rs}`

- **Handover Store (`workstore/handover.rs`)**: `work_handovers` canonical JSONB + `digest` column (every read verifies `packet.digest == column_digest == packet.canonical_digest()`); `seal_handover_records` (atomic packet/decision/evidence/reconcile/lease-delete/`Waiting`/`fence = max(task.fence, lease.fence) + 1`); `record_answer` (`jsonschema` validation against `question.answer_schema`, typed `handover_id`+`question_id` per `D21-W6-03` with legacy read-only fallback, enqueues pending `Takeover`, moves task to `Scheduled`); `request_takeover` (blocks unanswered questions with `noko task answer <taskId> --question <id>` hint and blocks `CheckpointFailed` deliverables).
- **Redaction, Builder, Coordinator (`handover/*`)**: `RedactionRules` over `noko-redact` (secret keys `<redacted:KEY>` and longest-first values `>= 4` UTF-8 bytes `<redacted:ENV_NAME>` scrubbed **before** grapheme-safe truncation); `PacketBuilder` (strips `handover`/`nokoTask`/`rielaTask`, reads `_nokoHistoryContract`/`_rielaHistoryContract`, BFS `remainingSteps`, `RenderBrief`, 4 MiB cap); `HandoverCoordinator::seal` (publish deliverables -> build -> seal -> sequential `Sink` fan-out -> record `SinkRef`, cancellation stops remaining sinks without unsealing).
- **Dispatch & Guards (`dispatch.rs`, `guard_coordinator.rs`)**: `TaskDispatcher` (strictly read-only `preview`, `reserve`, `authorize`); `TaskGuardCoordinator` (`save_immutable_guard_evidence`, `Warn`/`Fail`/`AskDirector`, `pending-<decisionId>` reservation).

---

## 3. Required Test Cases (`input -> expected outcome`)

- **Schema generation mismatch (`D21-W6-01`)**: DB with `user_version = 99` -> returns `IncompatibleSchemaGeneration`, DB file bytes on disk untouched.
- **Strictly read-only reads (`D21-W6-02`)**: `preview`/`load_task`/`latest_answer` against nonexistent or read-only directory -> returns `None`/empty, creates zero `.sqlite`/`.wal`/`.shm` files; `FakeClock` controls every persisted timestamp.
- **Single live attempt & reservation CAS**: concurrent/duplicate `reserve_attempt` on task with live `Prepared`/`Running` attempt -> fails closed; `one_live_per_task` index enforces uniqueness.
- **Launch token & lease credential single-use replay**: reusing `launch_token` or `lease_credential` -> fails closed; `recover_pre_launch` after `Authorized` -> fails closed.
- **Pending cancellation fence**: unacknowledged cancellation on attempt -> `authorize_launch`, `mark_node_started`, `recover_pre_launch`, and `reconcile_attempt` all fail closed.
- **Orphan fencing & stale heartbeat**: `fence_orphan` on expired lease -> increments `task.fence`, marks predecessor `LeaseLost`, subsequent predecessor `heartbeat` returns `false`.
- **Idempotent decision replay**: re-applying `DecisionId` with identical payload (different `created_at`) -> returns stored `DecisionApplication` unchanged; conflicting payload -> fails closed.
- **Completion blocking finding (`D21-W6-04`)**: accepted required gate with open blocking finding -> `evaluate_completion` returns `Unmet([GateNotAccepted])`, never `Satisfied`.
- **Typed handover answer (`D21-W6-03`) & takeover guards**: `record_answer` links via typed `handover_id` (not reason substring) and validates JSON Schema; `request_takeover` on unanswered question or `CheckpointFailed` deliverable -> fails closed; second takeover on consumed handover -> fails closed.
- **Redaction before truncation**: secret token spanning bytes `4090..4110` of a 5 KiB excerpt -> `<redacted:...>` appears with zero secret characters surviving truncation.
- **Handover digest tamper**: corrupted `work_handovers` payload or mismatched `digest` column -> read fails closed.

---

## 4. Verification Commands and Completion Criteria

Executed only after the global D17 & D21 gate is satisfied:

1. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-work` -> exits `0` with all unit, SQLite transaction, fencing, handover, and redaction tests passing.
2. `CARGO_TERM_QUIET=true cargo clippy -p noko-work --all-targets -- -D warnings` -> exits `0` with zero warnings.
3. `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest` -> exits `0` (verifies zero upward/cyclic deps, zero `unsafe`, zero Phase 6 imports, and every `.rs` file `< 1000` lines).

### Completion Criteria

- [ ] T1-T5 implemented cleanly under `crates/core/noko-work` with every file `< 1000` lines and `unsafe_code = "forbid"`
- [ ] All D21-W6-01..D21-W6-04 remediations and `Runtime/WorkRuntime.lean` invariants verified by automated tests
- [ ] All verification commands exit `0`
- [ ] Progress Log updated

---

## 5. Progress Log

### Session: 2026-12-01 (Reserved launch recovery)
**Tasks Completed**: Implemented the focused `recover_pre_launch` transaction with authenticated placement, task version and fence, live lease, cancellation checks, and digest CAS. The attempt and lease lifecycle remain unchanged.
**Verification**: Focused offline locked Work recovery and launch-lease tests passed; complete log: `target/riela-recover-check/test.log` (exit 0, five tests).
**Notes**: Existing takeover and combined Start paths authorize within their transactions; the durable Reserved takeover test uses a persisted, deserializable fixture and reopens the database. Broader plan completion criteria remain open.

### Session: 2026-11-28 (PLAN-WAVE-6 Step 4 Plan Authoring)
**Tasks Completed**: Authored gated Phase 5 Rust implementation plan from accepted `design-docs/specs/design-work-pkg-registry.md`.
**Notes**: Gated by D17/D21; Rust implementation begins after Wave 6 Lean 4 specifications (`w6-lean-work-runtime`) and Phase 0-4 crates land.

## Related Plans

- **Governed By**: `impl-plans/completed/w6-lean-work-runtime.md` (`formal/NokoSpec/Runtime/WorkRuntime.lean`)
- **Depends On**: `p0-foundation-workspace.md`, `p0-foundation-sqlite-process.md`, `p0-foundation-fs-flock.md`, Phase 4 `noko-store`/`noko-session`/`noko-workflow`
