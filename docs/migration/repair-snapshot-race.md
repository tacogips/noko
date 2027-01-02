# One clean revision per new completion slice

Base `5f3f9e4d9058f2664d64b34dec565f7bbaceb88a`. Change only
`scripts/migration/completion.py` and `scripts/migration/test_run_checks.py`
besides this design. The defect is in the coordinator. The Git cleanliness
requirement is correct. In particular, `completion_gate.py:34–49` stages
everything at design seal, so an inherited difference can become part of
the agent's commit. No submodule pin, workflow, proof or expectation changes.

## Evidence and causes

The slice reports nine old research paths with newer Git metadata during
the b06542b5 to 25fcf33a transition. I reproduced the mechanism locally on
the base above with pinned Python, a private HOME and a one-file Git fixture.
The parent loaded the actual coordinator from the fixture, intercepted cp
to control traversal order, stubbed mise setup and synchronously ran a second
Python process calling the real merge on a local topic. No live agent ran.
Complete probe logs relative to this checkout are below. Both exits are
intentional failing assertions against the baseline.

* `.raven/completion/snapshot-baseline.log`, exit 1. Copy item at 44c1a8f,
  merge, then copy .git. The clean source and returned target both named
  b042a5b, but target status reported M item and its bytes were old while
  HEAD:item was new content. The same probe returned a dirty source copy,
  removed a pre-existing draft and accepted a marker with the wrong id.
* `.raven/completion/snapshot-drift.log`, exit 1. Copy all of fa9b316,
  then merge before cp returns. Both status outputs were empty, but source
  was 75f73b9 and target was fa9b316.

In `completion.py:25,111–113,142–160` the mutex lives in one interpreter.
Another coordinator can change refs, index, working files and submodules
during cp. Even in one interpreter fetch runs outside the mutex. At
103–121 and 130–134 there is no captured source revision or cleanliness
check. Checkout and build can change the result, and the marker simply
adopts whatever HEAD is there. At 105–110 any marker grants resume and
any other existing directory is recursively erased. The marker is only
written later, so this also endangers another worker's in-progress copy.

## Invariant and repair

A new slice may enter Riela only after observing one full commit H in the
clean source before and after copying, in the clean independent copy before
branch setup, and in both repositories at final admission. Its slice.json
records that same H as base. A resume instead preserves the original base
and all later work. A cooperating root mutation and the copy interval must
be totally ordered. A manual Git writer does not honor advisory locks, so
reject observed drift even when both trees are clean. This guarantees a
validated snapshot at admission, not exclusion of arbitrary writes after
the last observation.

1. Add a context manager using a dedicated threading.Lock followed by
   fcntl.flock(LOCK_EX) on a freshly opened persistent file in the root's
   private Git directory (resolve with git rev-parse --absolute-git-dir).
   Use the same inode across processes for this root regardless of COPIES,
   HOME or Raven links. Never truncate, unlink or replace the lock file.
   Close in all paths, including exceptions. Keep LOCK for say only.
   Never nest LOCK and the new guard, reacquire the guard recursively,
   or hold it over logging, waiting for workers, mise, Riela or checks.
   Keep the check runner lock and shared four slots independent.
2. In run_slice replace the old merge mutex with one guarded block for
   fetch, ref assignment and conditional merge, including the clean
   precondition, conflict abort and recursive submodule update. Keep the
   fetch for unaccepted work. Factor this block into one callable entry
   for production and the regression, with an explicitly already-locked
   merge body. Preserve failure propagation and existing outcome handling.
   A waiter can now see either the entire previous tree or the completed
   merge, never the intermediate update.
3. Pass the expected piece into copy_checkout and move initial marker
   creation there. Under the guard distinguish an existing target using
   lstat from a missing one. Refuse symlinks including dangling ones,
   non-directories, nested or aliased source destinations and ambiguous
   paths. Never rmtree an existing target. Reserve a missing target by
   exclusive mkdir and copy the **contents** into it (retain same-device
   -cR and fallback -R, use ROOT with a trailing slash on macOS). To
   prevent a copied marker being mistaken for a resume even after a crash,
   copy into a private staging child of the reservation, strip inherited
   completion state there, then move the staged entries into the reserved
   directory under the guard. Do not publish a marker until final validation.
   On failure leave the unmarked reservation for inspection and report its
   path. Never reset, clean, replace or automatically retry over a draft.
4. Inside that copy interval capture H from ROOT immediately before cp.
   Require clean Git status before and after cp, checking HEAD against H
   around each status read. Use git status --porcelain=v1 --untracked-files=all
   --ignore-submodules=none with optional index writes disabled. Fail on
   command errors, staged, unstaged, untracked or submodule differences.
   Reject in-progress Git updates such as index.lock or MERGE_HEAD, including
   copied ones. Require a standalone target repository (own .git directory,
   matching top level, no parent fallback or shared Git directory). Check
   target HEAD and status against H before checkout can conceal differences.
   Preserve detach_build_links and remove only copied session data. Never
   traverse symlinked vendor or .riela parents for cleanup. Unlink copied
   output links before touching their contents. For a physical .raven remove
   only the staged copy of completion state, never the source. Reject shared
   output paths before writing through them and recheck after setup.
5. Release the guard for target-only checkout of slice/<name> at H and
   existing trust/build commands. Reacquire briefly for final validation.
   Require the same reserved directory identity, independent Raven output,
   expected branch, no intervening marker, and clean target and source at
   H again. If a merge advanced ROOT during build, fail explicitly as stale
   even if clean. Publish dict(piece, base=H) atomically without clobbering
   an existing marker (e.g. link a closed unique sibling temp file into
   place, then unlink the temp). Return directly to the existing Riela call.
   No failed preparation may launch an agent, create acceptance evidence
   or fall through to resume in that invocation.
6. For an existing directory require an independent repository on the
   expected slice branch, isolated output and a regular, readable marker
   matching the planned piece apart from its recorded base. Validate base
   as a full commit present in the source and an ancestor of target HEAD.
   Allow the normal dedicated Raven output symlink. Reject missing, malformed,
   unrelated or mismatched markers without modifying anything. A matching
   stopped slice can have dirty drafts, commits beyond base and a newer
   main checkout. Return it unchanged without checkout, setup, marker
   rewrite or a fresh-copy cleanliness requirement. Retain result reuse
   at 127–128 and session resume and retry at 54–89.

## Regression and acceptance

Add cases in `scripts/migration/test_run_checks.py`. Use temporary local
repositories and explicit Git identity, private HOME, no global/system Git
configuration, no credentials or remotes beyond local fixtures. Load the
module from the fixture or explicitly rebind every root including the
default cwd captured at line 36. Stub only external setup and agent calls,
with assertions on which were reached.

* In two independent Python processes exercise real snapshot and fetch/merge
  paths on the same root. Pause cp after copying old tracked bytes and
  before .git. Signal the merger by pipe. Instrument the contender's real
  flock with a nonblocking attempt and report contention before blocking.
  If it gets through, signal merge completion and finish copying metadata
  to expose the old failure. Require actual contention, release cp and
  let both finish. Arrange final admission after merge via a build barrier
  to assert stale refusal, then take a fresh distinct snapshot and assert
  clean new bytes. Also pause merge during submodule update and require
  the copier to wait. Use events with bounded deadlines, no sleeps as
  evidence, release barriers in finally and reap every child with checked
  status. Verify independent roots progress and setup can overlap root work.
* Independently invoke Git to compare source and target HEAD, marker base,
  porcelain output and tracked bytes against git show H:item on success.
  Bypass the guard with manual Git during cp for both logged schedules.
  Require rejection even if the target is clean but at a different commit.
  Inject source dirt before copy, target dirt before checkout and after
  build, and a clean target revision change during setup. Require no agent
  call or marker. Exercise failure release with a subsequent valid operation.
* Preserve sentinel bytes for unmarked directories, symlinks, malformed
  or wrong markers and concurrent same-name preparation. Check copied
  state cannot grant resume. Resume a matching dirty draft after a local
  commit and main advancement with unchanged marker, session and files.
  These negative cases catch the prior delete and unconditional return,
  while the positive case prevents a blanket rejection of existing work.

Run the full Python module once during implementation. Resolve the build
root before changing HOME, create a private run directory there and set
TMPDIR, TMP and TEMP to it. Set HOME inside the pinned interpreter before
loading tests so mise retains the inherited tool environment.

```sh
unset ODIN_CHECK_RELEASE
root=$(mise exec -- python -B scripts/odin_paths.py)
run=$(mktemp -d "$root/run.XXXXXXXX")
export TMPDIR="$run" TMP="$run" TEMP="$run"
mkdir "$run/home"
mise exec -- python -B -c 'import os,unittest
os.environ["HOME"] = os.path.join(os.environ["TMPDIR"], "home")
suite = unittest.defaultTestLoader.discover("scripts/migration", pattern="test_run_checks.py")
if not suite.countTestCases(): raise SystemExit("no tests discovered")
raise SystemExit(int(not unittest.TextTestRunner(verbosity=2).run(suite).wasSuccessful()))'
```

Clean up only that private run after exit. On the sealed commit the
verification step runs both gates together through the existing runner.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:parallel-checks verify:check-modes
```

Record each terminal exit and complete log path under .raven/completion.
Require successful complete evidence and independent review of the checked
commit. No exploratory full suite or duplicate pre-seal batch. The coordinator
retains the full integration run.
