# Stage task fixtures in memory

Design against `24993e5fd60711074fab2d6153cf2a120f04aaac`. Change only
`tests/task_command/process.py` and `tests/task_reconcile/process.py` besides this
document. No dependency, Odin package, model, proof or production change.

## Diagnosis and evidence

The defect is redundant disk transactions in fixture setup. The CLI needs a
complete private file before launch. No observer needs the intermediate DDL
commits. The owner's coalesced filesystem notifications motivate this work
but cannot measure transactions or CPU time.

* `tests/task_command/process.py:81–91` opens the destination before
  `executescript`. Lines 1–12 of its schema.sql create 11 tables and a unique
  index in 12 separate implicit transactions. The intent insert starts a
  transaction that also commits the generation. Total 13.
* `tests/task_reconcile/process.py:53–62` does the same for 17 CREATEs
  (schema.sql lines 1–17), then writes user_version separately. Total 18.
  Neither script has an enclosing transaction. With schema disabled each
  constructor still writes the version once.

Focused baseline, pinned Python 3.13.18 and SQLite 3.55.0, internal storage.
Read the SQLite file change counter (unsigned big-endian bytes 24–27) after
close on a new default rollback-journal file with a single writer, before
any further SQL. This counts committed changes here, not individual writes
or journal notifications. Time only the complete Store call including
directory setup with perf_counter_ns. No time threshold.

| Suite | Schema | Fresh files | Counter per file | Median ms | Total ms |
| --- | --- | ---: | ---: | ---: | ---: |
| command | yes | 20 | 13 | 2.940 | 61.257 |
| command | no | 2 | 1 | 0.451 | 0.902 |
| reconcile | yes | 20 | 18 | 3.990 | 80.161 |
| reconcile | no | 2 | 1 | 0.458 | 0.915 |

Complete checkout-relative logs under the configured .raven link

* `.raven/completion/seed-measurement.log` exited 0. All 40 full-schema
  constructors violate the proposed bound of at most one disk transaction.
* `.raven/completion/seed-compatibility.log` exited 0. A separate scratch
  probe committed the same SQL at generation 15 in memory and reopened
  serialized bytes on disk. Both schemas and both bare cases matched the
  corresponding original sqlite_schema including root pages, iterdump,
  schema_version, user_version and integrity_check (ok). The images had
  counter zero and schema cookies 12, 17 or 0. This establishes feasibility
  only. Neither probe ran a modified constructor or CLI.

## Invariant and implementation

For a fresh private path, opening the completed file must expose exactly
the database obtained by running the original SQL in the original order for
that suite, schema flag and generation. Each call owns a new inode. No
mutable connection, image or cache survives setup. A second call targeting
an existing store must retain SQLite's original behavior, including errors.
The change counter records physical commits and is intentionally different.
The schema cookie and user_version are distinct and both must match.

1. Keep private_dir, self.path and the existing SCHEMA loading relative to
   __file__. Extract each constructor's unchanged SQL through commit into
   a local initializer taking a connection. Keep the command-only
   `INSERT INTO work_intents VALUES('intent-1','{}')` inside the schema
   branch. Always execute the supplied generation PRAGMA, even for bare
   stores. Use contextlib.closing for connections, since the connection
   context manager alone does not close them.
2. For any existing directory entry (including an empty file, directory,
   symlink or dangling link), or existing -journal, -wal or -shm companion,
   retain the original sqlite3.connect(path), initializer, close and
   successful chmod path. Use lstat semantics. Never infer freshness from
   size or table count. Preserve duplicate-table, malformed-file, lock and
   read-only errors. Never replace, truncate or remove these files. This
   branch also preserves bare reopens that change only user_version.
3. Otherwise run the initializer on a new `:memory:` connection. Serialize
   main after commit, then close. Use the pinned standard library's
   Connection.serialize, available in the probe. No SQL parsing, version
   patching, template reuse or PRAGMA tuning. Keep this small operation
   local to each script to avoid adding an import path or staging dependency.
4. Publish once in the existing private directory with exclusive binary
   creation (open in xb mode with an os.open opener requesting 0600).
   If the name was taken before creation, use the existing-path SQLite
   behavior above. Preserve SQLite open failures for inaccessible paths
   by routing failed destination opens through the original SQLite path.
   Limit this handling to open, never retry a failed SQL, write or close.
   Check the complete byte count, flush, apply 0600 on the descriptor and
   close before returning. Propagate errors and clean up only an incomplete
   file created by this call, checking ownership by device and inode before
   unlinking. The fixture owns its directory and launches readers only
   after return. No shared writer, temporary sibling or rename over a target.
5. Keep all subsequent operations on the real path. In particular leave
   command lines 386–403 (replace the default intent with pinned historical
   rows and seal packets), 532–544 and 762 onward (additional schemas),
   selector setup, process races, interruptions and recovery unchanged.
   Preserve reconcile lines 196–262 and 287 onward including actual
   corruption, links, permissions, busy stores, locks and refused writes.
   Keep every CLI assertion, trace, proof and mutant prediction intact.

## Regression and measurement plan

Add one small fixture check per process.py, called once from main after
BASE is resolved, outside the binary loop. Use a temporary private child
of BASE and clean it on exit. Avoid import-time work. For a new default
Store require the file counter at most one before reopening, with a valid
SQLite header and the following independent content assertions. The
counter assertion fails on both measured originals. Do not rely on the
counter alone to establish correct publication.

* Compare with an independently populated in-memory reference using the
  actual schema.sql, literal expected intent for command only and explicit
  expected generation. Compare ordered sqlite_schema records including
  indexes, all table contents, schema_version and user_version through
  a separate disk connection. Require integrity_check ok. Cover 15,
  generations 12 through 16 and schema=False including a nondefault
  generation. A bare file has no tables. Verify 0700 directories, regular
  0600 file, no unexpected siblings and a real main filename.
* Keep two files alive, check distinct identities, mutate one through
  Store.sql and reopen both. Verify the peer and a later fresh store are
  pristine. Reinitialize the mutated path and require the original SQLite
  duplicate-table failure with the sentinel retained. Bare reopen must
  preserve it while changing generation. Exercise malformed and directory
  targets, and simulate write failure in scratch to check cleanup and
  error propagation. Keep extra failure probes outside the timed loop.
* Repeat the baseline below after implementation with the same Python,
  filesystem, ordering and sample sizes. Save complete output and exit
  status. Expect zero SQLite disk commits and one image publication per
  fresh file. Report measured times and counts separately. A serialized
  counter alone cannot count raw file writes, so also verify one exclusive
  image write and no destination SQL during a fresh call with a focused
  open/connect spy in scratch. Keep real files and delegate to the real
  functions. Do not instrument CLI behavior.

Run from checkout root with ODIN_CHECK_RELEASE unset and inherited recovery
roots. The following is the repeatable focused measurement, independent of
the gate runner.

```sh
unset ODIN_CHECK_RELEASE
root=$(mise exec -- python -B scripts/odin_paths.py) || exit 1
mise exec -- python -B - "$root" <<'PY'
import os, runpy, statistics, sys, tempfile, time
from pathlib import Path
with tempfile.TemporaryDirectory(dir=sys.argv[1], prefix="run.") as run:
    os.environ.update(HOME=run, TMPDIR=run, TMP=run, TEMP=run)
    for suite in ("task_command", "task_reconcile"):
        m = runpy.run_path(f"tests/{suite}/process.py")
        base = Path.home() / suite
        Store = m["Store"]
        Store.__init__.__globals__["BASE"] = base
        for schema, n in ((True, 20), (False, 2)):
            times, counters = [], []
            for i in range(n):
                p = base / f"{schema}-{i}" / m["DEFAULT_DB"]
                start = time.perf_counter_ns()
                Store(p, generation=15, schema=schema)
                times.append((time.perf_counter_ns() - start) / 1e6)
                counters.append(int.from_bytes(p.read_bytes()[24:28], "big"))
                assert list(p.parent.iterdir()) == [p]
                assert p.stat().st_mode & 0o777 == 0o600
            print(suite, schema, n, counters, statistics.median(times), sum(times))
PY
```

Also load each process.py by absolute path from a private staged copy
with both sibling schemas, preserving tests/task_command and
tests/task_reconcile. Run the new checks there with BASE inside scratch.
Import data_process.py in a fresh interpreter with its staged script
directory first and verify its `import process as p` resolves to the
command copy (data_process.py:9,255–256). Use -B, no installed helper
or repository PYTHONPATH. Normal entry points are task_command/check.py
lines 260–262 and task_reconcile/check.py line 179.

## Independent mode failure and acceptance

Clean-base `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:check-modes`
exited 1. Complete log `.raven/checks.6__17paq/verify-check-modes.log`.
All three R3 reports are outside this slice. tests/app_instances/gate.py
lines 180 and 655 use tool() imported at line 32, and mutants.py line 59
uses gate.tool(). They select a mode at runtime, but scripts/verify_check_modes.py
lines 112–115, 315 and 344 require recognizable check_modes calls.
The app harness should import check_modes directly in both files and use
check_modes.tool() at those sites in its own scope. Keep the checker and
controls unchanged. The same command must turn green after that independent
repair. Report any remaining failure and leave acceptance open.

Use focused probes during implementation. On the sealed commit the verify
step runs the full slice once in one batch with the inherited private
runner setup and ODIN_CHECK_RELEASE unset.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:task-command-parity verify:task-reconcile verify:check-modes
```

Retain per-task logs, exit statuses and commit identity. Require all three
to pass including the three command mutants and one reconciliation mutant.
The coordinator owns --all at integration. No exploratory full run.
