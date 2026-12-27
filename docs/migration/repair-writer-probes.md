# Preserve the first SQLite writer contention diagnostic

Design against `1e932ed3452683af3857d388ec77dfc99b11dfe5`. Both failures are in test instrumentation. The expectation of exclusive writer ownership stands.

## Reproduction and cause

Both packages failed their single native test `a_second_preflight_keeps_the_writers_lock` with exit 1. The child printed `cannot rollback - no transaction is active` each time the parent held the writer.

| Test file | Fault in other_process_can_write | Failed expectation | Held observations |
| --- | --- | --- | --- |
| `odin/meshstore/store_darwin_test.odin` | 845 | 851 | Twice, at 870 and 875 |
| `odin/webdevice/local/store_darwin_test.odin` | 177 | 183 | Three times, at 197 and both iterations of 203 |

Each command gives the Darwin SQLite shell one argument containing both statements. When BEGIN IMMEDIATE fails, the shell continues to ROLLBACK without a transaction. Its last error obscures the reason for the refusal. A second process with invalid SQL or a broken database could also fail to start a transaction. Accepting a nonzero status alone or the rollback message would lose the exclusion check.

An independent control held a Python SQLite connection in BEGIN IMMEDIATE on a private database and ran both child commands against that same file. Both exited 0 before acquisition and after rollback. While held, the original exited 1 with the rollback error and the proposed command exited 1 with `database is locked`. Substituting `BAD SQL;` for the first separate statement exited 1 with a syntax error and no lock diagnostic. This isolates the shell behavior. Only the repaired native tests can establish that the actual stores retain ownership across preflight.

### Complete baseline logs

Paths below are relative to this checkout's `.raven/` (resolved directory `/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-repair-writer-probes-755f9167c15e1912/`).

| Log | Final exit and interpretation |
| --- | --- |
| `writer-baseline.slk88b11/meshstore.log`, `writer-baseline.slk88b11/webdevice.log` | 1 each, missing libhako_sqlite.a at link time, neither test ran |
| `checks.1rcblbn_/builds.log` | 0, dependency preparation only, report `writer-build.json` |
| `writer-baseline.jfc_aay6/meshstore.log`, `writer-baseline.jfc_aay6/webdevice.log` | 1 each, one selected test ran and failed per package |
| `writer-baseline.jfc_aay6/sqlite.log` | 0, differential control with individual child statuses above |

## Exact repair and invariant

Change only the command vector at each of the two fault lines above to

```odin
{"/usr/bin/sqlite3", "-batch", "-bail", "-init", "/dev/null", database, "BEGIN IMMEDIATE;", "ROLLBACK;"}
```

This follows [the reviewed events design, §2.7 case 7c](noko-p3-events.md) and the implementations in `odin/research/store/store_darwin_test.odin:629` and `odin/specialisthost/admit_darwin_test.odin:72`. Keep one child and connection per attempt. Separate arguments give the shell a stopping point and -bail stops on the failed BEGIN. A successful BEGIN must still execute ROLLBACK successfully. Keep batch mode, startup isolation, immediate acquisition without waiting or retry, synchronous reaping, both buffer releases, the nil execution error assertion, the existing stderr check for `locked` and the return of state.success. A failed execution or unrelated diagnostic must fail the test even when the caller expects false.

The invariant is that a free writer can be acquired and released, and a held writer excludes another process continuously until rollback, including across same-process file admission and close. Preserve all existing observations and setup assertions.

* Mesh, lines 856–878. Require success before open_conn(.Write), refusal immediately and again after successful read_config and config cleanup, then success after close_conn rolls back. See `odin/meshstore/open_darwin.odin:274–281,377`.
* Device, lines 188–207. Require success before begin, refusal immediately and after each admit_files and directory close with create false then true, then success after rollback. See `odin/webdevice/local/store_darwin.odin:145,275–304`.

No product, dependency, fixture, test count, proof, mutation control or gate changes. In scratch only, releasing the holder early must fail the next exclusion assertion. An unrelated invalid first statement during a held observation must fail the diagnostic assertion. Investigate any other first error and leave the check failing.

## Verification

Keep ODIN_CHECK_RELEASE unset. For a cold checkout prepare the link dependency once with `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:hako-sqlite`. For focused native reproduction use the following commands serially inside `mise exec -- python -B` via subprocess, with MODE from `scripts/check_modes.py` tool() and OUT a fresh directory under .raven. Resolve the root with `python -B scripts/odin_paths.py` before changing HOME. Give each invocation a new private RUN under that root, set HOME, TMPDIR, TMP and TEMP to RUN and clean up that run on exit.

```sh
odin test odin/meshstore -vet "$MODE" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$OUT/meshstore" -- -tests:a_second_preflight_keeps_the_writers_lock
odin test odin/webdevice/local -vet "$MODE" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -out:"$OUT/webdevice" -define:WEBDEVICE_TEST_ROOT="$RUN" -- -tests:a_second_preflight_keeps_the_writers_lock
```

After repair expect exactly one passing test per focused invocation and exit 0 for each. Use odin check alone for any compile-only work. Run the complete slice once on the sealed commit in the verify step, retaining complete logs and final statuses for all tasks.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:mesh-local verify:web-auth-device verify:device-approve verify:safety verify:packages
```

The coordinator owns full integration. No post-repair or sealed result is claimed here.
