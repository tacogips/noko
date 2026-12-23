# Legacy session CLI compatibility

Design revision on the independent candidate at `87cbcbecb68fb2b2d8bfdde80cfe48f0178a1534` with the pinned Hako SQLite archive and `odin-graphql`. Implementation waits for explicit approval from an independent Neon reviewer. Noko uses Hako SQLite only and never uses Turso, system SQLite, or direct provider SDKs.

Historical Rust references live at commit `a5e62e1aa6e2420f1a24de437dcba95ebf516340`. Read `src/commands/session.rs`, `src/commands/session/resume.rs`, `src/commands/session/mutations.rs`, `src/commands/session/inspect.rs`, `src/commands/session/terminal.rs`, `crates/core/noko-store-sqlite/src/session/continuation.rs`, `crates/core/noko-store-sqlite/src/session/rerun.rs`, `crates/core/noko-store-sqlite/src/session/rerun_commit.rs`, `crates/core/noko-store-sqlite/src/local_fanout_cancel.rs`, and `crates/services/noko-graphql/src/execution/continuation.rs` plus `rerun.rs`.

## Scope and allowed paths

This change replaces unconditional unavailability stubs for valid supported session CLI inputs with real Hako SQLite and native `runhost` execution and durable persistence. It covers four public CLI operations while preserving `step-runs`, `progress`, `prune`, and all unrelated modes.

* `Cli.session.resume` spelled `noko session resume`
* `Cli.session.continue` spelled `noko session continue`
* `Cli.session.rerun` spelled `noko session rerun`
* `Cli.session.reconcile` spelled `noko session reconcile`

Restrict all edits to these paths.

* `docs/migration/noko-legacy-sessioncli-compatibility.md`
* `odin/sessioncli/`
* `odin/sessionmaintenance/`
* `odin/cmd/noko/session_commands_darwin.odin`
* `odin/runhost/session_history_store_darwin.odin`
* `odin/runhost/session_recovery_darwin.odin`
* `odin/runhost/session_recovery_darwin_test.odin`
* `odin/runhost/session_maintenance_darwin.odin`
* `odin/runhost/session_maintenance_darwin_test.odin`
* `tests/session_commands/`
* `tests/session_maintenance/`
* `mise.toml` (only adding `verify:legacy-sessioncli` and adding `"verify:legacy-sessioncli"` to `tasks.test.depends`)

Leave `odin/cmd/noko/main.odin` untouched. Line 396 already routes `sessioncli.action_of(args[2])` to `session_commands_main(args[2:])`, and line 400 already routes `reconcile` and `prune` through `runhost.session_main` and `odin/runhost/session_darwin.odin` line 60 to `session_maintenance_main`. Leave every existing task definition in `mise.toml` other than `test` byte-for-byte unchanged.

## Package boundaries and lifetimes

Keep pure decisions separate from host IO, locks, clocks, SQLite handles, and Miko process execution.

1. `odin/sessioncli` stays pure and headless. It imports only standard library packages, `../cliargs`, and `../taskreconcile`. It never imports `odin/runhost`, `odin/runstore`, `odin/cmd`, `vendor/hako`, `vendor/odin-graphql`, or `vendor/raven`. It owns option parsing, locator validation, typed decision tables (`decide`), and canonical JSON/text view rendering. Keep internal helpers private with `@(private)` or `@(private = "file")`. Keep the exact 7 existing `@(test)` procedures in `odin/sessioncli/sessioncli_test.odin` so `verify:session-command-parity` keeps its test count while extending assertions inside those tests.
2. `odin/sessionmaintenance` stays pure and headless. It imports no host, store, state, config, CLI, or Raven packages. Add a pure SQLite reconcile decision alongside the existing native `reconcile_decide` and `prune_decide` procedures. Keep the exact 3 existing `@(test)` procedures in `odin/sessionmaintenance/sessionmaintenance_test.odin` so `verify:session-maintenance` keeps its test count.
3. `odin/runhost/session_history_store_darwin.odin` owns read-only Hako SQLite snapshot loading and validation. Extend `History_Record` to carry fields required for fenced writes (raw header fields, `updated_at`, `workflow_name`, persisted `messages`, `admission`, `recovery_witness`, and claim/work/fanout flags) without changing its read-only guarantee.
4. `odin/runhost/session_recovery_darwin.odin` is a new adapter in `package runhost` that isolates all durable Hako SQLite and native `runhost` mutations for `resume`, `continue`, and `rerun`, plus native `--store` and `--profile-dir`/`--profile` reads for `step-runs` and `progress`. It reuses `runstore.Owner`, `flock`, `rerun_derive_fenced`, `library_resume`, `control_request`, `control_execute`, `control_receipt_exact`, `publish_receipt`, and the Miko process boundary through `flowrun`. It never imports `odin/cmd` or `vendor/odin-graphql`.
5. `odin/runhost/session_maintenance_darwin.odin` keeps the existing `--profile-dir ROOT --profile NAME` native literal-run reconciliation and `prune` paths intact, and adds the configured Hako SQLite reconciliation path when no `--profile-dir`/`--profile` locator is passed to `noko session reconcile`. Keep all 9 existing `@(test)` procedures in `odin/runhost/session_maintenance_darwin_test.odin` intact and add new `@(test)` procedures for SQLite reconciliation.
6. `odin/cmd/noko/session_commands_darwin.odin` stays a thin Darwin CLI entry point. Remove hardcoded `Refuse_Unavailable` fallbacks and replace the coupled `Scope` check that previously depended on `Refuse_Unavailable` or `Report_Undelivered` with the explicit per-verb `--scope` validation rules in sections 1 through 3.

All parsed slices borrow `os.args` for one call and never mutate it. Owned buffers, SQLite statements, database handles, lock descriptors, and `runstore.Owner` handles are allocated with explicit allocators and released with `defer` on every exit path. Sensitive buffers are wiped with `mem.zero_explicit` before release. Never use Odin reserved words (`foreign`, `distinct`, `context`, `map`, `in`, `not_in`) or Quint reserved words (`match`, `in`, `type`, `val`, `var`, `def`, `action`, `run`, `pure`, `all`, `any`) as identifiers or field names.

## Locator and store authority

All five `sessioncli` verbs (`continue`, `progress`, `rerun`, `resume`, `step-runs`) support three mutually exclusive store authority forms.

1. Default configured Hako SQLite store when no locator flag is given. Resolve `noko/config.toml` under `XDG_CONFIG_HOME` or `HOME/.config` via `taskreconcile/local.resolve_database`. Use `[paths].database` or default `~/.noko/nokoapp/sessions/runtime-message-log.sqlite`. Preserve opaque session and execution IDs (`sessioncli.session_id_ok`). Verify private directory (`0700`), owned regular database file (`0600`, single hard link), and `O_NOFOLLOW`.
2. Explicit `--store ROOT` for a native `runhost` store directory. Require a canonical positive `u64` run ID (`canonical_run_id`) and a valid private absolute store path (`root_spelling_ok`, `walk_root`, `descriptor_is_local`).
3. Explicit `--profile-dir ROOT --profile NAME` for a native `localconfig` profile. Resolve the profile read-only with `localconfig.resolve` and `localconfig.reload`, pin the settings revision and effective `Run_Store` leaf, and require a canonical positive `u64` run ID.

Refuse mixed locators (such as `--store` with `--profile-dir`), partial profile locators (`--profile-dir` without `--profile` or `--profile` without `--profile-dir`), and repeated locator flags with exit code `2` before any IO. Keep the historical `options_of(action)` list unchanged so `noko session rerun --help` preserves its exact pinned help line in `tests/session_commands/check.py`, while `parse` recognizes `--store`, `--profile-dir`, and `--profile` as valid locator options on all five verbs. Never create a missing store, migrate a schema, or fall back from one store to another on error.

## Pure decision contracts

### `odin/sessioncli/decide.odin`

Extend `Facts` with typed fencing and mutation context (`expected_updated_at` / `revision_match`, `has_workflow`, `is_claimed`, `is_work_owned`, `is_fanout_child`, `has_pending_conflict`, `same_continuation_present`, `target_step_valid`, `has_retry_failed`, `has_max_steps`, `ack_matches`, `has_interrupted_unknown`). Replace blanket `Refuse_Unavailable` returns with explicit decisions.

* `Show_Progress` and `Show_Step_Runs` for read verbs on found non-foreign sessions.
* `Report_Completed` and `Report_Cancelled` for terminal `resume` and input-free or empty-input `continue` after ownership, retirement, and lock admission.
* `Report_Undelivered` for nonempty `continue` on a terminal session after ownership, retirement, and lock admission.
* `Cancel_Interrupted` for `resume --cancel-interrupted` when `owner == .Local`, `retirement == .Live`, `!locked`, `revision_match`, `!acknowledged`, `status == .Running`, `is_claimed`, `!is_work_owned`, and `!is_fanout_child`. When the `workflow_claim_protocol` table exists in the Hako SQLite schema, `is_claimed` is true only when a claim row exists for the session (rejecting unclaimed runs). When `workflow_claim_protocol` does not exist in the schema, `is_claimed` defaults to `true` without creating or migrating tables so the 5-table `parity.py` fixture stays valid.
* `Refuse_Not_Interrupted` for `resume --cancel-interrupted` when the session is not an eligible orphaned running session.
* `Resume_Session` for non-terminal `resume` (`Created`, `Running`, `Suspended`, `Failed`) and empty-input non-terminal `continue` when `owner == .Local`, `retirement == .Live`, `!locked`, `revision_match`, workflow/route is admitted, and interrupted acknowledgements match exactly.
* `Continue_Append` for nonempty `continue` on a settled non-terminal session (`Suspended`, or `Running` with no running execution) when `owner == .Local`, `retirement == .Live`, `!locked`, `revision_match`, no conflicting pending continuation exists, and the target step supports continuation.
* `Continue_Deduplicated` when the identical continuation message is already persisted (reusing existing delivery without appending a duplicate).
* `Rerun_Session` for `rerun` when `owner == .Local`, `retirement == .Live`, `!locked`, `revision_match`, source is settled/terminal, and target step is valid.
* Explicit refusal decisions `Refuse_Missing`, `Refuse_Retired`, `Refuse_Messages_Retired`, `Refuse_Locked`, `Refuse_Exclusive_Options`, `Refuse_Stale_Revision`, `Refuse_Interrupted_Ack`, `Refuse_Continue_Pending`, `Refuse_Continue_Unsupported`, and `Refuse_Unavailable` (reserved only for genuinely unsupported routes or absent workflow definitions, emitting a real diagnostic such as `workflow definition not found` and never `this request is not yet available`).

### `odin/sessionmaintenance/sessionmaintenance.odin`

Keep `reconcile_decide` and `prune_decide` unchanged for native `--profile-dir` runs. Add `Sqlite_Reconcile_Facts` (including `local_owner`, `locked`, `retired`, `expected_status`, `observed_status`, `expected_updated_at`, `observed_updated_at`, `old_enough_utc`, and `apply`), `Sqlite_Reconcile_Reason` (`Candidate`, `Changed`, `Locked_Or_Retired`, `Protected`), `Sqlite_Reconcile_Decision`, and `sqlite_reconcile_decide`.

* If `!local_owner`, return `Protected` with `commit = false` so foreign-owned or unowned rows are never mutated.
* If `locked || retired`, return `Locked_Or_Retired` with `commit = false`.
* If `observed_status != expected_status || observed_updated_at != expected_updated_at`, return `Changed` with `commit = false`.
* If `observed_status != .Running || !old_enough_utc`, return `Protected` with `commit = false`.
* Otherwise return `Candidate` with `commit = apply`.

## Durable execution and mutation semantics

All Hako SQLite writes run inside `BEGIN IMMEDIATE` transactions with `PRAGMA foreign_keys=ON`, `PRAGMA trusted_schema=OFF`, `PRAGMA synchronous=FULL`, and `PRAGMA fullfsync=ON`, using parameterized statements and checked affected row counts (`changes() == 1`). Any error rolls back the entire transaction and leaves durable state unchanged.

Execution locks for Hako SQLite sessions live at `<db_dir>/.noko/session-locks/<session_id>.lock` inside `0700` directories with `0600` regular lock files opened with `O_NOFOLLOW | O_CLOEXEC` and locked non-blocking with `flock(LOCK_EX | LOCK_NB)`.

### 1. `noko session resume`

* **Terminal and retirement checks** run before loading any workflow definition. Check local ownership (`local:owner`), session/message retirement tombstones, and execution lock first.
* **`--cancel-interrupted`** runs before terminal reporting. Reject `--cancel-interrupted` combined with `--acknowledge-interrupted` with exit `1` and `--cancel-interrupted and --acknowledge-interrupted are mutually exclusive`. Acquire the exclusive `flock` on the session lock file. Inside `BEGIN IMMEDIATE`, re-load the owned snapshot, query `workflow_claim_protocol` when that table exists (defaulting `is_claimed` to `true` when `workflow_claim_protocol` is absent without creating or migrating tables), and verify `status == "running"` and `is_claimed` (rejecting unclaimed runs when `workflow_claim_protocol` exists, work-owned sessions, fanout children, and non-running sessions with exit `1` and `cannot cancel session: it is not an interrupted running run`). Mark every `running` execution row as `cancelled` with `failureKind = "cancelled"`, `completedAt = now`, clearing `acceptedOutput`, `outputDigest`, and `pendingRoutePublication`. Set session `status = "cancelled"`, `failureKind = "cancelled"`, and monotonic `updatedAt = max(updatedAt, now)`. Recompute `_rielaExecutionCount`, `_rielaExecutionWitness`, and payload digests, update `workflow_runtime_snapshots`, `workflow_runtime_executions`, and `workflow_runtime_payloads`, fence any claims in `workflow_claim_protocol` and `workflow_session_claims` and cancel admitted fanout descendants when those tables exist, and commit. Print `session <id> is cancelled\n` in text mode or `{"sessionId":"<id>","status":"cancelled"}\n` in JSON mode and exit `0`.
* **Non-terminal resume** validates `--scope` (`project` or `user` when supplied, rejecting any other value with exit `1` and `invalid scope` on stderr, otherwise automatic), rejects invalid `--max-steps` (must be positive bounded integer), and rejects `--acknowledge-interrupted` combined with `--retry-failed-step` or `--max-steps`. Resolve the registered workflow definition and payloads from the existing `workflows` table (scoped by `--scope` as `any`, `project`, or `user`, matching `odin/taskreconcile/local/task_run_darwin.odin` `run_workflow`) and validate against `_nokoRecoveryWitness` and `workflow_execution_admissions` when present. If the `workflows` table is absent or no active matching workflow definition exists in scope, fail closed with exit `1`, zero store writes, and `workflow definition not found` on stderr (never `this request is not yet available`). If unsettled interrupted branch steps exist, require `--acknowledge-interrupted` to match the exact set of interrupted execution IDs. On mismatch or omission, refuse with `INTERRUPTED_STEP_UNKNOWN_EFFECT` and list both recovery choices (`--acknowledge-interrupted` or `--cancel-interrupted`) without mutating the store.
* **Resumed execution** uses the resolved workflow definition and payloads from `workflows`, keeps the session ID, and skips already-accepted steps. A positive `--max-steps` extension after `MaxStepsExceeded` updates the budget in the recovery witness. Other failed sessions with `--max-steps` or `--retry-failed-step` derive a fresh child session with preserved history from the current step or last failed execution and emit the destination session ID diagnostic. All AI node dispatches cross the Miko process boundary through `flowrun` and never call any provider SDK directly. Persist each completed step checkpoint atomically inside `BEGIN IMMEDIATE` with updated header, execution row, SHA-256 payload row, and recomputed `_rielaExecutionWitness`. Emit final exit codes `0` (completed), `5` (suspended), `3` (loop not converging), or `1` (failure).
* **Native `--store` and `--profile-dir` mode** delegates to `library_resume` (or `rerun_derive_fenced` for retry/budget derivation) with `expected_revision`, `runstore.Owner`, and `control_receipt_exact` confirmation.

### 2. `noko session continue`

* Reject `--prompt-variant`, `--continue-session`, `--resume-step-exec`, and `--follow` with `UNSUPPORTED_OVERRIDE` and exit `2` before IO.
* Reject `--message-json` combined with `--message-file` with exit `1`.
* **1 MiB serialized JSON limit** applies to the compact serialized JSON object, not raw file whitespace. Allow reading `--message-file` up to a bounded raw ceiling (8 MiB) so a valid object padded with whitespace (such as `{"a":1}` plus 2 MiB of spaces) parses cleanly, then enforce `json_type == 'object'` and `len(compact_json) <= 1048576`. Reject malformed JSON, non-objects, or objects over 1 MiB serialized with exit `1`.
* **Empty input (`{}` or omitted)** routes to resume semantics. When neither `--message-json` nor `--message-file` is provided and the session is already `completed` or `cancelled`, return the terminal `resume_result` JSON early without validating `--scope` or loading a workflow definition (exit `0` for completed, `1` for cancelled). When `--message-json` or `--message-file` is provided (including on terminal sessions) or the session is non-terminal, validate `--scope` (`project` or `user` when supplied, rejecting any other value with exit `1` and `invalid scope` on stderr) before reporting `Report_Undelivered` or executing a mutation. When empty `{}` is passed on a terminal session with valid or omitted `--scope`, return the terminal `resume_result` JSON without loading a workflow definition. When non-terminal, resume the session under lock using the workflow resolution rules from section 1.
* **Nonempty input on a terminal session** (after passing `--scope` validation) returns sorted JSON `{"accepted":false,"diagnostics":["session is already <status>; the continuation input was not delivered"],"status":"<status>"}\n` with exit `1` and writes nothing.
* **Nonempty input on a non-terminal session** resolves the registered workflow definition and payloads from the existing `workflows` table (scoped by `--scope`, matching `odin/taskreconcile/local/task_run_darwin.odin` `run_workflow`) and validates against `_nokoRecoveryWitness` and `workflow_execution_admissions` when present. If the `workflows` table is absent or no matching active workflow definition exists in scope, fail closed with exit `1`, zero store writes, and `workflow definition not found` on stderr (never `this request is not yet available`). Otherwise acquire the exclusive lock, verify the session is settled (`Suspended`, or `Running` with no running execution), bind `target = currentStepId` and `anchor` (latest `completed` execution with non-null `acceptedOutput`), and verify the target route supports continuation in the loaded workflow definition (else exit `2` with `CONTINUATION_UNSUPPORTED`). Compute deterministic `communicationId = "continuation-" + sha256([sessionId, target, anchor.executionId, payload])[:32]`. Inside `BEGIN IMMEDIATE`, re-load the owned snapshot and verify it equals the observed snapshot (`updatedAt`, `status`, witness).
  * If `communicationId` already exists with matching fields and payload, treat as `AlreadyPresent` without duplicating the message.
  * If `communicationId` exists with different fields or another delivered `continuation-*` message is already pending for the same `toStepId` and anchor, roll back and refuse with `CONTINUATION_PENDING` and exit `1`.
  * Otherwise append one `WorkflowMessage` with `lifecycleStatus = "delivered"`, `deliveryKind = "direct"`, `payload = {"continuation": payload}`, and `createdOrder = max_order + 1`, persist the updated snapshot atomically, commit, and resume execution.
* Return sorted JSON `{"accepted":<bool>,"diagnostics":[...],"status":"<status>"}\n` (exit `0` if accepted, `1` if refused). For native `--store`/`--profile-dir` parked questions, require exact pending key, expected revision, grant, and Boolean answer.

### 3. `noko session rerun`

* Validate 2 positional arguments (`SESSION_ID STEP_ID`), `--scope` if provided (`project` or `user`, rejecting any other value with exit `1` and `invalid scope` on stderr), and positive bounded `--max-steps` if provided.
* Acquire exclusive lock on the source session, load owned snapshot, verify retirement tombstones, resolve the registered workflow definition and payloads from the existing `workflows` table (scoped by `--scope`, matching `odin/taskreconcile/local/task_run_darwin.odin` `run_workflow`) while validating against `_nokoRecoveryWitness` and `workflow_execution_admissions` when present, and validate `STEP_ID` exists and is reachable in the loaded workflow definition. If the `workflows` table is absent or no matching active workflow definition exists in scope, fail closed with exit `1`, zero store writes, and `workflow definition not found` on stderr (never `this request is not yet available`).
* Generate a fresh unique destination `session_id` (UUID/opaque ID in SQLite mode, or unused canonical `u64` in native mode) and acquire its exclusive lock before staging.
* Inside `BEGIN IMMEDIATE`, re-load source and verify source `updatedAt`, `status`, and execution witness match the observed snapshot (stale revision fails closed with no destination created), and verify source is settled/terminal.
* Construct the destination snapshot.
  * Without `--preserve-history`, keep source's `parentSessionId`, set `rootSessionId = destination_id` when source has no parent (otherwise keep source's `rootSessionId`), and start with empty executions.
  * With `--preserve-history`, set `parentSessionId = source.sessionId`, keep `rootSessionId = source.rootSessionId`, and import only the validated prefix of accepted executions before `STEP_ID` with `metadata.importedFrom = {"sessionId": source.sessionId, "executionId": exec.executionId}`. Recompute `_rielaExecutionCount` and `_rielaExecutionWitness` and copy payload rows and route rows.
  * Record `recoveryLineage` with `sourceSessionId`, `targetStepId`, `lastMatchingExecutionId`, `rootSessionId`, `childSessionId`, and incremented `attemptNumber`.
  * Insert destination snapshot, ownership row (`local:owner`), and copied/updated admission row without modifying any source row.
* Drive the destination session from `STEP_ID` using the resolved workflow definition and payloads from `workflows` through the Miko/runhost execution path and print sorted JSON `{"accepted":<bool>,"diagnostics":[...],"sessionId":"<dest>","status":"<status>"}\n` (exit `0` when accepted, `1` when refused).
* For native `--store` and `--profile-dir` mode, delegate to `rerun_derive_fenced` with `expected_revision` and confirm the published child receipt via `session_read`.

### 4. `noko session reconcile`

* **Native `--profile-dir ROOT --profile NAME` mode** remains unchanged. It continues to reconcile idle local literal runs whose deadlines expired under `runstore.Owner`, `sessionmaintenance.reconcile_decide`, `runstore.recover`, and `control_receipt_exact`.
* **Configured Hako SQLite mode** activates when neither `--profile-dir` nor `--profile` is passed. Reject partial `--profile-dir` or `--profile`, and keep rejecting `--session-store` and `--artifact-root` with exit `2`.
  * Accept repeatable `--session ID` with opaque IDs validated by `sessioncli.session_id_ok`.
  * Accept `--abandoned-after-hours H` (default `24`, non-negative bounded `u64`), `--apply`, and `--output json|text`.
  * Resolve the configured Hako SQLite database via `taskreconcile/local.resolve_database` and verify private directory/file invariants.
  * Compute UTC cutoff `now - hours * 3600s`. Load snapshots from `workflow_runtime_snapshots` and enforce local ownership (`owner == "local:owner"`) via `workflow_execution_owners` when that table exists so foreign-owned or unowned sessions are never selected or mutated. If `--session ID` is passed and any requested ID is absent or not locally owned, fail with exit `1` and `session not found` on stderr without mutating any row. Otherwise select locally owned rows where `status == "running"`, `updatedAt <= cutoff`, and (if `--session` was passed) `sessionId` is in the requested set.
  * For each candidate, probe/acquire the exclusive `flock` on `.noko/session-locks/<id>.lock` and check retirement tombstones. If locked or retired, report `{"applied":false,"reason":"locked or retired","sessionId":"<id>"}`.
  * Without `--apply`, report `{"applied":false,"reason":"candidate","sessionId":"<id>"}` without writing.
  * With `--apply`, open `BEGIN IMMEDIATE`, re-load `header_json` and verify local ownership (`workflow_execution_owners` when present) plus `fresh.status == snapshot.status && fresh.updatedAt == snapshot.updatedAt` through `sessionmaintenance.sqlite_reconcile_decide`. If changed, roll back and report `reason = "changed"`. Otherwise update `status = "failed"`, `failureKind = "stalled"`, and monotonic `updatedAt = max(updatedAt, now)` with checked affected count `1`, commit, and report `{"applied":true,"reason":"reconciled","sessionId":"<id>"}`.
  * Print `{"sessions":[...]}\n` in JSON mode or one compact sorted JSON object per line in `--output text` mode. Exit `1` if any selected row reports `locked or retired` or `changed` (matching native `maint_reconcile`), and exit `0` otherwise.

## Formal proofs and replay contracts

Extend both proof suites without weakening any existing theorem, invariant, witness, or mutant.

### `tests/session_commands/`

* **`SessionCommands.lean`** extends `Facts` and `Reply` with mutation transitions (`cancelInterrupted`, `resumeSession`, `continueAppend`, `continueDedup`, `rerunFresh`, `rerunPreserve`, `staleRevision`, `notInterrupted`, `continuePending`, `continueUnsupported`) and adds a small state transition model tracking `revision`, `status`, `deliveredIds`, `childCount`, and `sourceDigest`. Prove these properties by induction and kernel `decide` (with zero `sorry`, `admit`, `native_decide`, or new `axiom`).
  1. Every refusal and stale revision leaves state unchanged.
  2. Foreign or unrecorded owners always answer `missing`.
  3. Cancellation transitions `running -> cancelled` once and fences subsequent dispatch.
  4. Continuation deduplication never adds a duplicate delivery for the same commitment.
  5. Rerun creates at most one fresh child per accepted step and never alters source state or digest.
* **`session_commands.qnt`** keeps `module session_commands`, `val successAdmitted`, and all 9 existing witness names (`readsTest`, `completedTest`, `cancelledTest`, `undeliveredTest`, `retiredTest`, `lockedTest`, `foreignOwnerTest`, `unavailableTest`, `exclusiveTest`) so `verify:session-command-parity` stays green. Update `unavailableTest` to exercise genuine unavailable cases (such as missing workflow definition on a non-terminal resume). Add stateful mutation transitions, invariants (`mutationFenced`, `noDuplicateDelivery`, `sourceUnchangedOnRerun`), and deterministic named witnesses (`cancelInterruptedTest`, `resumeMutableTest`, `continueAppendTest`, `continueDedupTest`, `continueConflictTest`, `rerunFreshTest`, `rerunPreserveHistoryTest`, `staleRevisionTest`).
* **`replay/main.odin`** replays decoded inputs only through production `odin/sessioncli.decide` and compares every state observable. Preserve `SESSION_COMMANDS_MUTANT=retirement` (failing with `STATE_MISMATCH` on `retiredTest.itf.json`) and add `SESSION_COMMANDS_MUTANT=stale_revision` (bypassing the expected-revision fence and failing with `STATE_MISMATCH` on `staleRevisionTest.itf.json`).

### `tests/session_maintenance/`

* **`Maintenance.lean`** preserves all existing native maintenance theorems and adds the SQLite reconcile fence model (`SqliteState`, `sqliteCommits`, `sqliteStep`). Prove that refused SQLite reconcile preserves state, stale `updatedAt` or changed `status` never commits, and a committed reconcile transitions `running -> failed/stalled` once and absorbs retries.
* **`session_maintenance.qnt`** and **`replay/main.odin`** preserve `module session_maintenance`, `val inv`, all 13 existing witness names, and both mutants (`stale`, `marker`). Add `sqliteReconcile` actions, SQLite invariant conjuncts, named witnesses (`sqliteCommitTest`, `sqlitePreviewTest`, `sqliteStaleTest`, `sqliteLockedTest`), and mutant `MAINT_MUTANT=sqlite_fence` that bypasses the `updatedAt`/`status` fence and fails with `STATE_MISMATCH` on `sqliteStaleTest.itf.json`.

## Verification gate and regression plan

Add `[tasks."verify:legacy-sessioncli"]` in `mise.toml` with `depends = ["noko:raven", "verify:packages", "build:hako-sqlite"]` and add `"verify:legacy-sessioncli"` to `[tasks.test].depends`. Do not duplicate slow gates as dependencies of `verify:legacy-sessioncli`. Use `scripts/odin_paths.py` for isolated temp directories (`TMPDIR`, `TMP`, `TEMP`) and `scripts/noko_artifact.py build` for verified `-o:speed` and `-o:none` `odin/cmd/noko` reuse where applicable.

`verify:legacy-sessioncli` runs these checks in order.

1. **Package boundary checks** using `.agents/skills/odin-package-design/scripts/deps.py` on `odin/sessioncli`, `odin/sessionmaintenance`, `tests/session_commands/replay`, `tests/session_maintenance/replay`, `odin/runhost`, and `odin/cmd/noko`.
2. **Lean proofs** grep-checked for `sorry|admit|native_decide|^axiom` and verified with `.raven/raven lean prove` on `tests/session_commands/SessionCommands.lean` and `tests/session_maintenance/Maintenance.lean`.
3. **Quint model checks, replay, and negative controls** with fixed `--seed=12345` for both `tests/session_commands/session_commands.qnt` and `tests/session_maintenance/session_maintenance.qnt`, replaying all named witnesses plus 50 seeded random traces through production Odin, and confirming exit `1` plus `STATE_MISMATCH` for every mutant (`retirement`, `stale_revision`, `stale`, `marker`, `sqlite_fence`).
4. **Native unit tests in `-o:none` and `-o:speed`** with `-vet -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` covering `odin/sessioncli` (7 tests), `odin/sessionmaintenance` (3 tests), `odin/runhost/session_recovery_darwin_test.odin`, and the new SQLite reconcile tests in `odin/runhost/session_maintenance_darwin_test.odin`.
5. **Real CLI acceptance and deterministic fake-agent journeys in `-o:none` and `-o:speed`** against isolated synthetic private fixtures beneath `TMPDIR`, with zero real profiles, zero real agents, and zero network access. Run `tests/session_commands/check.py`, `tests/session_commands/parity.py`, `tests/session_commands/journeys.py` (multi-step resume, retry-failed-step, max-steps, exact acknowledge-interrupted, cancel-interrupted, continue append/dedup/conflict/1 MiB padded JSON, rerun fresh and preserve-history with lineage verification, explicit `--store` and `--profile-dir`/`--profile` locators, and Hako SQLite `session reconcile` with stale fence and lock refusal), and `tests/session_maintenance/check.py` (confirming native `--profile-dir` reconciliation and pruning remain intact).

## Explicit limitations and scope boundaries

State remaining gaps explicitly rather than claiming silent parity.

* Live cross-workflow remote callees, remote/network execution providers, and Turso backends are out of scope and fail closed with explicit refusal diagnostics.
* Native `--store` and `--profile-dir` stores contain `runhost` journals and receipts rather than full Rust `StepExecution` JSON rows. Native `step-runs` and `progress` expose only confirmed native evidence and never synthesize missing timestamps, token counts, or outputs.
* Fanout descendant cancellation and claim fencing execute against `workflow_claim_protocol`, `workflow_session_claims`, `workflow_local_fanout_waves`, and nested invocation journal tables when those tables exist in the Hako SQLite schema, and never invent or auto-migrate missing tables.
