# Noko adapter: implementation round 2

Role: implementation and tests only. I did not edit `design.md`,
`design-review.md` or `proofs/Adapter.lean`, wrote no Lean, and changed nothing
outside `odin/adapter/`. No dependency, vendor, CLI, `mise.toml`, harness
(`tests/adapter_consumer`) or git change. No delegation.

## Verification status (read this first)

**I could not run any gate.** The shell refused `mise run test:adapter`,
`quint test` and every scripting command (`This command requires approval`), and
I did not look for a wider permission. All edits were made with Edit/Write and
reviewed by reading. There is no log or exit status for this round.
**The coordinator must run, in the foreground, with logs under
`.raven/noko-adapter/`:**

1. `mise run test:adapter`
2. `mise run test:adapter-consumer`

Parts I am least sure of are listed under "Risks to check first".

## Findings of review.md and where they stand

| Finding | State |
|---|---|
| F1 `claude_test.odin:21` slices a constant | Already fixed in the tree (`path := FIXTURE`, then `path[:i]`). No change made. |
| F2 callbacks before the authorization is spent | Fixed, `run.odin` (below). Regression tests added. |
| F3 over-strong S10 in `adapter.qnt` | Fixed, transition property (below). |
| F4 `implementation.md` stale | Superseded by this file. `implementation.md` still describes round 1 and says nothing ran. |
| F5 dangling stack pointers in globals | No package-level `leak_probe`/`reenter_*` exists in the tree: the state is already in `Collector` fields on the test's stack. The new reentry tests use a stack `Reentry` struct. No global holds a pointer. |
| F6 `OutOfMemory` masked by `Driver_Cancelled` | **Not changed.** D4 before D5 is in the approved design and in Lean (`classifyAdmitted`). Reported for Opus below. |
| F7 hardening items | Not done: outside the scope of this round (nil `auth`, `f64` clock math, replay casts, test visibility). Listed for a later round. |

## 1. Reentrant clock and cancel (`run.odin`, `run_step_core`)

Defect: `read_clock` and `admission_reason` (its cancel poll, check 18) ran while
`auth.state` was still `.Fresh`. A callback that called `run_step` with the same
`Authorization` therefore dispatched a real nested worker.

Change, in order:

1. `machine_auth := auth.state` is a private copy of the pre-admission state.
2. If it was `.Fresh`, the caller's `auth.state` becomes `.In_Flight` **before**
   any callback.
3. Only for a fresh value: read the clock once, then run `admission_reason`.
4. `machine_admit` and `machine_finish` work on `&machine_auth`, not on the
   caller's value. `machine_admit` and the machine are unchanged, so they agree
   with the proven `authBegin`/`authFinish` transition (Fresh to In_Flight at
   admission, to Spent at finish).
5. At the end, if the value was fresh, the caller's value is set to `.Spent`.

Consequences:

* A duplicate (`In_Flight` or `Spent`) reads nothing and writes nothing: it makes
  **no clock read, no cancel poll and no driver call**, and leaves the incumbent
  value as it found it. Before this change it read the clock first.
* A nested call from either callback sees `.In_Flight`, returns
  `Duplicate_Dispatch` and never reaches an untrusted callback.
* The outer disposition is unaffected by the nested call.

No invariant changed. No proof or design text changed.

## 2. S10 as a transition property (`adapter.qnt`, replay, trace)

Defect: `cause != "Deadline" or not(promptOk)` forbade a state the design allows.
The deadline can be observed while `Prompting` and the driver can still return
success later: the first cause stays and the run is `Timed_Out`
(`prompt_success_not_timed_out` in Lean requires `cause = none` only for the
"success is never failed by a LATER deadline" direction).

A state predicate cannot tell "latched before success" from "latched after
success", so the model now carries a ghost variable:

* `latchLegal(p, n, i)`: a deadline is newly latched (`cause` None to Deadline)
  only by `clock` with `liveWindow(p.phase)` and not `p.promptOk`, or by
  `promptDone` in `Prompting` with a failing kind.
* `deadlineLegal` is the conjunction of `latchLegal` over every transition since
  init. `commit` takes it as an argument: `doOp` accumulates, `initWith` and
  `restartWith` reset to true, `check` keeps it.
* `safe` now asserts `deadlineLegal` and
  `not(cause == "Deadline" and promptOk) or (prompts == 1 and turnCompleted)`. The
  old line is removed. Nothing was dropped from `step`, no action was removed or
  restricted, and no deadline was replaced.

Named runs (19 existing runs are kept; the count is now 21):

* `deadline_late_success_run` (positive): `clock(true)` while `Prompting`, a late
  event counted as late, `promptDone(None)`, close, finish. Checks `cause ==
  Deadline`, `promptOk`, `turnCompleted`, `reason == Timed_Out`, `evidence ==
  ALL9 minus No_Cause`, `auth == Spent`.
* `deadline_after_success_run` (inverse): `promptDone(None)` with an expired flag,
  then `clock(true)` in `Prompted`, `Closing` and `Closed` never latch; the run
  ends `reason == None`. It also asserts that `latchLegal` itself rejects a
  deadline appearing after a success and one from a `promptDone` that succeeded,
  and accepts one from a failing `promptDone`.

Replay (`replay/main.odin`): `deadlineLegal` is a state variable and an observable.
The runner computes it on the **production** machine: it snapshots
`adapter.Machine` before each operation, applies the operation through the
production procedures, and checks `deadline_latch_legal(before, after, action)`,
stated from the design (not read from production). It compares the result with
the model's value on every row, from the initialized state through every
transition.

Trace `tests/deadline-before-return.itf.json`: still the same 7 states and the
same seed-0x99306 sequence. Only the new variable `deadlineLegal: true` was added
to `vars` and to each state, by hand, so that the file stays a valid trace of the
new model with the exact-field check intact. Please regenerate and diff it if you
prefer a tool-produced file.

## 3. Production test of the late success (`run_test.odin`)

`test_late_success_after_a_deadline_is_timed_out_and_withheld`: the clock crosses
the deadline while the first event is emitted, the driver ignores the cancel and
the refusal and returns success with `"late success"`. Expected: `Timed_Out`,
`Category.Timeout`, `result_text == ""`, `turn_completed`, `Prompt_Ok` and
`Closed_Ok` in `evidence`, `No_Cause` absent, one close, **zero events and zero
text bytes at the host sink**, authorization `Spent`.

`test_deadline_during_a_delay` now has a real host sink. It states the difference
between "counted by `machine_event`" (`counts.events == 2`) and "accepted by Miko"
(`p.emitted == 1`, `p.refused == 1`, `counts.delivered == 1`) and asserts that the
sink saw exactly one event whose text is `"a"`, with no late text and an empty
result. S10's temporal meaning is unchanged. (`Collector` gained `text_bytes`,
`last_text`, `last_len`.)

## 4. Reentry regression tests (`run_test.odin`)

State lives in a stack `Reentry` struct. The nested call uses the same
`Authorization` pointer and its own counting clock and cancel.

* `test_reentrant_clock_and_cancel_launch_nothing`: four cases (reentry in the
  clock or in the pre-admission cancel poll, each with the outer run succeeding
  or cancelled). In all four the callback saw `.In_Flight` before and after the
  nested call, the nested result is `Duplicate_Dispatch`, the nested driver made 0
  opens, prompts and closes, the nested clock and cancel were never called, and
  the nested counts are 0. The outer run is `None` with all nine evidence bits and
  one open, prompt and close on success, and `Cancelled` with no driver call on
  cancellation. The authorization ends `Spent`.
* `test_duplicate_invokes_no_callback`: `In_Flight` and `Spent`, with a
  re-entering clock and then a re-entering cancel poll: zero callback calls, zero
  clock reads, state unchanged.

The existing `test_reentrant_dispatch_from_the_sink`,
`test_non_fresh_authorization_is_never_refreshed` and the consumer scenarios
`clock` and `reentrant` cover the same fix from the outside. I did not touch the
harness.

## Proof and model correspondence

* Lean: not touched, not run. The reservation order is the implementation of
  `authBegin` at check 2; the private copy is what `machine_admit` and
  `machine_finish` already took. `auth_at_most_once` is about interleavings of
  `begin`; the fix removes the interleaving in which `begin` came after a callback.
* **For Opus:** no mismatch found with `deadline_closed_after_prompt`: the Quint
  property is its transition form. Lean has no theorem that a deadline latched
  *before* a success survives the success; `prompt_success_not_timed_out` should be
  checked to read as intended (design S10). I have not edited it.
* **For Opus, F6:** Miko `OutOfMemory` raised inside `core_emit` reaches
  `classify` as `inner_err = Cancelled` (D4) and hides `core_err = OutOfMemory`
  (D5). Requires a decision on D4 vs D5 order, or documenting it. I did not change
  `classify`.

## Risks to check first (nothing ran)

1. Quint: `commit` has a new third argument; `latchLegal` uses an `if` without
   `else` braces on a multi-line `or`; `ALL9.exclude(Set("No_Cause"))`; the long
   `check(...)` expression with record literals in `deadline_after_success_run`.
2. Odin: `for x in ([?]bool{true, false})` over a compound literal; the unused
   `Reentry.outer`/`cancel_outer` use in `run_reentrant`; `-vet` unused-variable
   findings.
3. `test_late_success_after_a_deadline_is_timed_out_and_withheld`: depends on Miko
   handling a driver that ignores refusals. If Miko turns the refused sink into an
   `out.err`, `Core_Ok` may be absent from the evidence (the test does not assert
   it) and the reason is still `Timed_Out` because a cause outranks it (D3).
4. The three new-trace counts: `quint test` should now report 21 `_run` tests and
   the replay command in `scripts/check-noko.sh` does not hard-code that number.
5. `check-replay-mutation.py` was not read for a hard-coded variable list.

## Gates to run

Report, per command: foreground command line, exit status, complete log path.
Keep proof scope (Lean gate), model coverage (backend typescript, seed 12345,
1000 samples of 60 steps, plus the single-sample seed 0x99306 run) and native
test results (`-debug`, `-o:speed`) separate.
