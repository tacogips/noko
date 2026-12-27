# Specialist service SQLite fixtures

Design against `4e3b8d36b071fe3f65bdefcfe582ba480433c2ba`. The only implementation file is
`odin/specialisthost/service_darwin_test.odin`. Line numbers below refer to this base in
`odin/specialisthost`. Keep the design and measurement record here. No shared fixture,
Matrix, product, package boundary, dependency, harness, policy or proof changes.

## Reproduction and decision

The four existing tests pass. The issue is unnecessary work in the test setup.
`fixture_darwin_test.odin:35–60,65–84` makes a fresh private directory, calls
`open_store(.Create)` and later closes and unlinks the main file.
`store_darwin.odin:296–324` checks the path and calls `check_leaf` at line 302.
Lines 104–128 require ENOENT for fresh creation, use exclusive openat and validate
the leaf. Production correctly requires that protection. A fresh file for each
single-connection SQL observation is the avoidable cost. The new storage assertion
fails on the original five bodies because main names a regular file. The expected
after column is an acceptance condition, still unmeasured.

| Test and setup line | Observations preserved | Baseline creates/removes | Expected creates/removes |
| --- | --- | --- | --- |
| unstarted_cancels_settle_once, 140 → 85 | nested equal_requests_reuse_their_rows, reuse and conflict on disk | 1/1 | 1/1 |
| unstarted_cancels_settle_once, 141–144 | four tasks, prepared vs running, two settlements on first call, facts, repeat, relaunch refusal and fence | 1/1 | 0/0 |
| settlement_is_bounded_by_the_limit, 213–216 | three cancels, limit two, ordered counts 2, 1, 0 and intermediate versions | 1/1 | 0/0 |
| next_job_follows_id_order, 251–254 | strict successor, filtering, exhaustion and prepared dispatch identity | 1/1 | 0/0 |
| job_looks_visit_no_ended_history, 765–769, 200 | fresh schema and full plan/step controls | 1/1 | 0/0 |
| same loop, 400 | new schema independent of previous DROP statements | 1/1 | 0/0 |
| new parity pair inside unstarted_cancels_settle_once | one isolated disk witness and one isolated memory witness | 0/0 | 1/1 |
| Complete four-test selection | six fresh memory connections after, including parity | 6/6 | 2/2 |

Require **four fewer creations and four fewer removals** per selection including parity.
These counts concern main files alone. They establish neither journal counts nor
activity of fseventsd.

### Baseline evidence

All log names below are relative to `.raven/completion/service-design/` in this
checkout. Each complete log records its exit. `baseline.log` exited 1 at link,
because `sqlite_darwin.odin:8` requires the absent generated
`vendor/hako/.raven/libhako_sqlite.a`. This is a missing prerequisite, with
no defect identified in either pin. For isolated diagnosis only, used
`vendor/hako/scripts/sqlite.py`'s build_locked with its output paths redirected
to the evidence directory's hako subdirectory, CFLAGS=-O0 and the archive's
-O2 replaced in the in-process flag list by -O0. All feature flags and pin
checks remained. No recipe or checkout cache was changed. Hako
`f25e9017e31ef8892084f839de420dc1a1463111`, SQLite
`65ceee7c97b1ec3db2c2e76a78f3c254abc1d473`, `archive.log` exit 0,
`hako/sqlite-build.json` records input and output identities. Copied both Odin
packages under private scratch with vendor/hako/.raven pointing to that archive.
The standard checkout link and sealed gates remain open.

* `plain.log` exit 0, four successes. `measured.log` exit 0, four successes and
  the six distinct matched pairs above. Two earlier scratch counter compiles
  exited 1, `count.log` (wrong stat type) and `counts.log` (runtime string
  concatenation). Corrected to posix.stat_t and fmt.tprintf in scratch.
* `mutant.log` exit 1 as intended. With just the
  `tests/specialist_serve/mutations.py:31–32` change from > to >= at
  `service_darwin.odin:13`, the sole ordering test returned a again instead
  of c and c instead of exhaustion at test lines 244–246. This focused
  observation leaves the independent mutation verdict mandatory.
* `timing.log` exit 1 (test executable had been removed), `timed.log` exit 1
  (flag before package). `warm.log` exit 0 retained the plain executable.
  `samples.log` exit 0, two warmups then seven foreground process elapsed
  times in ms, 33.154, 34.618, 35.336, 36.617, 40.494, 34.420, 31.399.
  Median 34.618 ms, median absolute deviation 1.464 ms. Compilation excluded.
  These are preliminary baseline samples only.

## Invariant and scope

Apply the settlement and dispatch rules in `noko-specialist-serve.md:39,70–75`.
For a fresh admitted schema and one live Store, each selected body depends only
on SQL state, indexes, constraints, triggers, transaction results and the pinned
engine's plan. Changing the backing must preserve every observation asserted.
`store_darwin.odin:376–441` submits, reads and cancels through db.
`service_darwin.odin:10–72` lists strictly after the cursor, rereads under
each transaction, and settles eligible unstarted requests once, advancing the
version and firing one event. `lifecycle_darwin.odin:214–285,324–336` previews,
starts and fences through that handle. The invalid relaunch is a logical refusal,
and the missing-index errors are SQL plan controls. Neither tests persistence
of rollback. No additional disk-dependent case was found in the five bodies.

Leave **every other fixture** intact. This includes version overflow (187),
data_version and second connections (277,298), failed allocation and row
copies (336,350), supersession (387), read failures and finish races (449,483),
locks and leaf loss (516–637), incomplete IDs (651), upgrades and rollback
(879 onward). Keep all file identity, xattr, VFS, disk failure, permission,
journal, durability, reopening, corruption, crash, recovery, multi-handle and
process tests on disk. Retain any newly discovered such dependency on disk
and record the reason and revised measurements before review.

## Implementation contract

1. Add only `@(private = "file")` declarations prefixed `service_` in the service
   test file. Replace just the four setup blocks in the table, inside the loop
   for both sizes. Keep the nested call first. Use a local Store and pass its
   address, with checked cleanup scoped to the body or iteration. No dummy
   Fixture, path, shared selector or global connection.
2. Use the existing Hako bindings in `sqlite_darwin.odin:8–38`. Open literal
   `:memory:` with OPEN_READWRITE | service_open_create (i32 0x4) |
   OPEN_NOFOLLOW and nil VFS. Disk creation normally precedes SQLite, hence
   the explicit CREATE here. Require SQLITE_OK and nonnil db. Follow
   `store_darwin.odin:315–323` exactly for execute of PRAGMA busy_timeout=2000
   and admit_schema(db, .Create). Lines 260–293 install the production schema,
   extensions and application ID transactionally. Never duplicate DDL.
3. Before publishing a handle, step PRAGMA database_list using the package
   bindings. Require exactly one main row with seq 0, name main and non-NULL
   successfully copied filename of length zero on every memory connection.
   Reject unexpected attached files, missing rows, nil conversion, step errors
   and failed finalize. Check through DONE. On disk require the exact nonempty
   canonical fixture root plus "/" plus DATABASE_NAME and a private regular
   leaf by lstat. Compare lengths and bytes, checking path construction.
4. Keep one local owner until success. Fail the test and return empty on any
   setup failure, closing even a nonnil partial open. Finalize all statements
   before close. Check sqlite3_close directly on every acquired helper handle,
   clearing db on success. Report a failed close immediately, retaining ownership
   for cleanup of outstanding statements. Never hide it via close_store
   (store lines 326–329 discard the result). For parity disk, check close first
   and leave fixture_close a nil db for directory cleanup on success. Arrange
   cleanup immediately on acquisition, including early returns. Use testing
   assertions in cleanup, never mutate returned status from defer. Consume
   column copies within the same test temporary allocation lifetime.
5. Call a separate parity helper once after the nested disk case, outside the
   original workload. Open fixture_open and an independent memory Store. Check
   both application IDs against APPLICATION_ID and timeouts against 2000.
   Compare nonempty sqlite_master streams ordered by type, name, tbl_name,
   selecting those fields and SQL with NULL distinguished, including internal
   indexes, triggers and full constraint definitions. Require simultaneous DONE
   and successful finalization. Use checked column copies before advancing.
6. On each fresh arm run the same add with one synthetic ID, cancel and
   settle_cancelled twice. Compare and independently assert .Ok throughout,
   unowned Queued/0, Cancel_Requested/1, Cancelled/2, settlement counts 1 then
   0 and unchanged final task. Compare all three outbox rows ORDER BY seq
   before and after repeat, both across arms and against the expected sequence
   1–3, same task, cli destination, pending state, generation zero, operation
   equal to each state and JSON payload with corresponding state, version and
   null owner (triggers at store lines 139–140). Compare full payload bytes
   across arms. Exclude wall-clock timestamps from equality. Require exact
   cardinality and no extra facts. Keep parity isolated from vm_steps windows.
7. Retain all original assertions and names, including the five malformed
   plan strings, automatic_index=OFF, both history sizes, four positive equal
   step counts, unindexed growth over 100, every EXPLAIN predicate, index
   drop/recreate and both Store_Failed controls at lines 751–831. No additional
   test registration. Both harnesses require 34 host tests.

## Evidence required for acceptance

Resolve root with `mise exec -- python -B scripts/odin_paths.py` before changing
HOME. Use `mktemp -d "$root/run.XXXXXXXX"`, private HOME beneath it and TMPDIR,
TMP and TEMP set to that run. Clean only that run on exit. Keep inherited
internal roots, offline execution, no GUI, providers or credentials. Unset
ODIN_CHECK_RELEASE. Save commands, commit, archive identity, complete logs
and exits under .raven. For both variants use the same pinned archive, package
inputs apart from this change, and identical selection from the table.

```sh
mode=$(mise exec -- python -B -c 'from scripts.check_modes import tool; print(tool())')
names=specialisthost.unstarted_cancels_settle_once,specialisthost.settlement_is_bounded_by_the_limit,specialisthost.next_job_follows_id_order,specialisthost.job_looks_visit_no_ended_history
mise exec -- odin test "$pkg" -keep-executable -vet "$mode" -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1 -out:"$bin" -define:ODIN_TEST_NAMES="$names"
"$bin" -tests:"$names"
```

Use a distinct absolute .raven binary per variant. For counting only, wrap
selected opens and closes in a scratch service test copy. As in measured.log,
require ENOENT for a unique case parent under private TMPDIR before creating
it mode 0700, so every descendant was absent. Pass a prefix below it to
fixture_open. Count the existing thread-local before_leaf_close hook once
per disk case (only after successful EXCL at store lines 107–109), restore it
immediately, require regular leaf after setup and ENOENT on that saved path
after cleanup. Reject duplicates or unmatched paths. For memory require zero
hook hits and zero fixture calls from setup through close, no root creation
and the checked empty main filename. Run one full counted selection per side.
In scratch show that substituting a disk handle fails the empty-main assertion,
and that same_job_again still fails the named test alone for ordering.

Separately repeat the uninstrumented retained binary invocation twice to warm
and seven times measured per side with monotonic process timings and captured
output. Require four successes every time. Include parity costs. Record both
sample sets, medians, median absolute deviations and per-case file totals here
or in linked evidence, including any slowdown. Reuse baseline only for identical
inputs. Positive net savings and equivalent results are mandatory.

The sealed verify stage runs once, retaining all native, proof, safety,
dependency, mutation, and harness controls.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:matrix verify:specialist-serve verify:safety verify:check-modes
```

No duplicate pre-commit suite. The coordinator owns --all at integration.
Missing prerequisites, incomplete evidence or failed gates stay open.

## Implementation evidence

The focused runs used the approved checkout at `ff22e65f76281885dd1c49c9b57cc3e85002ee6a`
with the local service test change. The before variant used the service test
from `4e3b8d36b071fe3f65bdefcfe582ba480433c2ba`. Both variants used identical
remaining package sources and the same Hako archive from the design probe
with SHA-256 `6ad0cb8d3a27e77cf1f0910bbcbf35ed1ef55ad6f8d0db0c0ab850f64107ed15`.
The native probes ran in a private scratch package linked to that archive.
The sealed gate uses the normal checkout build.

Complete logs are under `.raven/completion/service-implementation/` in this
checkout. `probe-runner.log` exited 0. `before.log` and `after.log`
each exited 0 with four successful tests, one thread, fatal bad-memory checks,
and compiler vetting. The after run included schema and lifecycle parity.
`binary-identities.json` records the source and executable hashes and the
full paths and exits for the timed invocations.
`disk-rejected.log` exited 1 at the empty-main filename assertion when given
the disk witness. `same-job-again.log` exited 1 when the ordering test returned
the cursor again, and when it returned a row at exhaustion.

`before-counted.log` and `after-counted.log` each exited 0 with four
successful tests. Each disk count paired an exclusive creation and regular
leaf with the disappearance of that same path after close. Each memory case
reported zero fixture calls, zero leaf hook hits and an empty scratch
directory after close. The tests checked the empty main filename on all six
memory connections.

| Case | Before creates/removes | After creates/removes |
| --- | ---: | ---: |
| Nested equal requests | 1/1 | 1/1 |
| Unstarted cancellations | 1/1 | 0/0 |
| Bounded settlement | 1/1 | 0/0 |
| Job ordering | 1/1 | 0/0 |
| Plan and VM steps, 200 rows | 1/1 | 0/0 |
| Plan and VM steps, 400 rows | 1/1 | 0/0 |
| Parity disk witness | 0/0 | 1/1 |
| Parity memory witness | 0/0 | 0/0 |
| Total | 6/6 | 2/2 |

The selection saved four main file creations and four removals including
parity. Separately, `samples-summary.log` records two warmups and seven
measured foreground runs per variant. Each invocation had a complete log and
exited 0 with four successful tests. Elapsed time includes process startup
and excludes compilation. These samples reflect the load on this machine
during the paired run.

| Variant | Samples (ms) | Median (ms) | Median absolute deviation (ms) |
| --- | --- | ---: | ---: |
| Before | 591.444, 657.684, 630.912, 739.582, 703.731, 497.997, 574.893 | 630.912 | 56.019 |
| After | 103.258, 216.229, 122.290, 98.852, 137.661, 128.835, 140.906 | 128.835 | 12.070 |

The pre-gate `run_checks.py --jobs 1 verify:safety` run exited 0. Its
completed `pre-gate-checks.json` names the complete
`.raven/checks.z_tnmvhi/verify-safety.log`, with no safety findings and all
seven native safety examples passing. All four sealed checks remain due on
the verification gate's commit.
