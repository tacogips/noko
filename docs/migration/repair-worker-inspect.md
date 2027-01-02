# D47 local batch inspection

Base `b90de3330c71f20015470e0c7ffcc9d608b88ca7`. This addresses only
`placement_inspect_storage_reasons` in `docs/migration/parity-authority.md:165`.
The remote lease view at line 109 remains open.

## Invariant for independent review

Per `docs/migration/noko-worker-placement.md:158–163,186`, inspection of a
private, quiescent batch observes durable evidence without creating, repairing,
recovering, acknowledging or launching anything. A fresh process must see the
same result and leave the same tree. A missing file, unreadable header and
decodable but unsupported row version are different facts. None permits a
successful or partial job report. This is a storage and CLI contract. The
placement kernel proof does not establish the SQLite or JSON behavior.

## Why the check is wrong

* `tests/worker_placement/check.py:190–199` checks the tree only on success.
  The empty private root tests absence, but neither checks the operation nor
  catches creation on refusal. `odin/placementstore/store_darwin.odin:15–35`
  opens existing state read-only. `sqlite_darwin.odin:73–76` in that package
  maps CANTOPEN to Missing and NOTADB/CORRUPT to Corrupt.
* At lines 200–209 the gate overwrites the SQLite magic and accepts either
  reason. That file cannot yield the row required by
  `store_darwin.odin:147–172`. Preparation or stepping fails before the
  integer comparison. Only `corrupt` is correct for this header.
* No fixture reaches the unequal-version branch. Creation stores
  `SCHEMA_VERSION` (currently 1, `types.odin:34`, `store_darwin.odin:82–85,99`).
  With all fields decodable, a different integer yields Version at line 172.
  `snapshot` propagates it after rollback (387–403).
  `odin/workerhost/cli_darwin.odin:389–421` opens in Read mode, distinguishes
  Missing and Busy, maps Version at 412 to `unsupported-version` and defaults
  other read failures to `corrupt`. Lines 84–93 emit a single rejection and
  return 2. Tightening the damaged case and adding a positive witness for
  Version preserves both behaviors. Neither product nor pinned dependency
  needs a change.

## Implementation after design review

Change only `tests/worker_placement/check.py` besides this design. Keep the
minimal fixture recipes there. Recheck HEAD and ownership before editing.
Keep the existing mode selection, offline environment and cleanup. Give
the controller processes a private HOME under WORK in the otherwise
minimal ENV (lines 54–55, 89–91, 226–227). Keep the empty worker environment
assertion and the native launch authorization boundary.

1. Keep `stage_classify` and the successful inspection at 190–198, including
   the existing digest, exact ordered jobs with per-job charges, batch and
   zero pending counts. Also compare aggregate charges, launches, revision
   and epoch to the complete classify report. Require empty children and
   zero peak on inspect (render at 116–123,159–160,192–193,418). Launches
   are historical. Repeat in a new process. Preserve the original root for
   cancellation and verify it again after all copy probes.
2. Use the closed successful batch returned after subprocess completion
   (153–187, 297–301). Independently read the source using Python sqlite3
   with a file URI from Path.as_uri(), mode=ro and explicit close via
   contextlib.closing. Require integrity_check to return only ok, one batch
   with id 1 and integer version, and no journal, WAL or SHM. Record schema
   and complete rows in primary-key order for batch, job, slot and outbox.
   Never log blobs. Make three independent full copies under WORK with
   shutil.copytree, no hard links or followed symlinks. Require private
   0700 roots and 0600 state.db, distinct files and matching initial contents.
   Keep the existing empty private root missing check as well.
3. Prepare and verify each copy before invoking the CLI. Fail setup on any
   mismatch. Never count a setup exception as a CLI rejection.

   | Only change to the copy | Independent evidence after closing writers | Required reason |
   | --- | --- | --- |
   | Unlink just root-level state.db | lstat confirms absence, all other entries remain | `missing` |
   | Keep the exact offset-zero overwrite with `b"this is not a database at all"` | Read back prefix and unchanged suffix, require read-only SELECT from batch to fail with SQLITE_NOTADB | `corrupt` |
   | Update only batch.version for id 1 with a bound integer, require one affected row, commit and close | Fresh read-only connection passes integrity_check and returns the same schema and rows except that single integer, with typeof(version) integer | `unsupported-version` |

   Choose 2 if the observed supported value is 1, otherwise 1. Both fit
   signed i64. Use mode=rw for the update, never PRAGMA user_version.
   Compare logical rows to the source because a commit changes SQLite page
   metadata. Check all non-database entries against the source and exclude
   leftover sidecars. Close every verification connection before inspection.
4. Retain tree_digest (111–117). Add a sorted snapshot including the root,
   relative names, types, modes, identities, sizes and file bytes or individual
   SHA-256 values, including hidden files and empty directories. Reject
   symlinks and special files without following them. Ignore access times.
   For each case save the closed fixture snapshot. Immediately before and
   after **each** of two separate `run` calls on that same root compare to
   this baseline, including after a bad response. Never reset a changed
   baseline or rebuild the fixture between calls.
5. Use only `worker inspect --root DIR` without native permission. Reuse
   expect_reject (120–126) and parse (94–101). Require exit 2, empty stderr,
   one JSON line and exactly the object containing v=1, op=inspect,
   outcome=rejected and the single expected reason. Include mode, case,
   pass and actual reason in failure messages. This excludes fallback,
   child or job reports and leaked paths. Unchanged trees cover durable
   launch, repair and delivery effects. The direct return paths at 398–415
   contain no controller or spawn call. Snapshots alone cannot detect an
   unreported transient process or a write undone between observations.

## Reproduction on the base commit

The original gate passed both clean code and the isolated one-line
Version-to-corrupt mutant described below (blob prefix 94478c72 to f415bf58).
Both runs recorded 59 CLI checks and 55 replay gate passes. This reproduces
a false negative. No revised test or product change was made in this design
step. New-mutant rejection and clean implementation verification remain open.

All paths below are relative to the checkout. Each report has finished=true
and records the base commit above. Both mutant copies were dirty by design.

| Run | Shared builds including packages | Worker placement | Runner |
| --- | --- | --- | --- |
| Clean | 0 | 0 | 0 |
| First scratch attempt, copied Hako output link conflicted with scratch location | 1 | Not run | 1 |
| Fresh scratch outputs, same mutant | 0 | 0 | 0 |

Complete reports and logs follow in table order.

```text
.raven/completion/repair-worker-inspect-before.json
.raven/checks.rld1zv9w/builds.log
.raven/checks.rld1zv9w/verify-worker-placement.log
.raven/noko-placement-replay/check.uux3dwrt/summary.log

.raven/completion/design-control/mutant-baf0071beecf633a/completion/repair-worker-inspect-old-mutant.json
.raven/completion/design-control/mutant-baf0071beecf633a/checks.oqjpa10w/builds.log

.raven/completion/design-control/mutant-1a47a03cac460af4/completion/repair-worker-inspect-old-mutant.json
.raven/completion/design-control/mutant-1a47a03cac460af4/checks.hm8jgm6m/builds.log
.raven/completion/design-control/mutant-1a47a03cac460af4/checks.hm8jgm6m/verify-worker-placement.log
.raven/completion/design-control/mutant-1a47a03cac460af4/noko-placement-replay/check.wlkds22q/summary.log
```

## Discriminator and acceptance

Use the following foreground command in each tree. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before HOME changes, create
`mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP and clean only that
run on exit. Use the runner's private check HOME and machine slots.
Unset ODIN_CHECK_RELEASE and use the existing check modes. No live services,
UI, credentials, extra suites or optimized builds.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/repair-worker-inspect-checks.json verify:worker-placement
```

Keep distinct report suffixes for before, old-mutant and new-mutant.
Reuse the baseline and old-mutant evidence below for unchanged inputs.
In a disposable copy under TMPDIR with the revised gate, repeat exactly
the single change at cli_darwin.odin:412 from `"unsupported-version"` to
`"corrupt"` on the Version arm. Omit generated .raven and _apalache-out
links at all levels when copying. Give scratch Raven outputs their own
persistent directory below the original .raven and prepare fresh links.
Require successful builds and failure specifically on both unsupported
version probes with actual corrupt. A setup failure, timeout or other
failure is inconclusive. Discard the mutant and run the command above
on the clean implementation commit. Require exit zero, including both
reopens with their exact reasons, and retain all previous checks.

Keep mise.toml:1815–1846 intact, including package checks, fatal-memory
tests, actual debug CLI, loss at a confirmed launch, cancellation, resume,
link check, Lean audit, Quint witnesses and random traces, production replay,
negative controls, six mutants, consumer and dependency checks. Retain all
59 original CLI checks or their strengthened equivalents and all 55 replay
gate records. The deliberate CLI failure stops that task before replay,
so only the clean run establishes the full result. Record HEAD, scratch
diff, finished reports, full logs and final statuses for every attempt.
Independent design review precedes implementation. Independent implementation
review applies only to the checked commit. Leave failures open.
