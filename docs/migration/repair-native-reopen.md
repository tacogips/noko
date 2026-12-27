# Retire a reopened unattended session after a late stop

Design for Noko `12071de5801000a7d695dcb96b3fb52a2e8bf310`. **A driver defect is reproduced. Attribution of the intermittent native refusal remains open.** The repair below makes teardown deterministic for a specific adverse observation. It cannot turn an unsafe process observation into a successful run.

## Baseline and limits of the evidence

The supplied sealed run at `6bb7a7bbdc8ecea63c86d300f743d3f00f784a75` exited 1. Its complete log is
`/Users/taco/noko-recovery-20261227-0838.1rUWluyB/raven/r1-repair-log-writers-4d2da864e9fbcff0/checks.o7vzqzc_/verify-app-shell.log`.
I compared the Git tree IDs for tests/app_shell, odin/appshell, odin/appmodel and odin/appscreens/runs and the Emaki gitlink between that checkout and this base. All match. The native part reported Bad_Config, one frame, one Ended, zero failed attempts, zero shown and zero forbidden. The 248 later successes in the supplied evidence do not refute a scheduling failure. No repetition loop is proposed.

The expectation at `tests/app_shell/check.py:390–393` is correct. The fixture has no service worker (driver/main.odin:65–75). It counts one new, acknowledged generation per attempt, closes the first, requests reopen only from Idle after Ended, then quits on the second (210–240). The shell clears the old window on Ended and returns the decided action (odin/appshell/shell.odin:466–474,524–537). A refused Open itself owes Ended (resident_driver.odin:145–159,603–605). A genuine timeout has a different failure. One successful Ended does **not** tell us whether the second attempt was admitted.

## Reproduction and cause

The dependency is `vendor/emaki` at `30558f1ddf7c26d03f45f2a39cad67ac9041cc10`. Its `odin/gekko` symlink resolves to the nested gitlink `vendor/emaki/vendor/gekko` at `23b2d637b78ace30fc09cc51019598c2ea52d1b9`. Paths in this section are relative to that Gekko root.

I used a private scratch copy of window, the existing windowless Rdu_Scn fake, and a single inline Odin test. No native state was changed. In the fake branch of rdu_verify only, after one Ended, feed one synthetic reading with exists=true, policy=-1 and the remaining fields zero through unattended_facts_inert, recording the refusal as at window/resident_unattended.odin:188–194. This is an input to the experiment, **not a measured policy value**. Open on Idle, Close on Live, Wait on Ended. Select either the first Idle check after Ended or the third Live check of epoch 2. The three Live checks are rdu_started, rdu_top and the check immediately after rd_boundary. No elapsed-time condition is involved.

| Schedule | Starts / init / close | Live callbacks / Ended | Last Ended | Final state |
| --- | --- | --- | --- | --- |
| Idle refusal, both versions | 1 / 1 / 1 | 1 / 1 | None | Closed, Bad_Config with facts |
| Late Live refusal, base | 2 / 2 / 1 | 1 / 1 | None | Stopping, bad=true, Bad_Config with empty diagnostic |
| Late Live refusal, scratch repair | 2 / 2 / 2 | 1 / 2 | Bad_Config | Closed, bad=false, Bad_Config with facts |

Complete logs for `odin test "$run/window" -vet -o:none -define:ODIN_TEST_TRACK_MEMORY=true -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_INLINE=true -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_NAMES=reopen_probe` with output under .raven, using Gekko's check_modes.py binary mode, are `.raven/completion/before.log` (exit 1) and `.raven/completion/after.log` (exit 0) in this checkout. The scratch source was removed. These are callback counts, not measurements of Metal frames. Neither this probe nor the historical JSON identifies the actual refused fact. In particular, the historical driver never printed result_diag. The idle case is a valid fail-closed outcome with indistinguishable aggregate counts.

**Product defect.** At window/resident_driver.odin:692–701 the loop services the boundary and then checks the contract again. A new violation here calls rdu_latch (resident_unattended.odin:152–166,208–211), fails the live window, observes Stop and latches Quit. The phase is now Stopping at depth zero. The switch at resident_driver.odin:701–725 treats this reachable state as an internal contradiction. Lines 687–691 force Done and xf. resident_unattended.odin:317–329 returns bare Bad_Config, bypassing the recorded diagnostic. Lines 381–387 then free an unquarantined driver without retirement. This loses host close and Ended and can invalidate storage still referenced by Metal. No outstanding GPU work was required to demonstrate the missing close.

## Minimal repair and invariant

In Gekko `window/resident_driver.odin` snapshot whether the phase is Live immediately **after** rd_boundary and before rdu_check at 697. Immediately after that check, continue the outer loop only if it was Live, is now Stopping and the unattended quit latch is set. This is the only scratch production change. The latch suppresses further validation and client turns while the next boundary observes and unwinds. The original impossible-state trap remains for any persistent Stopping or other contradiction. Do not repeat Open, re-read to discard a refusal, clear quit, relax policy, skip a check or release directly.

Every admitted attempt owes exactly one Ended. A live violation must stop with failure and retain the first failure. At depth zero detach once, freeze submission, wait for completion before host close and reverse release, then deliver Ended. Persistent debt at the rechecked deadline follows existing quarantine with storage and run claim retained. See resident_driver.odin:479–557 and resident_unattended.odin:273–315. The relevant reviewed rules are tests/resident_unattended/Contract.lean:81–122 (violate_never_clean, first_failure_kept, quit_absorbing, idle_returns_failed, live_stops_with_failure) and lifecycle.qnt:99–126 (violate from Live enters phase 3, step drains or retires, endedNext terminates under quit). They cover decisions. The missing link is scheduling the next step in rd_run. Keep all proofs, replay, bounds and mutations intact.

## Regression and exact edit scope

* Gekko `window/resident_unattended_test.odin` and `tests/resident_unattended/check.py` add and register the two-schedule regression in UNIT_TESTS. Drive actual rd_run. For a deterministic seam, in `window/resident_unattended.odin` use test-build-only per-Rdu scalar fields in the fake branch only, selecting the scripted sample above. No global counters, native calls, retained pointers or changed real observation path. Assert the sample fired at the intended phase and epoch, successful first Ended, exact table counts, first failure and diagnostic, closed state, no bad/xf, no third admission and no second Live callback. Check the failed second Ended belongs to epoch 2. Keep the unmodified two-clean-cycle control, existing delayed completion and quarantine cases. Removing the new loop guard must fail the late case at Ended and close pairing. The inline schedule is the minimized regression, not a generated ITF trace.
* Noko `tests/app_shell/driver/main.odin:199–208,210–240,256–263` currently loses the evidence that distinguishes these cases. Keep the six original stdout fields unchanged. Record by value the last callback phase and attempt, last returned action, reopen request and last Ended attempt. On failure print these and the original bounded window.result_diag(&result) to stderr before returning, explicitly distinguishing empty diagnostics. Do not sample AppKit again or dereference the retired window. Preserve callback owners and the failure cleanup guard. No new threads or FFI.
* In `tests/app_shell/check.py:344–362,390–393` use the same Box.run once for native, parse its stdout with harness.read_objects as before, and include bounded captured stderr in the assertion context. Box.driver currently discards stderr on exit zero. Keep exact single-record equality with None, 2, 2, 0, 0, 0. Exercise the assertion helper with the historical failure and a sentinel diagnostic, requiring rejection with the sentinel present. A clean record still passes. This control fails before diagnostic forwarding. Never accept the synthetic failed case as a successful native session.
* Only the four Gekko files above, Emaki's vendor/gekko gitlink, Noko's vendor/emaki gitlink, these two Noko fixture files and this design are in scope. No edits to shell, application, unrelated pins or gate definitions. Test the working dependency and consumer before committing inside Gekko, then record its tested commit inside Emaki and finally update Noko. No push.

## Verification plan

Keep ODIN_CHECK_RELEASE unset. Use inherited internal roots, private HOME and scratch, foreground and one job. Use only never-visible unattended native scenarios. No ordinary resident GUI suite. For a focused red/green probe use the window test command above against the changed package with its registered test name and private .raven output. Use odin check for vet-only work.

The Noko runner loads the task table relative to its own file. For dependency tasks select the corresponding local root in the same runner in memory, without changing the checkout or bypassing its slot, shared build, HOME or report handling. Ensure each dependency has its local .raven directory and the pinned offline tools and safety base available. From Noko run sequentially:

```sh
mkdir -p vendor/emaki/.raven vendor/emaki/vendor/gekko/.raven
mise exec -- python -B -c 'from pathlib import Path; from scripts.migration import run_checks as r; r.ROOT=Path("vendor/emaki/vendor/gekko").resolve(); raise SystemExit(r.main())' --jobs 1 verify:resident-unattended verify:safety
mise exec -- python -B -c 'from pathlib import Path; from scripts.migration import run_checks as r; r.ROOT=Path("vendor/emaki").resolve(); raise SystemExit(r.main())' --jobs 1 verify:safety
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:app-shell
```

Gekko's verify:resident-unattended includes the real never-visible sequence, recovery, invalid admission, singleton and stall consumer, unit selection, Lean, Quint, replay and mutation controls. The Noko consumer uses Emaki's actual import path. Keep complete reports, logs, exit statuses and tested revisions. Block on unavailable gates. For sealed verification batch once:

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:app-shell verify:safety verify:packages
```

Full integration belongs to the coordinator. These gates have not been run during design. A clean native execution proves that execution only. Keep the intermittent trigger open pending evidence from a real refusal or a causal witness for its source. The demonstrated teardown fix alone cannot guarantee two successful frames under a rejected observation.
