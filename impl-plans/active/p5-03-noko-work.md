# IMPL-05 Wave 2: Work Runtime Crate (`crates/core/noko-work`)

**Plan ID**: `p5-03-noko-work`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p5-work-runtime.md`
**Depends On**: `p5-01-workspace-scaffolds-archtest`
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md` (§§1.2–1.3, 2.1–2.5, 7.1, 9.1 `D21-W6-01`..`D21-W6-04`, 10.1 `IMPL-05-DR-03`, `IMPL-05-DR-04`); `formal/NokoSpec/Runtime/WorkRuntime.lean`

---

## 1. Intent, Context, and Ownership

Implement the complete Rust-native **Work Runtime** crate (`crates/core/noko-work`) fulfilling `p5-work-runtime.md` T1–T5, `formal/NokoSpec/Runtime/WorkRuntime.lean`, and design rulings `IMPL-05-DR-03` (offline Draft 2020-12 object-only handover answer validator) and `IMPL-05-DR-04` (live gen-13 `noko-store-sqlite` shared transaction & Phase 4A stub upgrade):

1. Domain model, typed IDs, algebraic enums (`D19`), canonical digest JSON & deterministic store JSON codecs.
2. Async `WorkspaceRuntime` trait (zero shell execution) and `DeliverableCollector` (`noko/memory-*`, `noko/kv-*`, legacy `riela/memory-*`, `riela/kv-*`; zero `kaiba/*`).
3. Pure total decision engines: `decide::{guard, completion, finding_merge, applier, deterministic, agent_director}`, `evidence::projector`, and `placement::resolver`.
4. Unified SQLite `work_*` store (`workstore/*`) sharing `runtime-message-log.sqlite` (`user_version = 13`) and `noko-store-sqlite::Tx<'_>` transactions, failing closed on incompatible `user_version` (`D21-W6-01`), strictly read-only reads (`D21-W6-02`), typed `DecisionKind::Answer` (`D21-W6-03`), in-place Phase 4A stub `work_attempts`/`work_cancellations` schema upgrade (`IMPL-05-DR-04`), 14-step `reserve_attempt`, launch fencing, cancellation protocol, lease/orphan fencing, idempotent decisions, and session adoption.
5. Handover store, offline Draft 2020-12 object-only answer validator (`IMPL-05-DR-03`), redaction-before-truncation (`noko-redact` + `noko-session::outputschema::grapheme`), brief renderer, packet builder, sink coordinator, `TaskDispatcher`, and `TaskGuardCoordinator`.

### Write Ownership

- **writePaths**: `crates/core/noko-work/src`, `crates/core/noko-work/tests`, `impl-plans/active/p5-03-noko-work.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/core/noko-work/Cargo.toml`, `crates/core/noko-session/`, `crates/core/noko-store-sqlite/`, `AGENTS.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT delegate `record_answer` to `noko-session::outputschema::validate_output` (`IMPL-05-DR-03` — it ignores `$defs`/`$ref` and does not independently require an object answer).
- Do NOT call `std::env::var`, `std::env::vars`, `SystemTime::now()`, `Utc::now()`, or `sh -c` in `src/`; inject `Arc<dyn Clock>`, `IdGenerator`, `Redactor`, and `WorkspaceRuntime`.
- Do NOT silently delete `runtime-message-log.sqlite` on `user_version` mismatch (`D21-W6-01`), and NEVER open SQLite writable in read APIs (`D21-W6-02`).
- Do NOT include `kaiba/*`, `monja`, `"gateway"` in user-facing text (`D12`), or `"addon"` as primary `noko` terminology (`D20`; read-compat only).
- Do NOT exceed 1,000 lines in any `.rs` file; keep `[lints] workspace = true` (`unsafe_code = "forbid"`).

---

## 2. Repository Patterns to Follow

- Shared SQLite transaction & read-only open: `crates/core/noko-store-sqlite/src/tx.rs:Tx`, `crates/core/noko-store-sqlite/src/session.rs:{SqliteStore, save, save_with_cancellation_settlement, load}`, `crates/core/noko-store-sqlite/src/schema/mod.rs:open_strict_read_only`, `crates/core/noko-store-sqlite/src/payload.rs:delete_family`.
- Compatible primitives from `noko-session`: `crates/core/noko-session/src/outputschema/grapheme.rs:count`, `crates/core/noko-session/src/outputschema/regex_engine.rs:matches`.
- Redaction & Clock: `crates/foundation/noko-redact/src/lib.rs:Redactor`, `crates/foundation/noko-clock/src/lib.rs:{Clock, FakeClock}`.
- Formal specification: `formal/NokoSpec/Runtime/WorkRuntime.lean`.

---

## 3. Deliverables and Contracts

### 3.1 Model, Codecs, Workspace, and Deliverables
- `src/error.rs`: `WorkError`, `WorkStoreError` (including `IncompatibleSchemaGeneration { found, expected, path }`, `InvalidAnswerSchema(String)`, `UnsupportedAnswerSchemaKeyword(String)`, `AnswerMustBeObject`, `AnswerSchemaRejected(String)`, `StaleInactivityObservation`, `CancellationPending`, `LaunchTokenInvalid`, `VersionConflict`, `LiveAttemptExists`, `UnansweredQuestions`, `CheckpointFailed`, `HandoverDigestMismatch`), `ApplicationError`.
- `src/ids.rs`, `src/enums.rs`, `src/records.rs`, `src/handover_model.rs`, `src/codec.rs`:
  - Non-empty typed newtypes (`IntentId`, `TaskId`, `AttemptId`, `DecisionId`, `EvidenceId`, `HandoverId`) + `IdGenerator` trait (`<prefix>-<lowercase-uuid>`).
  - Exact lifecycle enums (`WorkOrigin`, `IntentState`, `TaskState` with `is_terminal()`, `AttemptState`, `LaunchPhase`, `ViolationAction`, `RepositoryIsolation`).
  - Core records (`Intent`, `Task` with `#[serde(rename = "guard")]`, `Attempt`, `Decision` with `equal_ignoring_created_at`, 14-variant `DecisionKind` including typed `Answer { handover_id, question_id, answer }` and `Takeover { handover_id, placement }`, `Evidence` with `EvidenceProducer::Plugin { plugin }` reading legacy `"addon"`, `Finding` with `blocks_completion()`, `HandoverPacket` with `canonical_digest()` / `sealed()` and packet size bounds constants).
  - Deterministic sorted-key Store JSON (whole-second UTC ISO-8601) and Canonical Digest JSON (UTF-8 byte-sorted compact, millisecond UTC, int vs float distinction).
- `src/workspace.rs`, `src/deliverables.rs`:
  - `ContextBinding`, `IsolationRef`, `CheckpointPolicy`, `PublicationState`, `PublishedBranch`, async trait `WorkspaceRuntime` (boxed `Pin<Box<dyn Future>>` object-safe methods `ensure_branch`, `checkpoint`, `publish`, `materialize`, `dirty_paths`), and `DeliverableCollector` (`noko/memory-*`, `noko/kv-*`, legacy `riela/memory-*`, `riela/kv-*`; zero `kaiba/*`).

### 3.2 Pure Decision Logic (`src/decide/*`, `src/evidence/*`, `src/placement/*`)
- `decide/guard.rs`: `evaluate_guards` in exact deterministic order (budget, gate visits, repeated finding rounds, inactivity with `official/*-sdk` / `heartbeat_backends` suppression).
- `decide/completion.rs`: `evaluate_completion` (`D21-W6-04`: any required gate with an open blocking finding MUST emit `UnmetRequirement::GateNotAccepted` and NEVER `Satisfied`).
- `decide/finding_merge.rs`: `merge_findings` by `FindingFingerprint` (first-seen order, highest severity wins, unknown severity -> `High`, `Open` beats resolved/dismissed, backfill `None`).
- `decide/applier.rs`: `apply_decision` (rejects terminal tasks, ID mismatches, `Answer`/`Takeover`; `Accept` requires `Satisfied` or `Human && is_only_human_accept_required()`).
- `decide/deterministic.rs` (9-step ordered director), `decide/agent_director.rs` (strict unknown-key rejection, `WaitReason::Human`, `remaining_attempts > 0`, scoped `caused_by`), `evidence/projector.rs` (idempotent `evidence-<attemptId>-<kind>-<index>` & `decision-<attemptId>-lineage`), `placement/resolver.rs` (`Local` default cap 1 then sorted `Workers` default cap 0, freshness `0 <= age < max_age`, fail-closed canonical prefixes `host-traits-unavailable: `, `plugin-executable-unavailable: `, `backend-unavailable: `).

### 3.3 Unified SQLite Work Store (`src/workstore/*`)
- `workstore/schema.rs` (`IMPL-05-DR-04`):
  - Installs all 13 `work_*` tables + partial unique indexes (`one_live_per_task`, `one_unconsumed_task`, one unconsumed handover request per attempt) WITHOUT modifying `PRAGMA user_version`.
  - On non-empty existing DB with `user_version != 13` -> returns `WorkStoreError::IncompatibleSchemaGeneration` without modifying or deleting the file (`D21-W6-01`).
  - Inspects `PRAGMA table_info(work_attempts)` and `PRAGMA table_info(work_cancellations)`: when encountering the Phase 4A 1-column `work_attempts (session_id TEXT PRIMARY KEY)` or 3-column `work_cancellations (session_id TEXT PRIMARY KEY, pending, pending_handover)` stub table created by `noko-store-sqlite::schema::open`, recreates/upgrades them in-place inside the initialization transaction (preserving any existing stub rows) while keeping `session_id` on `work_attempts` and `(session_id, pending, pending_handover)` on `work_cancellations` synchronized on every write, AND ensuring any foreign keys referencing `work_attempts` use `ON DELETE CASCADE` / `ON DELETE SET NULL` (never blocking `noko-store-sqlite::payload::delete_family` under `PRAGMA foreign_keys = ON`).
- `workstore/{mod.rs, crud.rs, reservation.rs, launch.rs, cancel.rs, lease.rs, decisions.rs, adopt.rs, handover.rs}`:
  - All read APIs (`load_*`, `list_*`, `current_completion_verdict`, `attempt_cancellation`, `latest_answer`, `preview`) open strictly read-only (`noko-store-sqlite::schema::open_strict_read_only` or `noko-sqlitex` `OpenMode::StrictReadOnly`) returning `None`/empty if DB/table is absent with zero file/WAL creation (`D21-W6-02`).
  - All multi-table writes execute inside one caller/store `BEGIN IMMEDIATE` transaction over `noko-store-sqlite::Tx<'_>`, sharing `noko-store-sqlite::session::{save, save_with_cancellation_settlement, load}`, with foreign definition pins recorded strictly before `BEGIN IMMEDIATE`, and wrapping scalar `json_*` subqueries with `json(COALESCE((SELECT ...), '[]'))`.
  - Implement 14-step `reserve_attempt`, single-use `launch_token` -> `authorize_launch_issuing_lease_credential` -> `mark_node_started`, `Reserved`-only `recover_pre_launch`, `reconcile_attempt`, full cancellation protocol (`Cancel|Stop|Reject|Rerun|Recover|Handover`), `heartbeat` + `claim_lease_for_report` + `fence_orphan`, idempotent `apply_decision` with `LiveInactivityObservation`, `adopt_session`, digest-verified `work_handovers`, `seal_handover_records`, `record_answer` (validating BEFORE any DB mutation), and `request_takeover`.

### 3.4 Offline Draft 2020-12 Handover Answer Validator, Redaction, Builder, Coordinator, Dispatch (`src/handover/*`, `src/{dispatch,guard_coordinator}.rs`)
- `handover/answer_schema.rs` (`IMPL-05-DR-03`):
  - `pub fn validate_handover_answer(schema: &Value, answer: &Value, options: &ValidatorOptions) -> Result<(), WorkStoreError>`.
  - **Pre-mutation object check**: Reject non-object `answer` (`null`, `bool`, `number`, `string`, `array`) with `WorkStoreError::AnswerMustBeObject` even when `schema` is `{}` or `true`.
  - **Supported Draft 2020-12 contract**: boolean schemas (`true`/`false`), `$defs`/`definitions`, local JSON Pointer `$ref` (`#/...` with RFC 6901 `~0`/`~1` unescaping + cycle/depth guard), `type`, `const`, `enum`, `allOf`/`anyOf`/`oneOf`/`not`, `if`/`then`/`else`, `dependentRequired`/`dependentSchemas`, `properties`/`patternProperties`/`additionalProperties`/`required`/`minProperties`/`maxProperties`/`propertyNames`, `items`/`prefixItems`/`contains`/`minContains`/`maxContains`/`minItems`/`maxItems`/`uniqueItems`, Unicode scalar (`chars().count()`) `minLength`/`maxLength`, bounded `pattern` via `noko_session::outputschema::regex_engine::matches`, and `minimum`/`maximum`/`exclusiveMinimum`/`exclusiveMaximum`/`multipleOf`.
  - **Fail-closed strictness**: Reject malformed schema types, non-local `$ref` (`http://`, `https://`, file), unresolved or cyclic `$ref`, and ANY unrecognized/unsupported non-annotation keyword (ignoring ONLY standard non-asserting annotations `$schema`, `$id`, `$comment`, `$defs`, `definitions`, `title`, `description`, `default`, `examples`, `readOnly`, `writeOnly`, `deprecated`).
- `handover/{redact.rs, brief.rs, builder.rs, coordinator.rs, sinks.rs}`: `RedactionRules` scrubbing secret keys and longest-first values `>= 4` UTF-8 bytes **before** grapheme-safe truncation (using `noko_session::outputschema::grapheme::count`), `PacketBuilder` (strips `handover`/`nokoTask`/`rielaTask`, BFS `remainingSteps`, `render_brief`, 4 MiB cap), `HandoverCoordinator::seal` (sequential sink fan-out; failure records `Publication` evidence without unsealing; cancellation stops remaining sinks).
- `dispatch.rs` (`TaskDispatcher` strictly read-only `preview`, `reserve`, `authorize`) and `guard_coordinator.rs` (`TaskGuardCoordinator`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - NEVER delegate `record_answer` to `noko_session::outputschema::validate_output`; implement `handover/answer_schema.rs` directly and call it BEFORE starting any DB writes in `record_answer`.
  - Always synchronize `work_cancellations.(pending, pending_handover)` when creating/acknowledging cancellations or sealing handovers so `noko-store-sqlite::session::save`'s terminal-write guard stays consistent.
  - Keep every file `< 1000` lines by cleanly splitting `workstore/` and `handover/` submodules and placing integration tests in multiple files under `crates/core/noko-work/tests/`.
- **Required test cases (`crates/core/noko-work/tests/*.rs`, input -> expected)**:
  - **Schema mismatch (`D21-W6-01`)**: DB with `user_version = 99` -> `IncompatibleSchemaGeneration`, exact DB file bytes untouched.
  - **Live `noko-store-sqlite` gen-13 interop (`IMPL-05-DR-04`)**: Open DB via `noko-store-sqlite::schema::open`, initialize `noko-work`, reserve attempt, verify `noko-store-sqlite::session::save` enforces terminal/cancellation guards and `payload::delete_family` succeeds under `PRAGMA foreign_keys = ON`.
  - **Strictly read-only reads (`D21-W6-02`)**: `preview`/`load_task`/`latest_answer` on missing or read-only dir -> `None`/empty, zero `.sqlite`/`.wal`/`.shm` created; `FakeClock` governs all timestamps.
  - **WorkRuntime Lean invariants**: single live attempt (`one_live_per_task`), single-use `launch_token`/`lease_credential`, `recover_pre_launch` refused after `Authorized`, pending cancellation blocks launch/start/recover/reconcile, `fence_orphan` increments `fence` and fences predecessor heartbeat, idempotent `apply_decision` replay vs conflict rejection, `D21-W6-04` blocking finding on required gate -> `Unmet([GateNotAccepted])`.
  - **Handover Draft 2020-12 validator (`IMPL-05-DR-03`)**:
    - `{"type":"object","$defs":{"approval":{"required":["approved"]}},"$ref":"#/$defs/approval"}` with `{}` -> rejected, zero answer/evidence/reservation/task-state rows written; with `{"approved":true}` -> accepted and transitions task to `Scheduled`.
    - Scalar/array/null answers (`true`, `"ok"`, `42`, `[1]`, `null`) against permissive `{}` or `true` -> `AnswerMustBeObject`, zero DB writes.
    - External `$ref`, unresolved/cyclic `$ref`, malformed schema, and unsupported assertion keyword (`unevaluatedProperties`, `$dynamicRef`) -> rejected fail-closed, zero DB writes.
  - **Redaction before truncation & digest tamper**: secret spanning bytes `4090..4110` of a 5 KiB excerpt -> `<redacted:...>` with zero leaked bytes; corrupted `work_handovers` payload/digest -> fail-closed error; second takeover on consumed handover or `CheckpointFailed` deliverable -> rejected.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo fmt -p noko-work -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-work --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-work -p noko-store-sqlite -p noko-session --locked --offline`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`

### Completion Criteria
- [ ] All `noko-work` modules (T1–T5) implemented under `unsafe_code = "forbid"` with every `.rs` file `< 1000` lines
- [ ] All `WorkRuntime.lean`, `D21-W6-01`..`D21-W6-04`, `IMPL-05-DR-03`, and `IMPL-05-DR-04` regressions pass
- [ ] All verification commands exit `0` and Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 2 `noko-work` implementation plan.
**Notes**: Parallelizable with `p5-02-noko-fsafe-ops`.

### Session: 2026-11-29 (IMPL-05 Step 6 Partial Implementation)
**Tasks Completed**: Added partial typed models, workspace interface, guard and completion evaluators, strict read-only store admission, Phase 4A attempt upgrade helper, offline answer validator, and focused validator/completion tests.
**Remaining**: Complete T1–T5, including the 13-table workstore, transactional lifecycle and cancellation protocols, handover integration, dispatch, redaction, and required regression coverage. Reconcile completion policy semantics and validate the answer validator against the full contract. Completion criteria remain unchecked. Scoped verification results are recorded in the plan-local evidence directory.

**Further progress**: Added task, attempt and policy records, revised completion evaluation, partial 13-table initialization and cancellation helpers, and schema migration regression tests. The reservation, launch, lease, reconciliation, decision, adoption and handover transactions, cancellation settlement, guard integration and other T1–T5 modules remain incomplete. Schema interoperability and validator conformance require additional coverage.
**Verification**: Scoped fmt and clippy passed; combined nextest passed 72 tests and architecture nextest passed 28 tests. Complete logs are in `tmp/impl-05-p5-work-dirtxn-retention-pkg-registry/p5-03-noko-work/verify-final2-*.log`. Passing these subset tests does not satisfy the unchecked completion criteria.

### Session: 2026-11-29 (Step 6 Continuation 1)
**Progress**: Added partial launch and lease fencing, read-only cancellation, decision and placement helpers, deliverable and evidence projection helpers, handover redaction, packet preparation and digest helpers, with focused regression tests. Corrected a redaction marker boundary failure.
**Remaining**: Complete reservation, recovery, reconciliation, orphan fencing, decision, adoption and handover transactions, cancellation settlement, complete packet/coordinator/dispatch/guard integration, reconcile shared finding models and verify the complete design and formal regressions. Completion criteria remain unchecked.
**Verification**: Scoped fmt and clippy passed; combined nextest passed 85 tests and architecture nextest passed 28 tests. Logs: `tmp/impl-05-p5-work-dirtxn-retention-pkg-registry/p5-03-noko-work/continuation2-*.log`. Earlier redaction failure is in `continuation1-nextest.log` and was resolved on the current source.

### Session: 2026-11-29 (Step 6 Continuation 2)
**Progress**: Added partial orphan fencing, digest-verified handover reads and answer persistence, injected handover and guard coordinators, strict read-only dispatch preview, and focused tests. Fixed missing-root read-only behavior.
**Remaining**: Implement the full 14-step reservation, recovery, reconciliation, adoption, handover sealing and takeover; integrate cancellation settlement and concrete coordinator adapters; reconcile packet and evidence wire models and verify full WorkRuntime and live gen-13 behavior. Completion criteria remain unchecked.
**Verification**: Scoped fmt and clippy passed; combined nextest passed 95 tests and architecture nextest passed 28 tests. Logs are `tmp/impl-05-p5-work-dirtxn-retention-pkg-registry/p5-03-noko-work/continuation5-*.log`. Passing subset tests does not establish plan completion.

### Session: 2026-11-29 (Step 6 Redispatch Audit)
**Progress**: Reviewed the assigned lifecycle contract and current implementation; no Rust source was changed. Reservation, reconciliation, adoption, transactional decisions, handover sealing and takeover remain absent, as does dispatch reservation and live gen-13 lifecycle coverage.
**Recovery question**: The design specifies Reserved-only admission and cancellation fencing, while `WorkRuntime.lean` models successful recovery as an unchanged state. Production recovery effects, session settlement and token handling are not specified in these artifacts. The completion criteria remain unchecked.
**Verification**: Scoped fmt and clippy passed; combined nextest passed 95 tests and architecture nextest passed 28 tests. Complete logs are `tmp/impl-05-p5-work-dirtxn-retention-pkg-registry/p5-03-noko-work/redispatch6-*.log`. These tests do not cover the missing lifecycle operations.

### Session: 2026-12-01 (Work repeat admission)
**Progress**: Added a narrow transactional human full-rerun decision and admission path with task-version and predecessor fencing, exact prior workflow evidence, placement, dependency and budget checks, and an atomic claimed session. Direct tests exercise the decision and repeat admission using a synthesized reconciled predecessor.
**Remaining**: The production adapter must authenticate and wire the decision and repeat launch. Pending reservation consumption, scoped foreign pins, recovery, partial rerun and other phase-specific entries remain fail-closed; full 14-step reservation and end-to-end report-to-repeat coverage are incomplete. Completion criteria remain unchecked.
**Verification**: Locked offline Work nextest (57 tests), all-target strict Clippy and scoped rustfmt each exited 0 on Rust 1.100. Complete logs and exit files are under `target/work-reservation-verification-final/`.

### Session: 2026-12-01 (Pending takeover provenance)

- Takeover validates the pending reservation against its recorded answer, predecessor, handover digest, and scheduled task version. The tests cover reopen, rollback, early rejection and legacy rows. The full locked offline Work suite passed all 59 tests. See `target/IMPL-06/phase6-regression-audit/work-verification/full-nextest.log`.
- [x] Recover a durable Reserved attempt by replacing its one-use token digest without changing modeled task, attempt, fence, or lease state. Five tests passed, including SQLite reopen, failed reuse of the old token and rejection after authorization. See `target/riela-recover-independent/final-test.log`. The reopen test uses a persisted fixture because the combined Start transaction and current takeover do not leave a durable Reserved interval.

### Session: 2026-12-01 (Typed Work continuation, partial)

**Progress**: The claimed Work publisher writes `_nokoWorkDefaultTimeout` with `{ "version": 1, "mode": "none" }` after its existing admission checks, matching the runtime's `default_step_timeout_ms: None`. Versioned continuations carry a typed host source and metadata class. The only supported nonempty state is this exact marker; unknown variables, review overlays, and other metadata are rejected. The successor checks the classified state at admission and restores it without replaying the completed predecessor step. New requested packets use a fixed operator-move reason rather than the request's free text. Staging checks the classified state against the snapshot, and reopening and takeover recheck it.

**Compatibility and limits**: Existing packets without a continuation block remain readable only when continuation variables and metadata are empty (missing fields count as empty). Unversioned legacy staging retains established question, presence, and deliverable shapes and is **outside the strict versioned envelope checks**; arbitrary unclassified packet content can therefore still enter through that legacy staging path. Versioned staging restricts envelope keys and the reason, but does not validate `remainingSteps` against the graph or independently validate all allowed host fields such as guard policy. This boundary has no injected known-secret values, so it cannot detect a known secret embedded in an otherwise allowed host field. A synthetic state/field rejection test checks no candidate or handover row is written, but an end-to-end report export secret-rejection test remains outstanding. The requested full fail-closed guarantee is not established; completion criteria remain unchecked.

**Verification**: After the legacy compatibility adjustment, focused locked offline nextest passed 44 tests, scoped Clippy passed with warnings denied, and touched-file rustfmt passed; each exited 0. Complete logs and exit files are under `target/typed-continuation-verification/` with the `focused-final-2`, `clippy-final-2`, and `rustfmt-final-2` prefixes. The earlier `focused-final` run exposed five legacy staging regressions and exited nonzero. These checks do not establish the remaining security guarantees above.

### Session: 2026-12-01 (Continuation boundary, partial)

**Progress**: Applied the closed envelope checks to legacy packets, restricted legacy guard policy to an empty object, checked current guard policy against the task, and checked the continuation suffix against the supplied runtime graph on requested staging and GraphQL takeover. Generic suspension staging now fails closed because it has no graph; reopened candidate records without the graph-verification marker fail closed.

**Remaining**: Authentication of the supplied staging graph against admitted workflow evidence and graph verification for all exported/reopened handovers are not established. Generic legacy staging is intentionally unavailable, and existing tests relying on it require migration to an authenticated graph path. End-to-end sentinel and legal continuation regression evidence remain required. Do not consider this security objective complete.

**Verification**: Scoped rustfmt completed with exit 0; log and status are in `target/continuation-boundary-session/rustfmt.log` and `rustfmt.exit`. Tests and Clippy remain pending independent verification.

### Session: 2026-12-01 (Admission-derived continuation graph, partial)

**Progress**: Continuation staging, candidate reopening, and handover reads reconstruct the workflow graph from the source attempt's bound admission and compare the remaining suffix. Candidate staging/reopening and handover reads bind the resume step to the source snapshot. Work handover reads now classify the envelope unconditionally, cap packet size, and reject sinks. Versioned guards reject handover configuration and nonempty heartbeat backend strings, and must match the task policy. Added an authenticated empty legacy candidate test and a synthetic rejected-state/report evidence assertion; the composed legal resume test already asserts no predecessor replay.

**Remaining**: Identifiers in admitted task/workflow data are extensible strings and have not been classified against a trusted set of known secrets. The strict no-secret guarantee is therefore not established. Existing historical handover fixtures without admissions, suspended source snapshots, or the restricted envelope are rejected and need migration or explicit compatibility decisions; generic question/presence handovers may be affected by unconditional Work handover classification. Verification after the final edits is pending. Earlier generic staging fail-closed behavior was replaced by admission-derived graph validation; empty legacy packets require that admission and source snapshot.

**Final verification for this partial session**: Rust 1.100 locked offline scoped nextest exited 100 (43 passed, 13 failed); strict scoped Clippy exited 0. Complete logs and exit statuses are `target/continuation-boundary-verification/regression-final-3.log`, `regression-final-3.exit`, `clippy-final-3.log`, and `clippy-final-3.exit`. These failures and the unclassified identifiers leave this objective incomplete.
- Independent locked offline Nextest passed all 66 Work tests after the continuation compatibility changes. See `target/IMPL-06/phase6-regression-audit/work-current-after-fanout-module.log`.
