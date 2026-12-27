# Native Runs bar after cancellation

Base `cbe14e32e48da0d6880bed230b7c63e154a91712`. The only implementation files are
`odin/appscreens/runs/view.odin` and `odin/appscreens/runs/runs_test.odin`.

## Authority and invariant

The operator controls in `a5e62e1:design-docs/specs/design-gpui-desktop.md:239–245`
and the race in `docs/migration/deferred.md:21–22,40–48` concern an exact execution.
For a selected run N, once its published row is Completed, Cancelled or Failed,
the bar must name N and that same result, including before a matching reply,
after it, and on reconnect. A request acknowledges intent. It cannot determine
which result won. While N is live, retain the existing request text for N.
Changing selection must never transfer feedback or authorize a second send.

Keep I5 of `docs/migration/noko-app-shell.md:138–140` and
`odin/appshell/decide/confirm.odin:37–68` intact. A drawn, confirmed live prompt
permits one send. Only the matching nonzero ticket consumes Sent. A terminal
publication can change the display while that ticket remains outstanding.
This is a projection of the current snapshot and confirmation. No new engine
transition, proof assumption or change to the confirmation model is needed.

## Reproduction and diagnosis

I extended only a temporary copy of the offscreen `cancel_flow` fixture with
running 4 then 5, clicked 5 and confirmed, began the queued action, and held
the byte returned by `reader_act`. I varied delivery through `hub_finish_action`
and publication through `f.kinds[5]` plus `fed(.Published)`, drawing between them.
The production consumer was unchanged. The focused test exited 1 with these
assertion failures.

| Sequence | Observation | Product cause in view.odin |
| --- | --- | --- |
| Requested then Completed or Cancelled | Correct row, stale requested message, missing terminal bar | 209–221 gives any saved note priority. Data at 390–392 only retracts an armed prompt. |
| Completed or Cancelled then Requested | Missing terminal bar even before release, stale request after release | 211–213 prefers Sent to the row. At 393–397 a valid ticket always installs the note formatted at 281–292, even with a terminal row already present. |
| Select running 4 while 5 is Sent, then release | Missing `Run 4: Running` both times | 296–301 clears existing text only. Sent uses the old run without comparing selection and the late reply repopulates the unkeyed buffer at 41–42. |

The live Requested assertion, exact action, one call for 5, terminal row titles
and absence of the terminal Cancel label held. The original checks are correct.
`runs_test.odin:791–860` stops at live acknowledgement and a repeat click.
`tests/app_shell/check.py:464–507` checks the offline held run, driver rows,
exit and untouched neighbor files. Neither covers these later bar frames.

The store forwards the number unchanged (`store_darwin.odin:71–84`).
`odin/runhost/instance_darwin.odin:179–204` distinguishes Pending_Cancel
from an observed terminal report. `reader.odin:284–304` marks the run for
reread and 130–155 maps durable causes into row state. The row already uses
`runhome.state_title` at `view.odin:176`. Leave this path and its grants alone.

### Local evidence

Complete logs relative to this checkout, in order of execution.

* `.raven/completion/runs-missing-tls.log` exited 1 before execution, missing generated TLS.
* `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:http-tls build:hako-sqlite` exited 0, `.raven/checks.df8fw646/builds.log`. Preparation only, zero checks.
* `.raven/completion/runs-missing-examples.log` exited 1 before execution because the scratch tree lacked the workflow example. Linked the checkout's examples into scratch.
* `.raven/completion/runs-baseline.log` exited 1, one test ran and failed with the twelve assertion failures above. This is the negative baseline. No acceptance result is claimed.

## View changes

1. Keep the fixed text buffer. Add a scalar `note_run: u64` and a flag distinguishing
   cancellation status (Requested or Settled) from diagnostics. Zero length means
   absent. Set both fields on every write, including queue refusal at 315–316.
   Clear all metadata with the length on selection change and successful arm
   (296–301, 338–341). Keep every existing string and fallback code.
2. In Outcome capture the original run before `step`. Always perform the existing
   ticket transition. Only install feedback if it changed state and that run is
   still selected. For Requested and Settled skip installation if the current
   selected row already satisfies `ended`. On Data discard an existing status
   note for that selected run when its row satisfies `ended`. Use the existing
   revision-aware `row_at` and check data and found before indexing. Keep the
   armed Data rule. Never clear Sent early or post from Data, Outcome or draw.
3. In `draw_bar` keep the prompt path. Reuse its ordinary selected-row lookup at
   206–208. For a found `ended(row.state)` render `Run %d: %s` with the row's
   number and state title ahead of Sent, status text and any question. If a
   matching refusal diagnostic exists, retain it alongside the result in the
   same line after the title using the local text buffer. Otherwise the terminal
   line is exactly the ordinary title. For other rows show a nonempty note only
   for its owner, then the existing Sent text only when `confirm.run == selected`,
   then the existing question or row fallback. Preserve empty/loading behavior
   without inventing a result. Use `ended` in `runs.odin`, since missing,
   Unreadable and Not_Recorded do not establish a terminal decision. Preserve
   the entire button guard at 223, including global Sent exclusion.
   Keep no borrowed row, label or snapshot pointer across calls.

## Regression in the existing cancel_flow

Keep all original assertions and the 23-test package count. Call private helpers
from that test with fresh Fake and Rig per case. Use the existing checked add,
rig_open, fed, draw, press, turn and rig_close helpers. Close each rig once
before freeing its fake. No worker, sleeps, visible windows or real provider.

* Start running 5, select and draw it, arm, draw Ready and confirm once.
  Require one queued VERB_CANCEL for key 5 with the Sent ticket. Begin it once,
  call reader_act once, require Requested and hold that code. Draw the live
  `Cancelling run 5…` frame. Keep the same ticket through intervening Data.
* Cross Completed and Cancelled with both orders below. Include Failed as a
  third terminal row to distinguish it from a failed request. Use independent
  literal expected titles. In reply-first, finish the original action, turn,
  draw and require `Cancel requested. Run 5 stops after its current work.`
  again after a still-running unchanged refresh. Then change the fake kind
  and require a Published read. In data-first, change kind and publish while
  holding the reply, draw and check the terminal frame while still Sent.
  Finish that action with its saved code, turn and check the frame again.
  In both orders require Idle after the matching outcome.
* At each terminal checkpoint require the standalone row label and exact
  bar label such as `Completed` and `Run 5: Completed`, neither provisional
  string, no Cancel run label and no KIND_CANCEL target via barcheck.bar_targets
  with fits true. Repeat after a full unchanged refresh and after opening a
  fresh rig and reader over the same fake, publishing and selecting 5 again.
  Require one call total, cancelled key 5 and no queued repeat throughout.
* Separately add running 4 before 5. Select 4 after beginning 5 and before
  finishing it. Require `Run 4: Running` and neither message for 5 before
  and after delivery, no second post, and the original ticket consumed.
  Preserve the selection-clear control by also moving away after live Requested.
  Check matching Unavailable, Failed and queue refusal text remains visible
  on a live selection. Keep wrong-ticket rejection and the existing prompt,
  low-window, double-click and mutation controls.

## Evidence for implementation and verification

Use inherited internal roots, offline fixtures, release variable unset. Resolve
`root=$(mise exec -- python -B scripts/odin_paths.py)` before changing HOME.
For focused execution use a private `mktemp -d "$root/run.XXXXXXXX"` directory
for TMPDIR, TMP and TEMP, a private HOME inside it, and clean only that run.
From the checkout, run the extended test before changing the view and again
after the fix. Save full output and final exit separately for each input.
The baseline must fail on the rendered contradictions and the repaired run
must pass all controls.

```sh
unset ODIN_CHECK_RELEASE
mode=$(mise exec -- python -B -c 'from scripts.check_modes import tool; print(tool())')
mise exec -- odin test odin/appscreens/runs -vet "$mode" -define:ODIN_TEST_THREADS=1 -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_NAMES=cancel_flow -out:.raven/completion/runs-cancel-test
mise exec -- odin check odin/appscreens/runs -no-entry-point "$mode" -vet-nil-deref -vet-uninitialized -vet-atomic-access
```

On the sealed commit run once together with the runner's isolation and log
each final exit and complete log path.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 verify:app-shell verify:safety
```

Retain all gate dependencies, Lean, Quint, replay, mutation controls and harness
expectations. Leave the driver, shell harness, instance settings, dependencies,
verdicts, ledgers and workflows untouched. The coordinator owns integration
`--all`.
