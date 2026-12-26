# Legacy specialist execute and serve compatibility

Revised design by Neon for `noko specialist execute` and `noko specialist serve` based on candidate `87cbcbec` with Hako SQLite `f25e9017`, `odin-graphql` `fe4816fa` and Miko `feda8335`. Independent Neon design review is required before implementation starts. Implementation stays strictly within the allowed specialist, CLI, host and test paths, and restores `mise.toml` to the exact inherited `verify:specialist-lifecycle` definition with no duplicate task.

## Scope and historical sources

This design completes the remaining `Cli.specialist.execute` and `Cli.specialist.serve` lifecycle behavior on top of the existing `submit`, `status`, `cancel`, `smoke` and `reconcile` implementation documented in [noko-cli-specialist-lifecycle.md](noko-cli-specialist-lifecycle.md). Historical behavior is drawn from commit `a5e62e1a` across `src/commands/work/specialist.rs`, `src/commands/work/specialist/execution.rs`, `src/commands/work/specialist/serve.rs` and `crates/core/noko-specialist/src/{store,dispatch,lease,status_reply}.rs`, plus the historical integration tests for `execution_cases`, serve readiness, lease ownership, cancellation and loopback transport validation.

All storage uses Hako SQLite with zero Turso dependency. All agent execution flows through `odin/flowrun` -> `odin/adapter` -> `vendor/miko` with zero raw shell launchers, zero direct provider SDKs and zero ambient credential or executable lookups.

Explicit limitations of this bounded offline port are declared here rather than hidden. Live HTTPS remote providers and Wrike transport are outside this bounded port and are explicitly refused before any store write or network call. Continuous serve without `--once` was added later, see [noko-specialist-serve.md](noko-specialist-serve.md).

## Package boundaries and readability

Existing package boundaries remain strict and enforced by `.agents/skills/odin-package-design/scripts/deps.py`.

1. `odin/specialist` holds pure typed state, dispatch claim, launch phase, finish admission, lease and reconciliation decisions. It imports only Odin core packages and forbids `odin/cmd`, `odin/catalog`, `odin/adapter` and `vendor/miko`.
2. `odin/specialistcli` holds pure CLI parsing, pre-I/O flag validation, usage text and canonical JSON helpers. It forbids `odin/cmd`, `odin/catalog`, `odin/adapter` and `vendor/miko`.
3. `odin/specialisthost` holds Hako SQLite persistence, private path walking, framed SHA-256 identity helpers and atomic `BEGIN IMMEDIATE` transactions. It requires `odin/specialist` and forbids `odin/cmd` and `vendor/miko`.
4. `odin/cmd/noko/main.odin` stays readable at its current routing boundary (`main.odin` lines 454-465). No hardcoded specialist flag branches are added to `main.odin`. Exact leaf routing continues through `specialistcli.leaf_of(args[2])` into `specialist_jobs_main(args[2:])`.
5. `odin/cmd/noko/specialist_jobs_darwin.odin` keeps `submit`, `status`, `cancel`, `smoke`, `reconcile` and shared private helpers (`job_error`, `job_status_text`, `job_reply`, `job_roots_apart`, `job_admit_workflow`), delegating `.Execute` and `.Serve` to `odin/cmd/noko/specialist_exec_darwin.odin`.
6. `odin/cmd/noko/specialist_exec_darwin.odin` owns catalog re-admission, explicit `flowrun.Grant` construction and path validation, real `flowrun.run` / `flowrun.run_grant_step` execution with cancel-callback and timeout reaping, bounded `serve --once` orchestration and strict loopback `--transport-config` validation.

## Component 1 CLI contract in `odin/specialistcli/cli.odin`

Extend `Leaf` with `.Execute` (`"execute"`) and `.Serve` (`"serve"`). Update `takes_id` so `.Submit`, `.Status`, `.Cancel` and `.Execute` require exactly one positional ID while `.Smoke`, `.Reconcile` and `.Serve` forbid positional IDs.

Add bare boolean options that never consume a following token and reject attached `=` values with usage exit 2.

* `.Once` for `--once`
* `.Authorize_Launch` for `--authorize-launch`
* `.Trusted_Profile` for `--trusted-profile`

Add value options that require a nonempty value (separated or attached via `=`) and reject flag-like following tokens.

* `.Cursor` for `--cursor`
* `.Limit` for `--limit`
* `.Deadline_Ms` for `--deadline-ms`
* `.Mock_Scenario` for `--mock-scenario`
* `.Mock_Workflow` for `--mock-workflow`
* `.Transport_Config` for `--transport-config`
* `.Claude` for `--claude`
* `.Codex` for `--codex`
* `.Antigravity` for `--antigravity`
* `.Protocol` for `--protocol`
* `.Grant_Launcher` for `--grant-launcher`
* `.Executable` for `--executable`
* `.Home` for `--home`
* `.Scratch_Root` for `--scratch-root`
* `.Model` for `--model`
* `.Grant_Model` for `--grant-model`
* `.Node` for `--node`

Allowed option sets per new leaf follow strict membership checks before any I/O.

* `.Execute` permits `--state-root`, `--catalog-root`, `--working-dir`, `--deadline-ms` and the explicit launch grant options.
* `.Serve` permits `--state-root`, `--catalog-root`, `--working-dir`, `--once`, `--cursor`, `--limit`, `--deadline-ms`, `--mock-scenario`, `--mock-workflow`, `--transport-config`, `--workflow`, `--specialist-config`, `--variables` and the explicit launch grant options.
* All other leaves reject the new options with exit 2. Reconcile selector groups remain rejected on `.Execute` and `.Serve` with exit 2.

Pre-I/O validation in `specialistcli.parse` rejects every invalid combination with exit 2 and empty stdout.

1. `--mock-workflow` requires `--mock-scenario`.
2. `--deadline-ms`, when present, must be a base-10 integer in `1..MAX_DEADLINE_MS` (`86_399_000`, defined as a named constant in `odin/specialistcli` matching `flowrun.MAX_DEADLINE_MS` without importing `odin/flowrun`). Zero, negative, non-numeric or out-of-range values exit 2 with empty stdout.
3. Any launch grant option requires bare `--authorize-launch` and exactly one complete route set with no foreign or duplicate grant flags.
   * Claude route requires `--claude` and `--home`, with optional `--model`.
   * Codex route requires `--codex`, bare `--trusted-profile`, `--home`, `--model` and `--node`.
   * Antigravity route requires `--antigravity`, `--scratch-root`, `--model` and `--node`.
   * Protocol route requires `--protocol`, `--grant-launcher`, `--executable`, `--scratch-root`, `--model`, `--grant-model` and `--node`.
4. On `.Serve`, `--workflow` and `--specialist-config` must be paired if either is present. Routing overrides (`--workflow`, `--specialist-config`, `--variables`) cannot be combined with `--mock-scenario`.
5. Sole `-h` or `--help` after `execute` or `serve` exits 0 with leaf usage text.

## Component 2 Pure lifecycle decisions in `odin/specialist/specialist.odin`

Add typed domain enums and pure decision procedures using names free of Odin and Quint reserved words.

* `Dispatch_State` enum with `.Prepared`, `.Running`, `.Completed` and `.Recovery_Required`, backed by `DISPATCH_STATE_NAMES`, `dispatch_state_name` and `parse_dispatch_state`.
* `Launch_Phase` enum with `.Preflighted`, `.Launch_Authorized`, `.Monitor_Bound` and `.Node_Started`, backed by `launch_phase_rank` (mapping to `0..3`) and `launch_phase_next(current, next: Launch_Phase) -> bool` requiring exact `+1` progression.
* `Dispatch_Claim_Facts` struct (`task_state: Task_State`, `has_owner: bool`, `owner_matches: bool`, `has_dispatch: bool`, `dispatch_state: Dispatch_State`, `dispatch_task_matches: bool`, `child_matches: bool`) and `dispatch_claim_admit(facts: Dispatch_Claim_Facts) -> bool`. Admission holds only when `task_state == .Queued`, owner is absent or matches `"specialist-runner"`, and any existing dispatch row is `.Prepared` for the same task and child session ID. Any already-started, completed, recovery-required, cancelled or foreign-owned state is refused.
* `finish_admit(task_state: Task_State, owner_matches, version_matches, dispatch_running: bool) -> bool`. Admission holds only when `task_state == .Running`, `owner_matches`, `version_matches` and `dispatch_running` are all true. Any concurrent cancellation or version change invalidates `finish_admit`.
* `lease_acquire_admit(has_holder, expired: bool, generation: i64) -> (next_generation: i64, ok: bool)`. Admission holds when no holder is active or the prior lease is expired (`stale_after < now`) and `next_version(generation)` does not overflow `i64`.
* `lease_hold_admit(holder_matches, generation_matches: bool) -> bool` for renewal and release checks.

## Component 3 SQLite persistence in `odin/specialisthost/store_darwin.odin`

Preserve Hako SQLite ownership, private `0700` directory walking, `O_NOFOLLOW` regular file verification, `APPLICATION_ID` checks and `BEGIN IMMEDIATE` transactions with checked row counts and rollback on every error. Keep `vendor/miko` and `odin/cmd` out of `odin/specialisthost`.

Extend `SCHEMA` with two additive tables from historical `status_reply.rs` and `lease.rs` while preserving backward compatibility with existing 6-table specialist stores created by earlier `submit` or `smoke` runs.

* `specialist_provider_cursors (provider TEXT PRIMARY KEY, cursor TEXT NOT NULL)`
* `specialist_service_leases (name TEXT PRIMARY KEY, holder TEXT, generation INTEGER NOT NULL, stale_after TEXT NOT NULL)`

Keep `CORE_TABLE_COUNT :: 6` for the six core tables and define `EXTENSION_TABLES` for the two additive tables using `CREATE TABLE IF NOT EXISTS`. In `admit_schema`, a fresh `.Create` initializes all 8 tables and triggers in one `BEGIN IMMEDIATE` transaction and sets `PRAGMA application_id=1313756243`. For an existing database with `APPLICATION_ID`, `admit_schema` verifies all 6 core tables are present (returning `.Foreign_Store` if any core table is missing). On `.Read` access, an existing 6-table store is admitted without writing. On `.Write` or `.Create` access, if either additive table is absent, `admit_schema` atomically runs the `CREATE TABLE IF NOT EXISTS` statements for `specialist_provider_cursors` and `specialist_service_leases` inside one `BEGIN IMMEDIATE` transaction (rolling back on error) and confirms both additive tables exist before returning `.Ok`.

Add `deterministic_id(parts: []string, allocator)` using framed SHA-256 (each part prefixed by its big-endian `u64` byte length, encoded as lowercase hex) matching historical `status_reply::deterministic_id`. Child session IDs use `"specialist-"` plus `deterministic_id({dispatch_id})`. Mock cursor keys use `deterministic_id({provider, canonical_scenario_path})`.

Add typed host operations with explicit caller-owned allocation cleanup and no locks held while a child process runs.

1. `start_dispatch(store: ^Store, dispatch_id: string) -> (Dispatch_Start, Status)`. Inside one `BEGIN IMMEDIATE` transaction, reads the task, optional existing dispatch row, continuation payload and optional `specialist_task_catalog_bindings` row. Evaluates `sp.dispatch_claim_admit`. Inserts a new `prepared` dispatch at phase `0` if absent while verifying `dispatch_id` and `child_session_id` uniqueness. Claims owner `"specialist-runner"` if unowned (`version + 1`), moves task from `queued` to `running` (`version + 1`) and advances `launch_phase` sequentially `0 -> 1 -> 2 -> 3` via `sp.launch_phase_next` (setting dispatch `state = 'running'` at phase `3`). Commits and releases the database lock before any workflow runs.
2. `finish_dispatch(store: ^Store, dispatch_id, task_id: string, expected_version: i64, succeeded: bool) -> Status`. Inside one `BEGIN IMMEDIATE` transaction, re-reads task state, owner, version and dispatch state, then checks `sp.finish_admit`. If refused, rolls back and returns `.Version_Conflict` or `.Invalid_Transition` with zero writes. If admitted, checks `sp.next_version(expected_version)` and atomically updates `specialist_tasks` to `completed` (on success) or `failed` (on failure) and `specialist_dispatches` to `completed` or `recovery_required`, verifying exactly 1 modified row for each update.
3. `fence_cancelled_dispatch(store: ^Store, dispatch_id, task_id: string) -> Status`. Inside one `BEGIN IMMEDIATE` transaction, verifies the task is in `cancel_requested` and updates the `running` dispatch to `recovery_required` without altering task state or version.
4. `is_cancel_requested(store: ^Store, task_id: string) -> (bool, Status)`. Non-mutating read called strictly from the coordinator thread `Host.cancelled` callback to observe committed external cancellation.
5. `get_cursor(store: ^Store, provider_key: string) -> (cursor: string, found: bool, status: Status)` and `ingest_mock_event(store: ^Store, task_id, principal, event_id, payload, provider_key, cursor: string) -> (created: bool, status: Status)`. Atomically ingests the task using `sp.intake_decide`, inserts or verifies the identical continuation row and upserts `specialist_provider_cursors` in one transaction.
6. `select_mock_dispatchable(store: ^Store, task_id, principal, event_id: string) -> (dispatch_id: string, eligible: bool, status: Status)` and `deliver_mock_outbox(store: ^Store, task_id: string) -> (delivered: [dynamic]string, status: Status)` for bounded mock dispatch and ordered outbox delivery.
7. `acquire_lease(store: ^Store, name, holder: string, ttl_seconds: i64) -> (Lease, Status)`, `renew_lease(store: ^Store, name, holder: string, generation, ttl_seconds: i64) -> Status` and `release_lease(store: ^Store, name, holder: string, generation: i64) -> Status`. Enforces the 5-second `"noko-specialist"` service lease with `sp.lease_acquire_admit` and `sp.lease_hold_admit`.
8. `recover_orphans(store: ^Store) -> (recovered: i64, status: Status)`. Called only after exclusive lease acquisition on service start to move proven orphan `running` dispatches to `recovery_required`, never inferring child death from elapsed time alone.

Add `.Lease_Held` and `.Invalid_Launch_Phase` to `host.Status` and map them to safe `specialist:` diagnostics in `job_status_text`.

## Component 4 Execution and bounded serve in `odin/cmd/noko/specialist_exec_darwin.odin`

### Catalog re-admission and workflow compilation

Before acquiring the launch transaction, preflight the working directory, variables JSON object, catalog admission and launch grant.

* When a `specialist_task_catalog_bindings` row exists for the task, re-open the stored `catalog_config_root` and `catalog_store_root` even if `--working-dir` changed. Verify private ownership and disjointness from `job_root` via `job_roots_apart`.
* When no binding row exists (unsubmitted mock event), resolve `workflow` from the event payload or, when payload is empty or null, from `--mock-workflow`. For mock scenarios, preflight workflow presence across every event in the selected scenario slice before any `ingest_mock_event` or cursor write so missing workflows fail with `specialist request requires workflow`, exit 1 and zero store mutations. Resolve against the command's `--catalog-root` (default `state` under `--working-dir`) and `.noko/config`, checking `job_roots_apart`.
* Use only public `odin/catalog` procedures (`catalog.open_reader`, `catalog.enumerate_active`, `catalog.open(.Existing)`, `catalog.select_durable`, `catalog.durable_check`, `catalog.durable_release`). When a binding row exists, require the selected `authority`, `revision` and `instance` digests to match the persisted binding exactly.
* Compile the verified definition bytes with `flowrun.plan_compile` and release the plan on every exit path with `flowrun.plan_release`.

### Explicit launch grants and real Miko execution

Construct `flowrun.Grant` solely from CLI grant flags with `working_dir` set to the resolved absolute `--working-dir`. Never read grant fields from `--specialist-config`, workflow definitions, variables or environment variables.

* Inspect the compiled `flowrun.Plan` for `.Agent` nodes. Workflows with zero `.Agent` nodes run without `--authorize-launch`. Workflows with one or more `.Agent` nodes refuse with exit 1 and zero database writes when no valid launch grant is supplied.
* Before launch, verify every grant executable, home and scratch-root path is absolute, contains no symlinks, is caller-owned (`st_uid == geteuid()`), has private permissions (no group or world write on executables, exact `0700` mode on home and scratch directories) and is disjoint from `--working-dir`, catalog roots and `job_root`.
* Verify `flowrun.grant_valid(&grant)`. For standalone routes (`.Codex`, `.Antigravity` and protocol routes), verify `flowrun.standalone_admit(&grant, agent_nodes)` against all `.Agent` node IDs in the compiled plan.
* After `host.start_dispatch` commits `running`, execute the compiled plan through `flowrun.run` using a Darwin `flowrun.Host` that reuses `flowrun.start_agent_worker` and `flowrun.join_agent_worker` (driving `flowrun.run_grant_step` -> `odin/adapter` -> `vendor/miko`).
* Configure `flowrun.Run_Config.deadline_ms` from `--deadline-ms` when supplied, defaulting to `flowrun.DEFAULT_DEADLINE_MS` (`300_000` ms), so hung turns time out cleanly within the caller's bounded deadline.
* Keep every `host.Store` call (`host.is_cancel_requested` and `host.renew_lease`) strictly on the coordinator thread inside `Host.cancelled` (polled on the 20 ms `flowrun.POLL_MS` cadence), never on worker threads. When `Host.cancelled` observes OS signals (`flowrun.darwin_cancelled(nil)`) or committed SQLite cancellation (`host.is_cancel_requested`), it returns `true` and `flowrun.run` calls `signal_stop(rn)`. The worker thread's `agent.Cancel` callback reads only the atomic `flowrun.job_stop_requested(job) || flowrun.darwin_cancelled(nil)` (as wired by `flowrun.start_agent_worker`) with zero SQLite access and zero `context.temp_allocator` sharing. When running inside `serve --once`, the coordinator thread also renews the 5-second service lease inside `Host.cancelled` during long turns.
* On cancellation or timeout, Miko stops and reaps the child process and `Host.join` joins the worker thread before returning. Never signal a persisted PID.
* After `Host.join`, if store cancellation was observed, call `host.fence_cancelled_dispatch` so the task stays `cancel_requested` and the dispatch is marked `recovery_required`, then exit 1. Otherwise call `host.finish_dispatch` with the exact `running_version` returned by `start_dispatch`. Only after `finish_dispatch` commits `.Ok` on a successful run does `execute` write `{"dispatchId":...,"state":"completed","taskId":...,"workingDir":...}` and exit 0.

### Bounded `serve --once` and strict loopback transport validation

* A mock scenario requires `--once`: without it, refuse with `mock transport requires --once`, exit 1 and zero store writes. A bare `serve` keeps running as described in [noko-specialist-serve.md](noko-specialist-serve.md).
* When `--transport-config` is supplied, validate the file completely before any store write or HTTP request.
  * Refuse unreadable or malformed JSON and refuse any non-null `wrike` section. Ignore other unknown JSON fields.
  * Require `matrix.homeserver` to use the `http://` scheme with numeric loopback host `127.0.0.1` or `[::1]` and explicit port `1..65535`, with no userinfo, query or fragment. Refuse `https://`, hostnames including `localhost` and every non-loopback address.
  * Require trimmed nonempty `matrix.accountId`, `matrix.localUserId` and `matrix.roomId`, reporting `Matrix transport requires accountId, localUserId, and roomId` when missing or blank.
  * Require nonempty `matrix.fixtureAccessToken` and refuse `matrix.accessTokenEnvironment` in all modes. Redact `fixtureAccessToken` from every diagnostic and output.
* Acquire the 5-second `"noko-specialist"` service lease with a unique holder identifier before running pass work and release it via `defer`. Contention with an unexpired lease exits 1 with zero mutations. After acquiring the lease, call `host.recover_orphans`.
* Empty store pass (`serve --once` with no scenario or transport) returns `{"acceptedInbound":[],"continuations":[],"deliveries":[],"executed":[],"mode":"durable_supervised_lanes"}`.
* Mock scenario pass validates `--limit` in `1..200` (omitted means all), canonicalizes the scenario file, resolves `--cursor` or stored cursor by `deterministic_id({provider, canonical_path})`, rejects unknown cursors with `cursor not found in mock scenario` before writes, selects the slice strictly after the cursor up to `limit`, preflights workflow presence (from each event payload or `--mock-workflow`) across the entire selected slice before any `ingest_mock_event` or cursor write so missing workflows fail with zero store mutations, then ingests the selected events, dispatches up to `limit` eligible queued events through the cursor (re-admitting workflows through `odin/catalog` and executing via `flowrun`), marks delivered outbox rows and returns `mode`, `continuations`, `acceptedInbound`, `executed` and `deliveries`.

## Implementation notes for the final review

These points go beyond the reviewed text above and need the final reviewer's judgement.

* Orphan proof. Each run holds an exclusive `flock` on a private file under the job root. `recover_orphans(store, root)` moves a `running` dispatch only when that lock is free, so a live `execute` is never recovered. A second launch of a locked dispatch is refused.
* `serve --once` without a mock scenario also runs queued tasks whose stored payload names a workflow, as the historical one pass did. All of them are preflighted before the first write. A preflight keeps no plan: it keeps a digest of the stored task, payload, binding and admitted selection. Each job is prepared again just before its claim and is claimed only if that digest is unchanged, so one plan is held at a time. In a pass without Matrix a changed job ends the pass; a Matrix pass leaves it queued, runs the others and reports it. A one shot pass enumerates the catalog once for each workflow and afterwards checks the remembered head, publication rule, authority and digests. A signal that arrives while a job is prepared, up to the claim under the run lock, leaves that job queued and ends the list; the command reports `serve interrupted`. A store or lease failure, a fatal second preparation or lack of memory ends a Matrix pass with no settlement, renewal or delivery; a failed workflow or a skipped job does not. What one job reads and runs with is released before the next.
* The loopback rule for `--transport-config` holds only with a mock scenario. Without one the file configures Matrix over HTTPS, see [noko-matrix.md](noko-matrix.md) (implemented, not yet verified).
* `noko-local-v1` has no variable substitution. Stored `variables` and `specialistConfig` are validated and kept but the workflow does not receive them.
* Cancelled tasks that never started are settled into `cancelled` by `serve` and a bare `reconcile`, see [noko-specialist-serve.md](noko-specialist-serve.md).

## Formal verification and negative control

### Lean proofs in `odin/specialist/proofs/Specialist.lean`

Preserve all three existing theorems (`cancel_consumes_eligibility`, `settled_is_stable`, `at_most_one_effect`). Extend the file with typed `DispatchState`, `LaunchPhase`, `launchAdmit`, `launchStep`, `finishAdmit` and `finishStep`, proving two additional theorems with zero `sorry`, `admit`, `native_decide` or new axioms.

1. `launch_consumes_eligibility` proving that once `launchStep` transitions a queued task to running, `launchAdmit` is `false` so launch eligibility is consumed.
2. `stale_finish_rejected_after_cancel` proving that after `cancelStep` transitions a running task to `cancelRequested` and increments version, `finishAdmit` with the pre-cancel version is `false` and `finishStep` leaves task state and version unchanged.

Print and audit axioms for all five theorems in the verification gate. Lean covers pure state decisions only. SQLite atomicity, `i64` bounds and OS child reaping are verified by native and process tests.

### Quint model and production replay

Extend `odin/specialist/model.qnt` and `odin/specialist/replay/main.odin` while preserving all five existing witnesses (`intake_run`, `racing_run`, `missing_run`, `replay_run`, `cancelled_run`), the existing invariant `inv` and all four existing mutants (`intake`, `cancel`, `version`, `receipt`).

* Add `owner`, `dispatchState` and `launchPhase` to `Task` in `model.qnt`, plus `launchJob(j)` and `finishJob(j, v, succeeded)` actions using fixed seed `12345`.
* Add two deterministic witnesses (`launch_finish_run` covering launch, duplicate launch refusal and finish, and `cancel_race_run` covering launch, concurrent cancel and stale finish refusal).
* Extend `replay/main.odin` to drive the new actions through the public production procedures `sp.dispatch_claim_admit`, `sp.launch_phase_next` and `sp.finish_admit`, comparing every observable from `init` onward.
* Add targeted mutant `SPECIALIST_MUTANT=stale_finish` that bypasses the version and running-state guard in `finish_admit` and assert it fails with `STATE_MISMATCH` on `cancel_race_run`.

## Regression checks and `verify:specialist-lifecycle` gate

Consolidate on the existing `verify:specialist-lifecycle` gate only. Drop the mistakenly introduced duplicate `verify:legacy-specialist` task and its reference in `tasks.test.depends`. Restore `[tasks."verify:specialist-lifecycle"]` in `mise.toml` to the exact inherited TOML definition so `mise.toml` matches the inherited baseline byte-for-byte and reaches `verify:specialist-lifecycle` exactly once through `tasks.test.depends`.

* `description = "Verify the specialist job lifecycle: package boundaries, Lean, Quint replay with targeted mutants, checked and speed native tests and real noko CLIs over private stores, including execute and serve"`
* `depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:http-tls"]`
* `shell = ".raven/raven builds run -- sh -e -c"`
* `run` block executing `set -eu` and `python -B tests/specialist_lifecycle/check.py`

Do not duplicate slow gates as dependencies of `verify:specialist-lifecycle`. Use `scripts/noko_artifact.py` only if the exact `-o:speed` build recipe matches an active artifact session.

Retain the expanded `tests/specialist_lifecycle/check.py` program (updating its header comment to reference only `verify:specialist-lifecycle`) so every run executes in private isolated directories under `RAVEN_RUN_DIR` with zero access to real user profiles, network endpoints or real agents, and explicitly demonstrates both `execute` and `serve` activation.

1. Package import boundary checks via `deps.py` confirming `odin/specialist` and `odin/specialistcli` exclude host, catalog, adapter and Miko, and `odin/specialisthost` requires `odin/specialist` while excluding `odin/cmd` and `vendor/miko`.
2. Lean proof check and axiom audit covering all five theorems.
3. Native `odin test` for `odin/specialist` and `odin/specialistcli` in both `-o:none` and `-o:speed` with `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true` and updated exact test counts matching genuine new unit tests.
4. Quint check, invariant run (`--seed=12345`), all seven deterministic witness replays and all five mutant negative controls including `stale_finish`.
5. Real `noko` CLI execution in both `-o:none` and `-o:speed` covering all existing `cli_cases` and `execution_cases`, demonstrating real `execute` and `serve` activation, plus offline fixture cases for deterministic Miko agent-grant execution (and refusal without grant), blocked-turn cancel and short `--deadline-ms` timeout child reaping with zero surviving child PIDs, existing 6-table store compatibility, service lease contention and release, and strict loopback `--transport-config` refusal with zero store writes and redacted tokens.
6. Related regression gates `verify:specialist-catalog`, `verify:topic-delegation` and `test:flowrun` remain intact for verification and coordinator integration.
