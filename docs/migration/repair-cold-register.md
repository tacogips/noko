# Concurrent first registrations on Darwin

Design against d3d27e5a873506388fee37f45a2c9943a89260d1. Product defect.
Keep the expectation in docs/migration/noko-run-defaults.md §11 H and
tests/run_defaults/cli_check.py:345–362. Four distinct valid registrations
on one empty private HOME must each print their own ID and succeed. A
fresh list must find all four. No writer has a conflicting head.

## Reproduction and evidence

Local paths below are complete checkout-relative logs under .raven.
The b9ae98de report is background only. On this checkout, with release
unset, mise exec -- python -B scripts/migration/run_checks.py build:noko-check
exited 0 (.raven/cold-build.log and .raven/checks._yna5hj3/builds.log,
build only). Calling cli_check.one(case_h) 40 times with that binary
passed 40/40, exit 0 (.raven/cold-H.log). Ordinary scheduling can hide this.

For diagnosis I built a debug CLI in a temporary sources.scratch_tree
using check_modes.tool() and stderr markers at the returns and calls below
(.raven/cold-instrument.log, exit 0). The first launch wrapper incorrectly
passed binary twice to list (.raven/cold-race.log, exit 1, round 44
shows the w4 registration failure). A subsequent launcher quoting error
failed before exec (.raven/cold-barrier.log, exit 1). Neither is a passing
test or used for the counts below.

With the corrected ready barrier, unchanged H assertions and the unmodified
check CLI for list, .raven/cold-ready.log exited 1. Rounds 26 and 39 of 40
failed on w2 (lines 126 and 191). In 48 child traces the initial create-open
of the config lock failed with ENOENT. In 46 the fallback eventually
succeeded. In the other two the child exited 1 with empty stdout and
Invalid_Input. The ID depends on scheduling. The decisive sequence was

1. Root resolution succeeded (odin/cmd/noko/workflow_register_darwin.odin:152–160,
   odin/approot/open_darwin.odin:128–135). Both presence checks were false.
   Root descriptor checks in odin/catalog/binding_darwin.odin:6–15 passed.
2. In odin/catalog/owner_darwin.odin:23–24, Init entered acquire_writer
   for catalog.authority.lock. On this Darwin checkout the concurrent
   openat with CREAT returned a negative fd and ENOENT
   (odin/catalog/identity_darwin.odin:98–101). This is before identity
   validation or flock. A lock entry can already be visible on the next
   lookup even though nobody has initialized the database. No assumption
   about the kernel's internal cause is needed.
3. The returned Invalid_Input is ambiguous. odin/cmd/noko/default_catalog_darwin.odin:140–149
   treats it as a lost Init and tries Existing once. When a peer already
   held the config flock, Existing returned Busy and the bounded wait worked.
   In the failure, Existing **won both locks** before the creator acquired
   the config flock. It tried to open catalog.sqlite without CREAT
   (identity_darwin.odin:79–82, owner_darwin.odin:38–39), got ENOENT and
   returned Invalid_Input. The CLI printed it at workflow_register_darwin.odin:160.
4. The failing child never read authority, opened SQLite, looked up ownership,
   constructed an expected revision or applied a change. Successful peers
   returned None from sql_open_private (owner_darwin.odin:53–54), including
   its zero-timeout BEGIN IMMEDIATE (sqlite_darwin.odin:258–259). The
   observed Busy was at the config fence. Changing SQLite timeouts or
   retrying apply cannot address this failure.

In a disposable instrumented copy with just the extra open described
below, 51 child traces took that branch and obtained a descriptor.
40/40 rounds passed (.raven/cold-join.log, build and probe exit 0).
This is preliminary evidence only. Both scratch builds logged a duplicate
SQLite archive linker warning. No dependency change.

## Change and invariant

Use odin/catalog/design.md:102–136 and the default wait contract in
docs/migration/noko-run-defaults.md §6.2. A lock file is coordination
state. Its existence says nothing about authority or a committed schema.
Only one validated lock owner may initialize or use the store at a time.

* In odin/catalog/identity_darwin.odin:98–109 keep the existing create-open.
  Only when fd < 0, capture errno immediately. Only for ENOENT perform
  **one** openat of the same leaf relative to the same verified parent
  with RDWR, NOFOLLOW and CLOEXEC, without CREAT or EXCL. No sleep,
  unlink, chmod, replacement or loop. If that fails or the first failure
  had another errno, return the original invalid result. Apply this only
  to acquire_writer, never open_candidate, authority or input files.
* Send either successful fd through exactly the same validate_identity,
  nonblocking exclusive flock and file and parent sync. Require matching
  device/inode, effective UID, single link, regular file and exact 0600.
  Close the owned fd once on rejection, surface cleanup failure as
  Write_Failed, and transfer it once on success. Keep config before store.
  A contender that wins still executes its original Init under both locks.
  A loser gets Busy and the default CLI rechecks presence with its existing
  20 ms doubling delay, 200 ms cap and 10 s budget. Explicit roots still
  make one Existing call. No new retry of any catalog error.
* Leave the existing stale Init to Existing path intact for a peer that
  finished between observation and acquisition. Init still requires absent
  authority and exclusive candidate creation. Existing still checks the
  complete binding, candidate identity, application ID, layout and stored
  authority (owner_darwin.odin:30–63, sqlite_darwin.odin:275–276).
  Neither path repairs a partial or unrelated catalog. Keep the candidate
  and both locks until SQLite closes, retaining all on failed SQLite close
  (owner_darwin.odin:93–104). No change to root access, CLI or SQL.
* Keep registration facts, duplicate/deleted/user ownership refusals,
  request identity, receipt lookup and readback under that owner
  (workflow_register_darwin.odin:115–135,164–193). Import requires empty
  expected state. Update requires the bound authority, ID and positive
  sequence, then exact head comparison under BEGIN IMMEDIATE
  (catalog/change.odin:9–22, apply_darwin.odin:19–38 and
  prepare_darwin.odin:50–66 under odin). Preserve Conflict, Unauthorized,
  Invalid_Input and uncertain commit outcomes without replay.

## Regression and verification

Only other edits are odin/catalog/identity_darwin_test.odin and
tests/run_defaults/cli_check.py. No new production hooks or global flags.

1. For deterministic coverage factor the portion after the first open into
   a package-private helper taking parent, name, initial fd and saved errno.
   Production passes the real result (ignore errno on success). Extend
   candidate_and_writer_acquisition at lines 78–86. Supply -1, ENOENT with
   the real private leaf already locked. Require -1, Busy. After releasing
   the first owner once, the same input must acquire the same inode and
   exclude a second open until close. With the original immediate rejection
   both assertions fail. Also require rejection for EACCES even with a good
   leaf, an absent leaf (still absent), symlink, hard link and wrong mode
   (unchanged). Check releases and avoid a deferred second close. Keep
   existing schema, authority, stale head, access and close-state tests.
2. Retain H verbatim in effect, including its ordinary launch. Add a second
   fresh Box run in H with the same documents and assertions, using a ready
   barrier. Start all four private-environment children via sys.executable
   -IB -c, each announcing readiness on a pipe, waiting for a release byte
   then execv of the real CLI. Read all four ready bytes before releasing
   any. Keep synchronization bytes separate from command output, bound
   waits, close pipes and kill and reap every outstanding child even on
   partial launch. No sleeps, pre-created catalog, retry of failed children
   or serialization. Keep the listing check and additionally require clean
   stderr for the new uninstrumented run. The process race is probabilistic,
   so retain the deterministic test even if the baseline happens to pass.
3. With the test additions first and again with the fix, build the matching
   CLI once via the build:noko-check command above. Resolve root with
   `root=$(mise exec -- python -B scripts/odin_paths.py)` before changing
   HOME. Use a private `mktemp -d "$root/run.XXXXXXXX"` for HOME, TMPDIR,
   TMP and TEMP inside the mise environment and clean only that directory.
   Run the following focused command **40 times per version** with a fresh
   private scratch subdirectory each time. Record every exit and full log
   under .raven, including failures. H uses no driver. This gives 40 ordinary
   and 40 synchronized groups per version. Require all post-fix groups and
   listings to succeed. Run the deterministic test on both versions with
   the same fatal-memory settings as test:catalog.

   ```sh
   mise exec -- python -B tests/run_defaults/cli_check.py "$PWD/.raven/check/noko" "" "$scratch" --only H
   ```

   Also exercise a held config lock and held store lock separately on a
   valid private catalog, verifying Busy and successful acquisition after
   release. Check database-only, authority-only, mismatched binding and
   invalid source refusals without new publication. Preserve all existing
   unsafe-root cases and durable initialization crash cuts. Use odin check
   for vetting alone with -vet-nil-deref -vet-uninitialized -vet-atomic-access.
4. After independent review, the verify stage runs the complete focused
   batch once on the sealed commit. Preserve all proofs, counts, negative
   controls and mutants. Record runner exit and complete per-task logs.
   Integration owns the full suite. No sealed checks are claimed here.

   ```sh
   mise exec -- python -B scripts/migration/run_checks.py verify:run-defaults test:catalog verify:catalog-durable verify:safety verify:check-modes
   ```
