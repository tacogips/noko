# Specialist cancel settlement and continuous serve

Slice `noko-specialist-serve`, base `a7b0d28`. Rust reference `3c7ee38`.
Status: implemented and type checked. No test, model, proof or process case has been run yet (build-free
phase). N06 and N23 stay unverified until `verify:specialist-serve` passes.

It covers two items of the remaining Rust migration:

* **N06** a task cancelled before it started ends as `cancelled`.
* **N23** `noko specialist serve` keeps running and picks up new jobs.

It extends [noko-legacy-specialist-compatibility.md](noko-legacy-specialist-compatibility.md)
and [noko-cli-specialist-lifecycle.md](noko-cli-specialist-lifecycle.md), which stay valid except where section 12 corrects them.

## 1. Verified gap

| Claim | Evidence at the base |
| --- | --- |
| `cancel` writes `cancel_requested` | `odin/specialisthost/store_darwin.odin:314` |
| Nothing writes `cancelled` | The name exists (`odin/specialist/specialist.odin:24`), but no statement in `odin/specialisthost` uses `.Cancelled`. `fence_cancelled_dispatch` (`lifecycle_darwin.odin:229`) needs a `running` dispatch and keeps `cancel_requested` |
| Such a task cannot be repaired by hand | `reconcile_dispatch` (`store_darwin.odin:373`) requires a linked dispatch in `recovery_required`. An unstarted task has none, so the answer is `not found` |
| `serve` is one pass | `odin/cmd/noko/specialist_exec_darwin.odin:608` refuses without `--once` (`serve requires --once`) |
| One bad queued job blocks a pass | `spec_queued_work` (`specialist_exec_darwin.odin:520`) preflights every job and returns the first refusal. Correct for `--once`, unusable for a service |

Corrections to the audit:

* It names `reconcile.rs` as the Rust source of N06. That file only fences stale deliveries.
  Settlement is in the `execute` closure of `live_service` (`serve.rs:377`): tasks in `cancel_requested`
  whose dispatch is missing or `prepared` become `cancelled`, and the `prepared` dispatch becomes `completed`.
* `transport/worker.rs` delivers outbox rows to Matrix and a tracker. With neither configured it skips every
  row, and so does the port. With a Matrix configuration, rows that name a room are delivered by
  [noko-matrix.md](noko-matrix.md) (N24, implemented, not yet verified). Every member of the room can start jobs, and
  agents have full access by default.

### Rust behaviour used here

| Topic | Rust |
| --- | --- |
| Look for work | every 100 ms, jobs in task id order, one at a time |
| Lease | `noko-specialist`, 5 s, renewed during idle time and during a job |
| Start | cwd check, `running` dispatches of dead processes to `recovery_required` |
| Stop on a signal | the running job is cancelled, the lease is released, the reply is `{"mode":"durable_supervised_lanes"}`, exit 0 |
| Mock scenario | needs `--once` |
| `--limit` | mock scenarios only |

## 2. User journey

```console
$ noko specialist serve --state-root jobs &          # stays in the foreground of its shell job
$ noko specialist submit a --workflow flow --specialist-config s.json --state-root jobs
$ noko specialist status a --state-root jobs          # completed, without starting anything by hand
$ noko specialist cancel b --state-root jobs          # b was queued: reply says cancel_requested
$ noko specialist status b --state-root jobs          # cancelled
$ kill -TERM %1                                       # serve prints {"mode":"durable_supervised_lanes"}, exit 0
```

Without a service, `noko specialist serve --once` or a bare `noko specialist reconcile` settles the cancelled task.

Messages of a running service go to stderr, one line each. The id is a JSON string, so an id cannot forge a line.

```text
specialist: job "a" failed: specialist workflow did not complete: timeout
specialist: job "a" cancelled
specialist: job "a" waits: specialist workflow requires --authorize-launch
specialist: more than 256 jobs wait, further ones are not listed
```

## 3. Invariants

1. **Settle only unstarted work.** `cancel_requested` becomes `cancelled` only if every dispatch of the task is
   `prepared` or there is none. A dispatch that ran stays with `reconcile`.
2. **Settle once.** One settlement adds exactly one version and one outbox event. A repeat changes nothing.
3. **Settled work never starts.** After settlement `dispatch_claim_admit` is false.
4. **No lost job.** The change mark of a pass is read *before* its first look. If the service is idle and the mark
   is unchanged, every queued job has been looked at: it ran or it is held.
5. **One job does not stop the service.** Failure, cancel, refusal and preflight errors end or hold that job only.
   Store failure and lost lease stop the service.
6. **A refused preflight writes nothing.** The job stays `queued`.
7. **The lease is held at all times**, idle or busy. A service whose lease was taken starts no further job. It is
   therefore renewed once more between the preflight, which can wait for a busy catalog, and the start. A
   renewal cannot close the pause after it, so every leased start also reads holder and generation in the
   transaction that claims the job. An explicit `execute` claims without a lease.
8. **Bounded memory.** Idle ticks, passes and polls during a job leave no memory behind.

## 4. Differences from Rust

| Point | Rust | Here | Why |
| --- | --- | --- | --- |
| A job fails or is cancelled during the run | service exits with `specialist serve failed: <redacted>` | reported, service continues | Any submitter could stop the service. The result is already stored, so nothing is lost |
| Workflow missing, revision changed or no launch grant | job is started and marked failed | job stays queued, reported once, retried every 30 s | Starting serve without a grant must not destroy queued work |
| Idle look | full query every 100 ms | `PRAGMA data_version` every 100 ms, query only after a commit by another connection or after 30 s | Same reaction time, no table scan and no write lock while idle |
| Lease renewal | every 250 ms | every 1 s (existing `LEASE_RENEW_MS`) | Each renewal is a durable write. Four renewals still fit into the 5 s term |
| Bare `reconcile` | fences deliveries only | also settles unstarted cancels, same output fields | A user without a service has a way to finish a cancel |
| `reconcile`, `serve --once` output | no field for settled cancels | same | Output fields stay equal |
| Busy workflow catalog | admission fails at once | tried again for up to 2 s (section 8.4) | The service admits a job right after its submit, which made a following submit fail |

`cancel` still replies `cancel_requested`, as in Rust. Settling inside `cancel` was rejected: it would change the
reply that scripts read, and `verify:specialist-lifecycle` asserts it.

## 5. Package boundaries

| Package | Gains | Must not import |
| --- | --- | --- |
| `odin/specialist` | settlement decision, service steps, table of held jobs. Pure, no allocation, no clock | host, cmd, catalog, adapter, vendor |
| `odin/specialisthost` | settlement transaction, next job, change mark | cmd, `vendor/miko` |
| `odin/cmd/noko` | the loop, messages, exit code | |

No change to `main.odin`, `odin/operator`, `odin/specialistcli`, `flowrun` or the stored schema. The state name
`cancelled` already exists. No connector code is needed. **Gekko gaps:** none, there is no UI.

## 6. `odin/specialist`

In `specialist.odin`, after `cancel_admit`:

```odin
// A cancel can be settled without evidence only while no dispatch has started.
cancel_settle_admit :: proc(state: Task_State, started: bool) -> bool {
	return state == .Cancel_Requested && !started
}
```

New file `service.odin`. This text passed `odin check -vet` as a package of its own.

```odin
SERVICE_TICK_MS :: 100      // the longest delay before a commit is noticed
SERVICE_RETRY_MS :: 30_000  // held jobs are tried again after this time

Service :: struct {
	started, passing, retrying: bool,
	settled:                    bool,
	change, settled_change:     i64,
	retry_ms, pass:             u64,
}

Service_Action :: enum { Wait, Begin, Continue }

// change is the store mark read before this step. A pass keeps the mark it began
// with, so a commit during the pass always causes another one.
service_step :: proc(s: ^Service, now_ms: u64, change: i64) -> Service_Action {
	if s.passing {return .Continue}
	retry := !s.started || (now_ms >= s.retry_ms && now_ms - s.retry_ms >= SERVICE_RETRY_MS)
	if !retry && change == s.change {return .Wait}
	if retry {s.retry_ms = now_ms}
	s.started, s.passing, s.retrying = true, true, retry
	s.change = change
	s.pass += 1
	return .Begin
}

service_pass_end :: proc(s: ^Service) { s.passing = false }

// True once for each mark: cancels are settled also in the middle of a pass.
service_settle_due :: proc(s: ^Service, change: i64) -> bool {
	if s.settled && s.settled_change == change {return false}
	s.settled, s.settled_change = true, change
	return true
}

HELD_MAX :: 256

// key is a digest of the dispatch id, reason a hash of the reported text.
Held :: struct { key: [32]u8, reason, pass: u64 }
Holds :: struct { items: [HELD_MAX]Held, count: int }
Hold_Result :: enum { Full, Known, New }

holds_skip  :: proc(h: ^Holds, key: [32]u8, pass: u64, retrying: bool) -> bool
holds_put   :: proc(h: ^Holds, key: [32]u8, reason, pass: u64) -> Hold_Result
holds_sweep :: proc(h: ^Holds, pass: u64)
```

* `holds_skip`: for a known key set `item.pass = pass` and return `!retrying`. Unknown key: false.
* `holds_put`: known key: store reason and pass, return `.Known` for the same reason and `.New` for another one.
  Unknown key: `.Full` at `HELD_MAX` without a change, else append and return `.New`.
* `holds_sweep`: compact in place, keeping entries with `item.pass == pass`. Entries of jobs that ran or were
  cancelled were not seen in the pass and disappear.

The retry clock is separate from the change mark on purpose. If a retry were only allowed while nothing changes, a
busy store would postpone held jobs forever.

## 7. `odin/specialisthost`

New file `service_darwin.odin`, package comment not repeated. All texts live in the temporary allocator.

```odin
// Moves cancelled tasks that never started to cancelled. Each task has its own
// transaction and its facts are read again under the write lock.
// limit bounds one call; a negative limit means no bound.
settle_cancelled :: proc(store: ^Store, limit: i64 = -1) -> (settled: i64, status: Status)

Queued_Job :: struct { task_id, dispatch_id: string }

// The first startable queued task after the given task id, in id order.
next_dispatchable :: proc(store: ^Store, after: string) -> (job: Queued_Job, found: bool, status: Status)

// Changes when another connection commits. Commits of this connection do not count.
change_mark :: proc(store: ^Store) -> (mark: i64, status: Status)
```

`settle_cancelled`:

1. `query_texts` with bound names from `sp.state_name(.Cancel_Requested)` and `sp.dispatch_state_name(.Prepared)`:

   ```sql
   SELECT t.task_id FROM specialist_tasks t WHERE t.state=?1 AND NOT EXISTS(
     SELECT 1 FROM specialist_dispatches d WHERE d.task_id=t.task_id AND d.state<>?2)
     AND t.version>=0 AND t.version<?4 ORDER BY t.task_id LIMIT ?3
   ```

   `?3` is `limit`; SQLite reads a negative LIMIT as no bound. `?4` is `max(i64)`: the listing leaves out exactly the
   versions that `sp.next_version` refuses. Otherwise such a row would take a place in every batch, the batch would
   count as not full, and the service would leave the rest of a backlog until another process commits. A row that is
   listed and then not admitted was moved by another process, whose commit changes the mark and brings the settlement
   back. No row means return `0, .Ok` without a write lock.
2. For each id call a private `settle_one(store, id) -> (bool, Status)`:
   `begin`, `task_read`, `SELECT count(*) FROM specialist_dispatches WHERE task_id=?1 AND state<>?2`,
   `sp.cancel_settle_admit(state, count > 0)`, `sp.next_version`.
   * Not admitted, or no next version: roll back with `finish(db, .Invalid_Transition)` and return `false, .Ok`.
     Another process was faster, or the counter is at its limit. Neither is an error of the caller.
   * Admitted: `UPDATE specialist_dispatches SET state='completed' WHERE task_id=?1 AND state='prepared'` (any row
     count, names bound), then `UPDATE specialist_tasks SET state=?3,version=?4,event_at=?5 WHERE task_id=?1 AND
     version=?2`, which must change exactly one row. The existing trigger adds the outbox event.
3. The first real error ends the loop and returns the count so far with that status. Settled tasks stay settled.

`next_dispatchable` uses `query` with two columns:

```sql
SELECT t.task_id,COALESCE(d.dispatch_id,t.task_id) FROM specialist_tasks t
LEFT JOIN specialist_dispatches d ON d.task_id=t.task_id
WHERE t.task_id>?1 AND t.state=?2 AND (t.owner IS NULL OR t.owner=?3) AND (d.state IS NULL OR d.state=?4)
AND EXISTS(SELECT 1 FROM specialist_continuations c WHERE c.task_id=t.task_id
  AND CASE WHEN json_valid(c.payload) THEN json_type(c.payload,'$.workflow')='text' ELSE 0 END)
ORDER BY t.task_id LIMIT 1
```

with `after`, `queued`, `sp.RUNNER_OWNER`, `prepared`. Task ids are never empty, so `""` starts a pass. Both
statements were tried on synthetic rows with Python's SQLite and returned the expected ids. One row per
call keeps memory constant and lets a job submitted behind the current one run in the same pass.

`change_mark` is `query(db, "PRAGMA data_version", 1)`; a missing row is `.Store_Failed`.

`list_dispatchable` stays as it is for `--once`.

## 8. `odin/cmd/noko`

### 8.1 `specialist_exec_darwin.odin`

* Change `@(private = "file")` to `@(private)` for exactly what the new file uses: `Spec_Context`, `Spec_Prepared`,
  `Spec_Lease`, `spec_lease_renew`, `spec_prepare`, `spec_run`, `SERVE_MODE`. No other file of the package uses the
  prefix `spec_`.
* `spec_run` returns a typed end next to the text, so that the service never compares messages:

  ```odin
  // How one dispatch ended. The zero value is the worst case.
  Spec_End :: enum {
  	Broken,    // the store failed or the lease is lost
  	Refused,   // nothing was started
  	Failed,
  	Cancelled,
  	Completed,
  }
  spec_run :: proc(...) -> (task_id: string, end: Spec_End, reason: string)
  ```

  | Exit in `spec_run` | End |
  | --- | --- |
  | run lock live or unusable | `.Refused` |
  | `start_dispatch` not `.Ok` | `.Broken` for `.Store_Failed` or `.Lease_Held`, else `.Refused` |
  | cancel state unreadable, before or after the finish | `.Broken`, nothing recorded, the dispatch stays running |
  | `store_lost` and no cancel requested | `.Broken`, nothing recorded, the dispatch stays running |
  | `finish_dispatch` refused and no cancel requested | `.Broken` for `.Store_Failed`, else `.Failed` |
  | `fence_cancelled_dispatch` not `.Ok` | `.Broken` for `.Store_Failed` or `runner.store_lost`, else `.Failed` |
  | cancel fenced | `.Broken` if `runner.store_lost`, else `.Cancelled` |
  | not succeeded | `.Failed` |
  | success | `.Completed`, empty reason |

  `specialisthost.settle_run` makes these decisions after the run. A dispatch left running is moved to
  `recovery_required` by the next start, because its run lock is then free; it is never run again by itself.

  The run lock is a private regular file of this user, opened without blocking. Any other leaf, a FIFO for one,
  refuses the dispatch, and orphan recovery then leaves that dispatch unchanged and ends the start with
  `unsafe state path`.

  Release compares the open file with the leaf and then unlinks the leaf in a second call. A leaf replaced before
  that comparison is left in place. A replacement between the two calls would be removed: the job directory must be
  private, and its users must not swap a held lock file during release.

  A lost lease sets `store_lost`, and a repeated `spec_lease_renew` within one second answers true because
  `renewed_ms` was already advanced. The loop must therefore trust `.Broken` and not ask again. Also move the
  assignment `lease.renewed_ms = now` behind a successful renewal, so that a failed one is never remembered as good.
* The callers `specialist_execute`, `spec_mock_pass` and `spec_queued_pass` ignore the end and keep their texts.
* `spec_cancelled` runs every 20 ms for up to 24 hours and each poll clones texts. Put
  `runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()` (import `base:runtime`) after the two early returns. It returns only
  a boolean, so nothing outlives the guard. `flowrun` itself does not use the temporary allocator.
* `specialist_serve`:
  1. Without `--once` only the mock scenario is refused: `mock transport requires --once`. Exit 1 before any write.
  2. All other checks stay, in the same order. A Matrix section was refused as not ported here; [noko-matrix.md](noko-matrix.md) (N24) replaces that rule.
  3. The preflight of queued work runs only for `--once`.
  4. After the lease, `recover_orphans` and `darwin_arm`: with `--once` and no mock call `host.settle_cancelled`
     and then `spec_queued_pass`. Without `--once` call `spec_service`.
  5. Continuous: a signal is the normal end. Release the lease, write `{"mode":"durable_supervised_lanes"}` and a
     newline, exit 0. The text `serve interrupted` stays for `--once`.
  6. With a reason: release, `job_error(reason)`, exit 1, empty stdout.

  Put the continuous reply in a small procedure next to the loop. The report for `--once` does not change.

**Matrix stop rule.** A pass of `serve --once` with Matrix preflights after intake, runs the jobs, settles, renews
and delivers. It ends at once, with no later claim, settlement, renewal, delivery or success line, when

* the lease could not be renewed, or a claim found another holder;
* a run ended `.Broken`: the store or the cancel state could not be read, even if a later renewal would succeed;
* the preflight ran out of memory, so that no job starts;
* the preflight could not check the state root or a launch grant path (`cannot check the launch grant path`): a
  call failed for a reason that proves nothing about the path. A missing, looping or too long grant path, a wrong
  owner or mode and an overlap with a work tree are proven, and refuse the job like any other refusal;
* the settlement after the jobs failed. The first job's reason is still the one reported.

A job that ran and failed is not broken: the pass settles, delivers once and returns the job's reason. A job that
the preflight refuses is left out and the others run. Lack of memory and an unchecked path are never treated as such
a refusal, and the continuous service stops with their reason.

### 8.2 New file `specialist_service_darwin.odin`

Header: `// The continuous form of noko specialist serve. See docs/migration/noko-specialist-serve.md.`

```odin
// Runs until a signal (empty reason) or until the store or the lease is lost.
// The returned reason is always static text, never a temporary one.
@(private)
spec_service :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease) -> string
```

Loop, one step per iteration:

```odin
service: sp.Service
holds: sp.Holds            // about 12 KiB on the stack
full_reported := false
settling := false          // more unstarted cancels may be left
cursor: string             // owned by context.allocator
defer delete(cursor)
for {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()   // frees everything of this iteration
	if flowrun.darwin_cancelled(nil) {return ""}
	if !spec_lease_renew(lease) {return job_status_text(.Lease_Held)}
	// The mark is read before looking. See invariant 4.
	mark, marked := host.change_mark(store)
	if marked != .Ok {return job_status_text(marked)}
	if sp.service_settle_due(&service, mark) {settling = true}
	if settling {
		count, settled := host.settle_cancelled(store, SETTLE_BATCH)
		if settled != .Ok {return job_status_text(settled)}
		settling = count == SETTLE_BATCH
		// A full batch goes back to the signal and lease checks first.
		if settling {continue}
	}
	switch sp.service_step(&service, flowrun.darwin_now_ms(nil), mark) {
	case .Wait:
		flowrun.darwin_wait(nil, sp.SERVICE_TICK_MS)
		continue
	case .Begin:
		delete(cursor)
		cursor = ""
	case .Continue:
	}
	job, found, looked := host.next_dispatchable(store, cursor)
	if looked != .Ok {return job_status_text(looked)}
	if !found {
		sp.holds_sweep(&holds, service.pass)
		sp.service_pass_end(&service)
		continue
	}
	moved, failed := strings.clone(job.task_id)
	if failed != nil {return "out of memory"}
	delete(cursor)
	cursor = moved
	key := host.request_hash("held", job.dispatch_id)
	if sp.holds_skip(&holds, key, service.pass, service.retrying) {continue}
	reason, broken := spec_service_job(ctx, store, lease, job.dispatch_id)
	if broken {return "specialist service lost its store or lease"}
	if reason == "" {continue}
	switch sp.holds_put(&holds, key, hash.fnv64a(transmute([]u8)reason), service.pass) {
	case .New:   spec_service_note(job.dispatch_id, "waits", reason)
	case .Known:
	case .Full:  // report once, using full_reported
	}
}
```

`SETTLE_BATCH :: 64`. Every settlement is a durable commit, so a large backlog in one call could outlast the 5 s lease and
would not notice a signal. `--once` and `reconcile` settle without a bound.

An empty cursor is a literal and not owned. Guard all deletes with `if len(cursor) > 0`; write the deferred one as
`defer if len(cursor) > 0 {delete(cursor)}`. `cursor` is a local, not a named result, so this defer is allowed.

```odin
// Preflights and runs one job. A returned reason means that it was not started.
@(private = "file")
spec_service_job :: proc(ctx: ^Spec_Context, store: ^host.Store, lease: ^Spec_Lease, dispatch_id: string) -> (held: string, broken: bool)
```

1. `host.dispatch_preview`. `.Store_Failed` is broken, any other status is a hold with `job_status_text`.
2. `spec_prepare(ctx, &preview, "")`. A reason is a hold. Nothing was written. `spec_prepare` has released the plan.
3. `defer flowrun.plan_release(&prepared.plan)` directly after a successful prepare. After a signal return `"", false`:
   the job stays queued. Then `spec_lease_renew(lease, true)`, which reads the store even
   within a second of the last renewal; if it fails return broken, because a preflight may take longer
   than the lease and another service may own the store by now. Then `spec_run`.
4. By end: `.Broken` returns broken. `.Refused` holds with the reason. `.Failed` notes `failed`, `.Cancelled` notes
   `cancelled`, `.Completed` is silent; these three return `"", false`.

`spec_service_note(id, verb, reason)` builds one line in the temporary allocator with `cli.write_string` for the id,
adds `: reason` when it is not empty and writes it with `pdfcli.write_all(.Err, ...)`. A failed write is ignored.

A job that loses a race against a concurrent `execute` or `cancel` is refused, reported once as waiting and swept in
the next pass.

### 8.3 `specialist_jobs_darwin.odin`

In the last case of `job_reconcile` call `host.settle_cancelled` before `host.fence`. An error is
`job_error(job_status_text(...))`. The reply does not change. The absent store path stays without a write.

### 8.4 Busy catalog

Added during implementation. The catalog takes its locks without waiting and answers `.Busy`. A running service
admits each job within 100 ms of its `submit`, so a second `submit` in a script often met that hold and failed with
`workflow selection failed`, and the service could likewise meet a submit and hold a good job for 30 s.
`job_admit_workflow` now tries up to 100 times, 20 ms apart, but only for `.Busy`. A missing workflow, a changed
revision and every other refusal are still final at once. This also covers `submit`, `execute` and `serve --once`.

## 9. Ownership and failure

| Thing | Owner and end |
| --- | --- |
| Store handle | `specialist_serve`, closed by its `defer`. Only the main thread uses it, also from `spec_cancelled` |
| Lease | `specialist_serve`, released once after the loop on every path. If another holder took it, release is refused and the reason of the loop is reported |
| Plan | `spec_service_job` |
| Cursor | `spec_service`, replaced after the clone succeeded |
| Temporary texts | the guard of the iteration. `ctx`, `holder` and argv values were allocated before the loop and survive it, therefore no `free_all` |
| Agent worker | unchanged: `flowrun.run` joins every worker before it returns |

| Event | Result |
| --- | --- |
| SIGINT, SIGTERM, SIGHUP while idle | noticed within 100 ms, exit 0 |
| The same during a preflight | noticed after it, at most about 2 s of waiting for the catalog plus the admission itself. The job stays queued, exit 0 |
| The same during a job | child stopped and reaped, task `failed`, dispatch `recovery_required` (as in Rust and as `--once` does), exit 0. The next queued job stays queued |
| `kill -9` | lease ends after 5 s. The next start moves the dispatch to `recovery_required` through the free run lock |
| Store busy for more than 2 s, damaged or full disk | exit 1 |
| Lease taken after a long suspension or preflight | exit 1. A running job is stopped first, a preflighted one is not started |
| Clock | only `CLOCK_MONOTONIC_RAW` for steps. A smaller value never triggers or underflows |
| Second service | `specialist service lease is held`, exit 1 |

Cost: idle, ten one-row pragmas per second and one lease write per second. One table look per finished job. The look
uses the index on `specialist_dispatches(task_id,state)` (docs/migration/noko-matrix.md, section 8.1).

## 10. Quint and Lean

**Extend `odin/specialist/model.qnt`** (module `specialist_lifecycle`). `Task` keeps its fields.

* `prepareJob(j)`, op `prepare`: present, `queued` and dispatch `none` becomes dispatch `prepared`; missing gives
  outcome `missing`, anything else `refused`.
* `settleJob(j)`, op `settle`: `missing` if not present. Started means `recovery` or a dispatch state other than
  `none` and `prepared`. With `cancel_requested` and not started: status `cancelled`, version + 1, a `prepared`
  dispatch becomes `completed`, outcome `ok`. Else `refused`.
* Add both to `step`. Add to `inv`: a `cancelled` task has `launchPhase == 0`, no `recovery` and no `receipt`.
* Witness:

  ```quint
  run settle_run =
    init.then(submitRequest(1, 1)).then(submitRequest(2, 1)).then(prepareJob(1)).then(cancelJob(1))
      .then(settleJob(1)).then(launchJob(1)).then(settleJob(1)).then(launchJob(2)).then(cancelJob(2))
      .then(settleJob(2))
  ```

  Expected by hand: job 1 ends `cancelled`, version 2, dispatch `completed`, phase 0, and the launch and the second
  settle are `refused`. Job 2 ends `cancel_requested`, version 3, dispatch `running`, and its settle is `refused`.
* `replay/main.odin`: cases `prepare` and `settle`. `settle` calls `sp.cancel_settle_admit` and
  `sp.next_version`. Mutant `settle_started` passes `started = false`; it must fail at step 10, field `outcome`.

**New `odin/specialist/service.qnt`** (module `specialist_service`) for invariant 4. Time is not modelled; the retry
timer would hide a lost job.

* State: `change: int`, `queued: Set[int]`, `ran: Set[int]`, `started: bool`, `passing: bool`, `seen: int`,
  `cursor: int`, `outcome: str`, `op: str`, `job: int`. Jobs 1, 2, 3.
* `submitJob(j)`: enabled if `j` is in neither set; adds it to `queued`, `change + 1`, outcome `ok`.
* `tick`, exactly one loop iteration: idle and (`not(started)` or `change != seen`) gives `begin`, `seen = change`,
  `cursor = 0`, `passing`. Idle otherwise gives `wait`. Passing with a queued job above the cursor runs the smallest,
  outcome `run`, `job` set. Passing without one gives `end`, not passing.

  The production loop looks in the same iteration as `.Begin`. The replay therefore calls `service_step` for `begin`
  and treats the following look as its own tick, where `service_step` must answer `.Continue`.
* `inv`: `(started and not(passing) and seen == change) implies queued == Set()`, and
  `(passing and seen == change) implies queued.forall(j => j > cursor)`.
* Witness `late_run`: submit 2, tick `begin`, tick `run` 2, submit 1, tick `end`, tick `begin`, tick `run` 1, tick
  `end`, tick `wait`. Job 1 arrives behind the cursor and only the mark brings it back.
* Replay `odin/specialist/service_replay/main.odin`: keeps its own queue, drives `sp.service_step` and
  `sp.service_pass_end` with a fixed time of 0, compares outcome, job, queue, seen, passing and cursor from init on.
  Mutant `SPECIALIST_MUTANT=late_mark` sets `service.change` to the current change at the end of a pass. It must
  fail at step 5 (field `seen`).

**Extend `proofs/Specialist.lean`** with `settleAdmit`, `settleStep` on `Attempt` and two theorems, plus their
`#print axioms`:

* `settle_never_relaunches`: `settleAdmit a = true → launchAdmit (settleStep a) = false`
* `started_cancel_is_not_settled`: `launchAdmit a = true →
  settleStep (cancelAttempt (launchStep a)) = cancelAttempt (launchStep a)`

Follow the shape of `launch_consumes_eligibility`: first rewrite `launchStep a` to its literal record, then `rfl`.
Use `rw [ran] <;> rfl`, which also holds if `rw` already closed the goal. No `sorry`, no axiom, no unused variable.

Not covered by either: SQLite locking, `data_version`, signals and process cleanup. Tests cover those.

## 11. Acceptance tests

Expected values come from the rules above, counted by hand, never from a first run.

### 11.1 `odin/specialist/service_test.odin` (6 tests, `#+test`)

1. `only_unstarted_cancels_settle`: all seven states with `started` false and true; true only for
   (`Cancel_Requested`, false).
2. `service_passes_follow_the_mark`: step at (5, 7) `.Begin` with `retrying`; next step `.Continue` although the mark
   is 8; end; step at (6, 8) `.Begin` without `retrying`; end; (7, 8) `.Wait`.
3. `service_retries_on_its_own_clock`: first pass at 1000, mark 1. At 30_999 `.Wait`, at 31_000 `.Begin` with
   `retrying`. Second case: a new mark every second from 2000 on; the first `retrying` pass is the one at 31_000. An
   earlier time (0 after 1000) with the same mark is `.Wait`.
4. `settle_is_due_once_per_mark`: first call true, same mark false, new mark true, also during a pass.
5. `held_jobs_are_reported_once`: put `.New`, put with the same reason `.Known`, other reason `.New`; skip is true in
   a normal pass, false in a retry pass and false for an unknown key.
6. `held_table_is_bounded_and_swept`: 256 different keys are `.New`, the 257th is `.Full` and count stays 256. Touch
   keys 0 and 255 in pass 2, sweep 2, count is 2 and both keys are still known. Then the 257th is `.New`.

`NATIVE_TESTS["odin/specialist"]` in `tests/specialist_lifecycle/check.py` changes from 10 to 16.

### 11.2 `odin/specialisthost/service_darwin_test.odin` (6 tests, `#+test`, `#+build darwin`)

Each test makes a directory with `mkdtemp` below `TMPDIR` (the gate supplies a private one), opens it with
`open_store(root, .Create, proc)` where the proc is a plain `posix.open` of the directory, and removes only
the database, its journal and that directory. Rows come from `submit` with a synthetic `Binding`.

1. `unstarted_cancels_settle_once`. Tasks `a` (cancelled), `b` (started with `start_dispatch`, then cancelled), `c`
   (queued), `p` (cancelled, with an inserted `prepared` dispatch). Result 2, `.Ok`. `a` and `p`: `cancelled`,
   version 2, no owner. Dispatch of `p`: `completed`. `b`: `cancel_requested`, version 3, dispatch `running`. `c`:
   `queued`, 0. Outbox rows of `a`: 3 (insert, cancel, settle), the last with operation `cancelled`. Again: 0 and no
   new outbox row. `start_dispatch` of `a`: `.Invalid_Transition`. After `fence_cancelled_dispatch` of `b`: 0.
2. `settlement_never_wraps_the_version`: task in `cancel_requested` with version `max(i64)`. Result 0, `.Ok`, row
   unchanged, and a following `submit` of `b` works, so no transaction was left open. Cancel `b`: a call with limit 1
   settles 1 although `a` sorts first, `b` is `cancelled`, version 2, and `a` is still unchanged.
3. `next_job_follows_id_order`: submit `c`, `a`, `b`, `d`, `e`; cancel `b`; give `d` a foreign owner; set the payload
   of `e` to `{}`. From `""`: `a`, then `c`, then nothing. A `prepared` dispatch `d-a` for `a` is returned as the
   dispatch id with task id `a`.
4. `change_mark_sees_other_connections`: two stores on one directory. Reads and own commits leave the mark of the
   first equal. A `submit` through the second changes it, once.
5. `new_job_is_visible_without_reopening`: the first store finds nothing, the second submits, the first finds it.
6. `settlement_is_bounded_by_the_limit`: submit and cancel `a`, `b`, `c`. Limit 2 settles 2 (`a`, `b`; `c` is still
   `cancel_requested`, version 1), the next call with 2 settles 1, the next 0. Version of `c` is then 2.

### 11.3 `tests/specialist_serve/check.py`, real `noko`

Loads `tests/specialist_lifecycle/check.py` with `importlib.util.spec_from_file_location` (both files are called
`check.py`) and reuses `run`, `Fixture`, `Agent`, `finish`, `gone`, `line`, `state_of`, `dispatch_state`. Every wait
polls an event with the common limit `LIMIT` (1800 s), which only ends a hang. While a service may still be creating its store, read the database only through
`sqlite3.connect("file:...?mode=ro", uri=True)` and treat `OperationalError` as "not yet": a plain connect would create
an empty file with the wrong mode, which `check_leaf` refuses. Each started service is killed in a `finally` if it still runs.

| Case | Expected |
| --- | --- |
| `cancelled_before_start` | Submit and cancel `a`: reply `cancel_requested`, version 1. `serve --once`: all lists empty. Status: `cancelled`, version 2, owner null. `execute a` and `cancel a` exit 1 without a change of the dump. Submit and cancel `b`; bare `reconcile` replies exactly `{"fenced":0,"runningDispatchesRequireRecovery":0}`, then `b` is `cancelled`, version 2 |
| `picks_up_new_jobs` | Service on a missing store. Wait for the lease holder row. Submit `m`: `completed`, version 3. Submit `a` (sorts before `m`): `completed`. The process still runs. After 6.5 s idle a second `serve --once` is refused with `lease is held`, holder and generation unchanged. Submit `z`: completed. SIGTERM: exit 0, stdout exactly `{"mode":"durable_supervised_lanes"}`, holder null, stderr empty |
| `cancel_while_busy` | Agent job `g` on a gate. Submit and cancel `x` meanwhile. Release the gate: `g` is `completed`, `x` is `cancelled`, `x` has no dispatch row |
| `bad_jobs_do_not_stop_the_service` | Fixture action `exit` for agent job `bad`, then submit `next`: `bad` is `failed` with dispatch `recovery_required`, `next` is `completed`, stderr has one line `job "bad" failed:` |
| `job_cancelled_while_running` | Job stalls, `cancel`: child gone, `cancel_requested` and `recovery_required`, service still completes another job |
| `held_without_grant` | Service without a grant, agent job `h`, then flow jobs `i` and `j` one after another: both complete, `h` stays `queued` without a dispatch, stderr has exactly one line `job "h" waits: specialist workflow requires --authorize-launch`. Cancel `h`: `cancelled` |
| `signal_during_a_job` | SIGTERM with a stalled child and another queued job: exit 0 and the mode reply, child gone, first job `failed` and `recovery_required`, second still `queued`, holder null. The same for SIGINT while idle |
| `lost_lease` | Set the holder row to `other` with a far expiry: exit 1, empty stdout, row unchanged |
| `lease_lost_in_preflight` | Queued flow job `q` before the service starts, catalog writer lock held by the test. After the lease row appears set the holder to `other`, then release the lock: exit 1, empty stdout, `q` stays `queued` without a dispatch, lease row unchanged. Holds in every interleaving |
| `mock_needs_once` | `serve --mock-scenario x.json`: exit 1, `mock transport requires --once`, no store |

### 11.4 Mutation controls

`tests/specialist_serve/mutations.py` copies `odin/specialist` and `odin/specialisthost` into a scratch tree with a
link to `vendor`, first runs the clean tree, then applies one replacement at a time. The original text must occur
exactly once. The run must compile (`Finished N tests` in the output), fail and name the expected test.

| Mutant | Change | Rejected by |
| --- | --- | --- |
| `settle_started` | `state == .Cancel_Requested && !started` to `state == .Cancel_Requested` | `only_unstarted_cancels_settle` |
| `ignore_change` | `if !retry && change == s.change` to `if !retry` | `service_passes_follow_the_mark` |
| `same_job_again` | `t.task_id>?1` to `t.task_id>=?1` | `next_job_follows_id_order` |
| replay `settle_started` | section 10 | `settle_run`, `STATE_MISMATCH` |
| replay `late_mark` | section 10 | `late_run`, `STATE_MISMATCH` |

### 11.5 Existing checks that must change

* `tests/specialist_lifecycle/check.py`: the test count, the header sentence about continuous serve, and in
  `transport_cases` the last call, because a bare `serve` now keeps running. Use
  `f.call("serve", "--mock-scenario", "x.json", code=1)`.
* `tests/operator_gaps/check.py`, `existing_operations`: the same call. Expect `mock transport requires --once`.

Nothing else may be weakened. A search for `requires --once` must find no other caller.

## 12. Files

| File | Change |
| --- | --- |
| `odin/specialist/specialist.odin` | `cancel_settle_admit` |
| `odin/specialist/service.odin`, `service_test.odin` | new |
| `odin/specialist/model.qnt`, `replay/main.odin`, `proofs/Specialist.lean` | extended |
| `odin/specialist/service.qnt`, `service_replay/main.odin` | new |
| `odin/specialisthost/service_darwin.odin`, `service_darwin_test.odin` | new |
| `odin/cmd/noko/specialist_exec_darwin.odin`, `specialist_jobs_darwin.odin` | section 8 |
| `odin/cmd/noko/specialist_service_darwin.odin` | new |
| `tests/specialist_serve/check.py`, `mutations.py` | new |
| `tests/specialist_lifecycle/check.py`, `tests/operator_gaps/check.py` | section 11.5 |
| `docs/migration/noko-legacy-specialist-compatibility.md`, `noko-cli-specialist-lifecycle.md` | replace the statements that continuous serve is refused and that unstarted cancels are not settled with a link to this file |
| `mise.toml` | the task below and one entry in `[tasks.test]` |

Insert after `verify:specialist-lifecycle`, and add `"verify:specialist-serve"` directly behind
`"verify:specialist-lifecycle"` in `[tasks.test] depends`:

```toml
[tasks."verify:specialist-serve"]
description = "Verify noko specialist serve without --once and the settlement of unstarted cancels: package boundaries, Lean, two Quint models with production replay and mutants, native store tests, source mutation controls and the real noko CLI over private stores"
depends = ["noko:raven", "verify:packages", "build:hako-sqlite", "build:noko-check"]
shell = ".raven/raven builds run -- sh -e -c"
run = '''
set -eu
. scripts/check-modes.sh
deps=.agents/skills/odin-package-design/scripts/deps.py
python -B "$deps" odin/specialist --forbid odin/specialisthost --forbid odin/cmd --forbid odin/catalog --forbid odin/adapter --forbid vendor
python -B "$deps" odin/specialisthost --require odin/specialist --forbid odin/cmd --forbid vendor/miko
.raven/raven lean prove odin/specialist/proofs/Specialist.lean
.raven/raven quint check odin/specialist/model.qnt
.raven/raven quint check odin/specialist/service.qnt
python -B tests/specialist_serve/check.py "$check_noko"
python -B tests/specialist_serve/mutations.py "$RAVEN_RUN_DIR/specialist-mutations"
'''
```

`check.py` does, in this order: axiom audit of the two new theorems, native tests of both packages with
`-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` and exact counts 16 and 6 (`TMPDIR` set to the
private fixture directory), `quint run` of both invariants and `quint test` of both modules with seed 12345, the
replay of `settle_run` and `late_run`, the two replay mutants, then the process cases. Every compile command takes its
mode from `check_modes`.

## 13. Implementation steps

1. Read the odin-safety skill and guide sections 2, 3, 5 and 6. Read `specialist_exec_darwin.odin` completely.
2. Add `cancel_settle_admit`, `service.odin` and `service_test.odin`. Check the package.
3. Add `service_darwin.odin` and its tests. Check the package.
4. **N06:** call `settle_cancelled` in `job_reconcile` and in the `--once` path without a mock scenario.
5. Introduce `Spec_End` in `spec_run`, adapt the three callers, fix `spec_lease_renew` and add the guard in
   `spec_cancelled`. The texts and exit codes of `execute` and `serve --once` must stay the same.
6. **N23:** add `specialist_service_darwin.odin` and change `specialist_serve`. Update the header comments of
   both files.
7. Extend the lifecycle model, its replay and the proof. Trace `settle_run` by hand against both.
8. Add the service model and its replay. Trace `late_run` by hand.
9. Write `check.py` and `mutations.py`. Confirm that each replaced text occurs exactly once.
10. Adapt the two existing checks, the two documents and `mise.toml`.
11. Run `odin check` for each changed package, the whole type check and the safety checker. Repair every finding on a
    changed line or explain it with a `// safety:` comment.
    `odin/cmd/noko` imports the generated, git-ignored package `vendor/odin-http-client/.raven/tls`. The type check
    script prepares it when it is missing. Do not add or edit it by hand.
12. Write `notes/implementation.md`: each test, model and proof as NOT RUN, and the points of section 15.

Do not change `flowplan`, `flowrun`, `runhost`, `runstore`, `planhost`, `vendor` or the schema.

## 14. Left open

* N24: Matrix intake, replies, status and cancel by message are in [noko-matrix.md](noko-matrix.md), implemented and not
  yet verified, so N24 stays open. Tracker delivery is not implemented. It also brings the routing of
  unrouted messages with `--workflow`, `--specialist-config` and `--variables`: only Matrix intake creates such rows,
  so continuous serve validates these options and otherwise ignores them, as `--once` does today.
* Several jobs at the same time. Rust also runs one after another.
* Recovery of a dispatch whose separate `execute` process dies while the service runs. It happens at the next start, as
  in Rust.
* Installation as a background service of the system.

## 15. Most likely to need attention in the build phase

* The temporary guard together with the catalog and SQLite calls inside one iteration.
* The Lean proof of `started_cancel_is_not_settled`, and the outcome names in both replays.
* Time limits of the process cases on a loaded machine.
* `TMPDIR` for the store tests: `walk` refuses a directory with an ancestor that others can write.
