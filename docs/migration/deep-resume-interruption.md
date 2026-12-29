# Interrupt the nested workflow at the durable sleep dispatch

Base `b4e3c877324c51876e5bdbaada6b6111a1180ce8`. This is a check defect shared by two cases. Change only `tests/step_combinations/check.py` in implementation. Leave the runtime, dependencies, fixtures, grant rules, proofs, mutation controls and gate definitions intact.

## Failure and reproduction

In `tests/step_combinations/check.py:345–355,591–610`, the three final bindings establish the run tree. The extra second and a live process do not establish which step is open. In particular the leaf can still have its first literal dispatched without completion. The observer from d1249ca2 correctly distinguishes final bindings from transient files. Its result is necessary but insufficient for this kill.

I used the existing runhost driver with the fixture's private HOME and fake engines. In a one-off Python probe I wrapped the initial Popen to pass the two cut pipes described below, and wrapped the real binding wait to read the frame after sampling. I left the one-second wait, kill, denials and resume assertions in place. For each occurrence I ran both unmodified case bodies once with fresh stores. Holding the coordinator simulates a delayed producer deterministically. The original flaky runs did not record their exact cut.

| Driver dispatch occurrence, attempt, revision | Three bindings | deep | changed |
| --- | --- | --- | --- |
| 6, 1, 3 | yes | Line 619 resume exited 1, ambiguous. Line 621 saw zero plugin and container marks. | Line 633 restored resume exited 1, ambiguous. |
| 7, 2, 6 | yes | Zero assertion failures | Zero assertion failures |

Both failures reported decisive `[3,2,0,0,4]` and ambiguous mid and deep calls. Both denials and stopped-store checks held. The later cut is diagnostic evidence only. The combined probe exited **1** because it includes the failures.

Complete logs relative to this checkout are `.raven/design-build.log` (exit 1, missing prepared TLS), `.raven/design-link.log` (exit 1, missing SQLite archive), `.raven/design-driver-build.log` (exit 0 after offline TLS preparation and local pinned SQLite build with C optimization disabled, Odin mode from `scripts/check_modes.py`) and `.raven/design-cuts.log` (exit 1, all four observations). No sealed checks ran in design.

## Recovery invariant

Require the leaf literal closed, its sleep durably dispatched and uncompleted, both ancestor calls outstanding and no downstream effect started. The fixture is a serial chain (`check.py:138–142,595–598`). Root literal, data and call account for dispatches 1–3, middle literal and call for 4–5, leaf literal for 6 and sleep for 7. In the fresh leaf, creation is revision 1, literal reserve/dispatch/complete reach 2/3/4, and sleep reserve/dispatch reach 5/6. Attempt 2 belongs to sleep. Keep this mapping next to the assertion and review it if the fixture changes.

`odin/flowcore/kinds.odin:21–31` and `plan.odin:142–150` give literal the zero Never rule and sleep and workflow Always. `odin/runstate/command_step.odin:11–21` requires every outstanding dispatch to qualify for repeat within budget. `odin/runstate/transition.odin:293–324` respects stop priority and freezes an uncertain recovery. `odin/runhost/call_host_darwin.odin:313–332` propagates an ambiguous child as uncertain. Zero external marks do not authorize replay. Keep that behavior. The intended boundary is precisely the dispatched sleep in `odin/runhost/data_step.qnt:39–42,98–109,148–153` (crash_dispatched_run), with the existing grant check on recovery. This tests the durable state before worker start. It makes no claim about observing a thread inside the timer loop.

## Implementation

1. Keep `live_bindings`, `wait_for_deep_bindings`, all stopped evidence checks and their pure controls. In `deep_tree` replace the one-second guess with a second mandatory condition. Use the existing driver protocol in `odin/runhost/cuts_darwin.odin:69–74,172–201,317–325,338–383`. The coordinator records the event, commits the append and successfully publishes its receipt before `cut_after_receipt` (`odin/runhost/coordinator.odin:174–176,199–238`). It blocks for a reply there. This prevents advancement even if the observer is descheduled. Both process cases and their mutants already use RUNHOST_DRIVER (`mise.toml:7458–7476`, `tests/step_combinations/mutations.py:37–49`). Leave public CLI pairs alone.
2. Create fresh event and reply pipes per invocation. Pass only event-write and reply-read via `pass_fds`, set `RH_CUT=<event-write>,<reply-read>` and `RH_CUT_ARM=cut_after_receipt/dispatch/7` only in the initial child's private env. Preserve argv, streams and cwd. Close the parent's copies of child ends immediately. Keep reply-write open without sending anything until the child has been killed and reaped. Use scoped cleanup for every descriptor including partial setup and spawn failures. Follow the framing example at `tests/dynamic_fanout/check.py:496–535`, retaining the external SIGKILL here.
3. Share the existing absolute monotonic 600-second deadline across the binding wait and frame read. After the complete sample, use bounded select and exact reads accumulating fragments. Require exactly the 128-byte ASCII frame `ready <child.pid> cut_after_receipt dispatch 7 2 6` padded with spaces to byte length 127 and terminated by LF. Check the deadline and child liveness again after reading. Revalidate the three live bindings against the first sample and require equality before accepting readiness. Keep the first sample for stopped comparison. The driver's own 60-second reply timeout fails closed. EOF, timeout, early exit, I/O error, changed bindings or any wrong frame must fail the case with stage and observed evidence. Never infer readiness from stopped files.
4. Kill the same child immediately at the validated barrier, drain and reap with bounded communicate in cleanup, and require the actual return code to be negative SIGKILL. On any failure still terminate and reap, close pipes and fail before attempting resume (`expect` alone accumulates errors). No reply, simulated exit, retries, extra delay or runtime hook. Check zero plugin/container marks after the kill and after denial. Preserve the complete stopped snapshot, grant, endpoint denial and changed-plugin denial with byte-identical stores, restoration, strict exit 0 and succeeded cause. Keep the original deep exactly-once assertion and add the same one-per-effect check after changed restoration. Preserve the diagnostic substrings for U7 and U14 (`mutations.py:98–100,119–121`) and case summaries.

## Regression and acceptance

Extend the pure group beside `pure_deep_poll` (`check.py:800–972`). Exercise the combined decision with complete valid bindings and a live child but no frame through deadline. The old predicate accepts this state after one second. Require failure. Supply the observed earlier frame `dispatch 6 1 3`, wrong PID, point, op, occurrence, attempt or revision individually, truncated EOF, bad padding, exit or deadline during the last read and binding loss during the wait. None may authorize a cut. A fragmented exact frame with stable bindings must succeed. Use controlled clocks and pipes or scripted reads without real sleeps. Keep the original binding-only tests including their positive sample. Both real cases must pass once at the pinned cut. The earlier frame is a negative control, never an alternative success outcome.

For focused development use the unoptimized driver built with the flags at `mise.toml:7458` and private scratch per AGENTS.md. With `driver` pointing to that artifact under .raven and `scratch` the private run directory, run

```sh
mise exec -- python -B tests/step_combinations/check.py pure "$scratch"
mise exec -- python -B tests/step_combinations/check.py case deep "$driver" "$scratch"
mise exec -- python -B tests/step_combinations/check.py case changed "$driver" "$scratch"
```

Leave ODIN_CHECK_RELEASE unset. The automatic sealed verify node runs the following batch once, retaining every package check, proof, model, replay, real process case and mutation control. Require complete logs and final zero status on the reviewed commit. Integration owns the full --all run.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:step-combinations verify:check-modes verify:safety
```
