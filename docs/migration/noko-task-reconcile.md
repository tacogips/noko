# Local task reconciliation

First design for the integrated tree at `87cbcbec`. Independent Neon approval
is pending. Only Neon may revise this design. No implementation or checks yet.

## CLI contract

Follow `a5e62e1a` in `src/commands/work/task.rs`, `task/local.rs` and
`src/composition/{env,config,session_store}.rs`. Route only the exact
`reconcile` verb through the existing Darwin `task_main`. Keep help offline.
Preserve all other routes, including takeover, transfer and the separate
GraphQL answerTask adapter.

```text
noko task reconcile --expired-leases [--dry-run]
```

Accept the two switches in either order. Repeats have set semantics.
Reject positional IDs, values, unknown options, scope, working directory,
output and sink with usage exit 2 before store access. Preserve the missing
sink value diagnostic. After runtime configuration admission, missing
`--expired-leases` prints `--expired-leases is required` on stderr and exits 1.

Use the CLI runtime profile. Require valid absolute HOME. Resolve
`noko/config.toml` under XDG_CONFIG_HOME or the default `$HOME/.config`.
Apply historical private file and TOML admission. Invalid configuration or
locator exits 2 without fallback. Use the admitted absolute `[paths].database`
or its default `$HOME/.noko/nokoapp/sessions/runtime-message-log.sqlite`.
The Rust task path reads runtime_config directly. Neither an instance
active-profile marker nor a task `--profile` or `--store` selects this file.
Never search sibling stores or substitute the takeover ledger.

## Selection and authority

Follow `noko-work/src/workstore/{mod,orphan}.rs` at the same revision.
Open strictly read-only first. Admit work generations 13, 14 and 15.
A missing database or absent work_leases table in a compatible database
returns an empty list. Unsafe paths, incompatible schema, corruption and
read errors fail. Never create a missing database.

Capture one UTC instant. Select session IDs from active work_leases where
SQLite `julianday(expires_at) < julianday(bound_now)`, ordered by session_id.
Equality and SQL NULL comparisons select nothing. Copy IDs before closing
the reader. Dry-run returns exactly this list even if later fencing would
fail. Dry-run and empty scans acquire no writer and change no files.

For a nonempty apply, bind the same private directory and database identity.
Use the real runstore owner and pinned Hako SQLite as in
`runhost/task_handover_darwin.odin`. Recheck ownership before commit.
Use the historical writer admission and one immediate transaction for the
ordered batch. Revalidate each session under the lock at the original time.
Do not expand the batch or silently skip a lost race.

**Invariant.** Every committed repair has an active strictly expired lease,
a matching live attempt and a verified session eligible for owner loss.
The new task fence strictly exceeds both prior fence values.
Failure before commit leaves the entire batch unchanged.

1. Join the session to its prepared or running attempt, task and active
   lease. Parse RFC3339 expiry and require it strictly before the observation.
   Check task and attempt payloads against IDs, session, task relation,
   version, task fence, states and launch phase. Require launch metadata.
   Neither process absence nor elapsed run time grants authority.
2. Load and verify the stored session including execution integrity.
   Reject terminal sessions, future updates and pending cancellation or
   handover. Never acknowledge a request or consume a handover. The CLI
   calls `fence_orphan`, separate from `reconcile_expired_owner`.
3. Set the task fence to `max(task fence, lease fence) + 1` and increment
   version once. Reject negative counters and overflow including SQLite
   signed range. Preserve task state. Set the attempt to terminal, launch
   phase to fenced, launch update time to now and supersededByFence to the
   new fence. Fence the lease at its original number and clear its digest.
4. Save the session as failed with unknown reason `leaseLost` at now.
   Release reserved and active workflow claims. Follow noko-store-sqlite
   `end_descendants_after_owner_loss` through admitted fanout descendants.
   Cancel nonterminal children, release their claims, retain terminal
   snapshots, unsettled proofs and invocation journal. Project the parent
   outcome from the failed snapshot with execution costs and empty gates.
5. Keep indexed columns and payloads consistent. Require one affected row
   for each guarded task version, live attempt and active lease fence update.
   Insert exactly one `evidence-<attempt_id>-owner-loss` bound to task and
   session with kind `ownerLoss`, attemptId, previousFence from the lease,
   fence, expiredAt and observedAt in UTC with milliseconds and Z.
   A collision or any dependent write failure aborts all repairs.

Return compact JSON of the selected session strings with correct escaping
and one LF on stdout, exit 0. Publish only after successful scan or commit.
Store and transition errors exit 1 with the cause on stderr and no success
array. Preserve distinctions such as `live leased attempt not found`,
`lease has not expired` and `session cannot be fenced`. A failed reply
after commit cannot undo it. A fresh invocation rescans and returns `[]`
when nothing else expired. No launch, remote call, automatic retry or
new cancellation switch. Interruption before commit must leave no partial
repair.

## Boundaries and acceptance

Keep the typed decision in `odin/taskreconcile` independent of SQLite,
GraphQL, OS and provider imports. Reuse compatible taskattempt types without
changing its live lease rules. Keep parsing in workcli and compose Darwin
I/O in the task host. Keep handles private, owner address stable and token
live through commit or rollback. Borrow argv for the call, copy SQLite row
data into caller-owned storage and defer cleanup on every exit. Allocation
failure must abort safely. Check imports from an external replay consumer.

* Prove in Lean that the decision permits fencing only with every guard,
  computes the checked strict upper fence and single version increment,
  and cannot repair the resulting fenced state again. Prove refusal and
  dry-run preserve state and valid inputs progress. No proof holes or new
  axioms. SQL atomicity and clock parsing require separate native checks.
* Model scan, preview, renewal, cancellation, apply, rollback and retry in
  Quint. Record operation and inputs from init onward. Replay deterministic
  witnesses through the public Odin decision, comparing all observables
  after every step. Require a compiled mutant that ignores cancellation
  to fail at the predicted transition. Reject build failures as evidence.
* Extend the cases in Rust `tests/integration/cli_work_task.rs` and
  `noko-work/tests/{orphan_fence,start_admission}.rs`. Run the real CLI in
  separate processes with isolated HOME, XDG and synthetic private databases
  under the AGENTS build root. Check default and overridden paths with a
  decoy store, invalid config, help, argument errors, missing and incompatible
  stores, exact streams and exits. Snapshot files across preview and empty
  scans. Vary IDs, insertion order, escaping, dates and counters.
* Mix expired prepared and running attempts with live, released, fenced and
  terminal controls. Pin equality, offsets, malformed dates, both fence
  orderings and maxima. For task fence 3 and lease 4 require fence 5,
  version 1 to 2 and unchanged running task. Reopen independently and
  inspect every affected record, child, claim, cost and evidence field.
  Reject old heartbeat authority. Restart and repeat without another write.
* Preview a blocked batch. Fail its second repair with pending cancellation,
  then separately with a real evidence insert trigger. Reopen and compare
  all rows to the original. Exercise acknowledgement then success, pending
  handover, mismatched payload, missing or terminal session, stale owner,
  renewal between scan and apply, interruption and lost reply after commit.
  Require unchanged unrelated rows and no leaked handles.
* Add `verify:task-reconcile` to the normal mise test aggregate. Preserve
  every existing task, assertion, proof, replay, mutant and package guard.
  Run checked and optimized native modes with bad memory fatal. Keep
  generated material under `.raven`. Verification owns the scoped diff
  checks and this gate plus `verify:task-attempts` and `verify:task-transfer`.
  Record final exit status and complete log path. The coordinator owns full
  integration. Neon checks product behavior, hardcoding, readability and
  proof and test integrity, reporting remaining gaps separately.
