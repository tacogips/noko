# Matrix single-connection fixtures

## Baseline and decision

Base `4e3b8d36b071fe3f65bdefcfe582ba480433c2ba`. The defect is unnecessary file work in test setup. The existing behavioral expectations are correct. Production must continue to validate private paths and support durable stores.

In `odin/specialisthost/fixture_darwin_test.odin:35–59`, each fixture resolves TMPDIR, makes a new private directory and calls `open_store(.Create)`. In `store_darwin.odin:296–324` this walks the path and calls `check_leaf`. Lines 104–127 create the missing main file exclusively and check its identity before SQLite opens it. Fixture lines 65–84 remove it after close. Consequently even a case concerned solely with committed rows pays for a fresh file.

One foreground scratch probe of the seven names below passed 7/7. Complete logs relative to this checkout are `.raven/matrix-design/baseline.log` (pinned archive preparation exit 0, focused Odin test exit 0) and `.raven/matrix-design/budget.log` (distinct lifecycle validation followed by the proposed maximum of two, exit 1 as expected). The normal Hako archive was absent. The private copy used Hako's pinned source and recipe with C optimization disabled (-O0), local output and build_locked, without changing the dependency. Odin used check_modes.plain(), one test thread and fatal bad memory. The diagnostic run includes instrumentation and provides no timing comparison.

All rows refer to `odin/specialisthost/matrix_darwin_test.odin` at base. Counts are successful main creations/removals per complete selection. The right column is a target pending implementation.

| Test and lines | Required observations | Measured | Target |
|---|---|---:|---:|
| unknown_sends_expire 446–510 | All six histories a,b,c,d,e,g including Retry and Halt in flight, latch and age checks | 1/1 | 0/0 |
| control_is_scoped 139–180 | Five accepts, sender, thread, room, status and cancel visibility | 1/1 | 0/0 |
| heads_keep_order 359–401 | Per-task blocking, other scope, CLI exclusion, receipts | 1/1 | 0/0 |
| old_generation_cannot_settle 404–422 | Stale settlement rollback and current settlement | 1/1 | 1/1 |
| routing_keeps_the_body 303–327 | Ordered routing, exact body, numeric text, replay | 1/1 | 0/0 |
| known_events_are_skipped 121–136 | Duplicate suppression, preserved cancellation, cursor advance | 1/1 | 0/0 |
| answer_is_posted_once 513–541 | Both dispatches, all four notices and final idle | 1/1 | 0/0 |
| Additional paired witness inside heads_keep_order | One fresh disk arm and one independent memory arm | 0/0 | 1/1 |
| Total | Five fewer creations and five fewer removals expected | 7/7 | 2/2 |

**Disk exclusion.** The first generation at lines 416–419 exercises a real rollback despite using one handle. In `matrix_darwin.odin:294–301` rejection returns `finish(db, .Delivery_Fence)`, which executes ROLLBACK in `store_darwin.odin:242–249`. Keep this entire test on disk. Do not change any other unselected setup, including page_and_position_commit_together, both legacy cursor tests, trigger abort, allocation refusal and failed copies. Preserve every rollback, path/identity, xattr, VFS, permission, lock, journal, durability, disk fault, corruption, crash, recovery, reopen, multi-handle or process scenario on disk. If another such path appears, retain it and document and recalculate the budget before acceptance.

## Invariant and implementation boundary

Only this document and, during implementation, `odin/specialisthost/matrix_darwin_test.odin` change. No global selection, shared helpers, service edits, package or dependency changes, product switches, harness edits or new test names.

For each of the six moves, one fresh main schema and one live Store serve the entire history. The tests pass the same store pointer through accept, route, claim and settle helpers or dispatch operations. See `matrix_darwin.odin:145–189,215–330` and `lifecycle_darwin.odin:273–311`. Successful transitions commit on that connection, including expiration and duplicate processing. No selected observation depends on reopening or persistence. Starting from the same admitted empty schema, the same inputs and SQL on that connection must preserve constraints, indexes, triggers, transaction boundaries, returned values and visible rows at each step. Keep every original operation, count, assertion and workload. This argument covers logical behavior only.

1. Start with unknown_sends_expire. Add only `@(private = "file")` helpers prefixed `matrix_`. Replace fixture setup and teardown in the six rows with a local zero Store, a checked opener taking its address and immediately registered checked close. Pass its address unchanged. No root, fabricated path, file cleanup or shared cache.
2. Use the existing bindings in `sqlite_darwin.odin:8–37`. Open literal `:memory:` via sqlite3_open_v2 with OPEN_READWRITE, a file-private i32 CREATE bit (0x4), OPEN_NOFOLLOW and nil VFS. Require SQLITE_OK and non-nil db. Follow store lines 315–324 with checked execute of `PRAGMA busy_timeout=2000` and `admit_schema(db, .Create)` returning .Ok. Never duplicate DDL or relax settings.
3. Before publishing, use checked query of `SELECT name,file FROM pragma_database_list WHERE name='main'` with two columns. Require success, found, both non-NULL, name main and file exactly empty on every memory connection. Check timeout readback. On any failure report a test failure, close even a partial non-nil handle with checked sqlite3_close and leave output empty. Publish only on success, with one owner. Check close against SQLITE_OK on every exit, clear on success, surface any busy/error without silently discarding it. Never mutate named returns in defer. Keep temporary query copies within the owning test, check allocation errors and finalize any directly prepared statements on all paths.
4. Call a separate paired helper once from heads_keep_order, outside the existing history. Use fixture_open with a unique Matrix prefix for disk. Require a nonempty canonical main filename exactly equal to its private root plus slash and DATABASE_NAME, a regular private single-link file and the same timeout. Arrange checked close of its Store before fixture_close on the cleared handle for directory removal. Register each cleanup before acquiring the next resource. Compare application_id, user_version and the full nonempty sorted sqlite_master rows (type, name, tbl_name, SQL including NULL, e.g. JSON arrays via query_texts ordered by type and name), including implicit indexes and triggers. Require successful reads, equal lengths and every row equal.
5. Run one common sequence on both fresh arms. Accept one identical synthetic event, require one accepted ID and one pending outbox row generation 0 with NULL receipt. Set that row's created_at to the same fixed valid UTC stamp in both arms, checking one update, since the transaction ID includes it at matrix_darwin.odin:219–235. Claim once, require delivering generation 1 and one send record, settle Sent with the same receipt, require Delivered, idle, delivered generation 1, exact receipt and no send record. Compare actual statuses, IDs, all Matrix_Send fields, facts() and ordered outbox contents including NULL distinctions at each stage, ignoring only nondeterministic timestamp values (compare presence). Check expected results independently so two failed reads cannot agree.

## Evidence required from implementation

Use the inherited internal roots, unset ODIN_CHECK_RELEASE, resolve root with `mise exec -- python -B scripts/odin_paths.py` before changing HOME, make a private `mktemp -d "$root/run.XXXXXXXX"` per run, set TMPDIR/TMP/TEMP there and HOME to a private child. Clean only that run on exit. Keep binaries and full logs under .raven. No live services, credentials or windows.

* Repeat matched base and candidate probes with the same linked Hako inputs. In disposable copies only, trace the selected fixtures from mkdtemp before open_store (lstat exact leaf must fail with ENOENT), through the existing thread-local before_leaf_close hook at store line 109 (one exclusive success, restore hook), regular file after setup, then ENOENT after cleanup using the preserved name. Reject duplicate paths, missing stages or unexpected events. Label the witness separately. In memory require zero fixture setup, root creation and leaf events plus checked empty main. Keep the trace bounded to these cases. The baseline budget must fail and the candidate must meet exact per-case counts with positive net savings. In scratch force a disk main through the memory identity predicate and the reverse, require named assertion failures, and exercise setup rejection after opening with checked cleanup. Record actual totals, exits and complete paths. No journal or fseventsd estimates.
* For timing use uninstrumented copies. Follow tests/matrix/mutations.py:162–175 with `odin build odin/specialisthost -build-mode:test`, expanding scripts/check_modes.py plain() flags, `-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1` and distinct absolute -out paths under .raven. Compile once per input for repeated execution. Run each binary with one `-tests:` argument joining the seven table names prefixed by `specialisthost.` with commas. Use identical selection for counts. Take one warmup and five measured foreground executions each, alternating order, timing process start through exit with a monotonic clock. Require seven clean passes each invocation. Report raw samples, median and range even if slower, including parity cost. Record source revisions, scratch changes, commands, full logs and final exits. Use odin check alone for any type/vet-only probe.
* Preserve tests/matrix/mutations.py:39–59 and 279–300. Require clean full and named controls and exact assertion failures for endless_resend, forget_unknown and latch_lost in unknown_sends_expire, visible_to_all in control_is_scoped, no_fence in old_generation_cannot_settle, position_not_compared in page_and_position_commit_together and old_store_replays in older_store_keeps_its_position. Build failures, traps, memory failures, missing tests or partial output never qualify.
* Sealed verification runs once with `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:matrix verify:specialist-serve verify:safety verify:check-modes`. Retain every proof and negative control. Record the checked commit, complete logs and final statuses under .raven. Leave failures open. The coordinator owns --all at integration. No candidate measurement or gate pass is claimed here.

## Implementation evidence

The six selected histories now use private memory connections. The stale-generation case still exercises rollback on disk. The paired witness inside `heads_keep_order` compares the schema, accept/claim/settle results, outbox rows and send records. The full host test binary passed all 34 tests with fatal bad-memory checking.

The matched probes used baseline `4e3b8d36b071fe3f65bdefcfe582ba480433c2ba` and the working-tree test file
on `3be38a141131123ada4d16a3610331a8538ce329`. The exact candidate test hash, shared Hako archive hash, SQLite pin and compiler flags are recorded in `.raven/matrix-implementation/inputs.json`. The archive was built with Hako's recipe using `-O0` in scratch. Odin used plain modes, one test thread and fatal bad-memory checking. Each invocation used a separate private HOME and scratch directory.

| Test or arm | Baseline creations/removals | Candidate creations/removals |
|---|---:|---:|
| unknown_sends_expire | 1/1 | 0/0 |
| control_is_scoped | 1/1 | 0/0 |
| heads_keep_order history | 1/1 | 0/0 |
| old_generation_cannot_settle | 1/1 | 1/1 |
| routing_keeps_the_body | 1/1 | 0/0 |
| known_events_are_skipped | 1/1 | 0/0 |
| answer_is_posted_once | 1/1 | 0/0 |
| Paired witness | 0/0 | 1/1 |
| Total | 7/7 | 2/2 |

Both traced selections exited 0 with seven passes. The disposable instrumentation recorded fixture setup, root
creation, an absent leaf, one exclusive creation, a regular main file and an absent leaf after cleanup for each
distinct disk path. Each memory connection passed its empty-main identity check and generated zero fixture setup,
root or leaf events. After the witness cost the selection saved five creations and five removals. The two-file
budget rejected the baseline with exit 1 and accepted the candidate with exit 0.

The uninstrumented process timings include startup and the paired witness. Each binary ran one warmup and five
measured repetitions in alternating order. All twelve invocations exited 0 with seven passes.

| Input | Measured samples in ms | Median in ms | Range in ms |
|---|---|---:|---:|
| Baseline | 529.461, 695.976, 376.189, 281.187, 867.086 | 529.461 | 281.187–867.086 |
| Candidate | 186.650, 167.204, 76.660, 159.113, 230.423 | 167.204 | 76.660–230.423 |

Scratch negative controls made both identity mismatches fail the named assertion in
`heads_keep_order`. A forced rejection after opening SQLite failed the named setup assertion in
`unknown_sends_expire`, recorded a checked close and left the output empty. All three controls exited 1.
A separate control refused each of the 79 temporary allocator calls made on the successful opener path.
Every refusal left the output empty and recorded a checked close. The expected test exit was 1 in
`.raven/matrix-implementation/allocation-control.log` and the driver that checked all refusals exited 0.
Complete commands, output and statuses are in `.raven/matrix-implementation/` under
`baseline-trace.log`, `candidate-trace.log`, `baseline-budget.log`, `candidate-budget.log`,
`baseline.warmup.log`, `candidate.warmup.log`, `baseline.time-1.log` through `baseline.time-5.log`,
`candidate.time-1.log` through `candidate.time-5.log`, `disk-as-memory.log`, `memory-as-disk.log`,
`reject-setup.log`, `candidate-all.log` and `vet.log`. The disposable probe script and raw totals are in
the same directory. The sealed gate still owns the Matrix mutation controls and the specialist serve checks.

The focused pre-gate runner finished with exit 0 on `3be38a141131123ada4d16a3610331a8538ce329`
with the local implementation changes. Both `verify:safety` and `verify:check-modes` exited 0.
The complete task logs are `.raven/checks.yu9btgpb/verify-safety.log` and
`.raven/checks.yu9btgpb/verify-check-modes.log`. The runner transcript and final report are
`.raven/matrix-implementation/pre-gate.log` and `.raven/matrix-implementation/pre-gate.json`.
