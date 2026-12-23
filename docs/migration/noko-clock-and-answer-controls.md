# Durable clocks and competing answers

First design. Implementation waits for explicit approval from the independent
read-only design reviewer. Verification and final review remain open.

## Checked scope

Source inspection confirms the five gaps.

* In `odin/runhost/driver_darwin.odin` the clock calls `decode_binding`.
  The rejection of NOKOWIN1 is intentional in `pure.odin` and
  `window_admit_test.odin`. The driver then reports native time as valid.
  The same fallback hides bad input and impossible arithmetic.
* In `tests/durable_window/cli_check.py` the 1500 ms run assumes item zero
  dispatched. A deadline can win before any worker starts.
* Both ends of the waits in `Case.kill_orphans`, `wait_events` and
  `fault_check.quiesce` use wall time.
* In `tests/answer_cross/check.py` the barrier races a ready listener against
  process creation. Exclusive success alone leaves either direction uncovered.
  The scheduling bias is plausible. Its frequency has not been measured.
* `fill_view` caps copies and the window dispatcher scans the session slots.
  The literal extents match today's limits but can drift from admission.

Keep the existing packages. In `odin/runhost/types.odin` size `View.active`,
`receipts` and `pending_prompt` by `fr.MAX_CONCURRENCY`, `fr.MAX_BUDGET`
and `fr.MAX_QUESTION_PROMPT_BYTES` respectively. In `execute.odin` size
`Session.slots` by `fr.MAX_CONCURRENCY`. Both files already import flowrun.
Check all four lengths at compile time in a small runhost test. Keep independent
oracle limits, format widths, policy caps and unrelated arrays unchanged.

All other Odin behavior changes stay private under `when RUNHOST_DRIVER` in
`driver_darwin.odin`. Keep storage, grants, handoff, CLI syntax, production
clock and public imports unchanged. Keep every platform failure case, negative
control, crash cut and directed witness. Limit harness work to the two named
test trees and focused runhost tests. No dependency or gitlink changes.

## Clock contract

`window_host.odin` and `execute.odin` sample before creation. The progress
driver sets exact or regress on a fresh run. Runhost also sets them on takeover.
The family case passes fake controls to a plain binary to prove isolation.
Preserve those callers. An unconditional exit on a missing first header would
break startup. A reopen can reject corrupt storage before calling the clock.

Use explicit driver-only strict sampling for the new evidence. Keep the
existing fresh-run bootstrap for progress. With no fake request use the
native clock and boot check. With exact or regress use `decode_binding_any`
for both formats. Check the canonical requested ID against the header.
Keep the legacy decoder's window rejection. Release owned environment strings
and file bytes on every return, including short reads and wrong lengths.

* Strict immediate mode requires an existing valid binding on the first
  sample. Missing configuration, bad ID, unreadable or malformed binding,
  unsupported mode, overflow or underflow fails with a distinct driver error.
  Never substitute native time or clock loss for a requested strict sample.
* For a live run use an explicit fixture gate. Use native time until the
  parent arms it after observing the held worker. Then require strict samples
  for the rest of the run. Use a generous real deadline and fail on a missed
  barrier. Keep the gate separate from worker release.
* Require positive sample evidence from the driver in private scratch.
  Record the mode, run ID, start, duration, returned value and validity at
  injection. Compare with the fixture binding independently. Fail on missing
  or inconsistent evidence. Exact returns checked start plus duration.
  Regress returns start minus one for a positive start. Explicit loss returns
  an invalid sample. Only the loss case may claim loss coverage.

Exercise the actual strict read on a fresh path and a corrupt same-size
binding. Point the driver's clock source at each while a valid fixture
forces a clock call. Require the distinct driver failure and no successful
sample or launch. Also check fresh strict creation and ordinary corrupt
reopen refusal separately. A store error alone cannot prove driver behavior.
Pair these negatives with valid legacy and window reads and a fresh progress
style bootstrap followed by a verified injection. Plain binaries must ignore
the controls.

## Deadline witnesses

Use the existing window fault harness and real journal cuts. Check each
terminal against status and reopen. Require no sink, duplicate, later launch,
join or surviving worker on these stops.

| Fixture | Required observation |
| --- | --- |
| Exact after create before reserve | Timeout exit 124 with no charge, dispatch or uncertainty |
| Exact after reserve | Timeout exit 124 with charge retained and no uncertain key |
| Regression on reserved takeover | Valid earlier sample, timeout exit 124 and no replacement |
| Lost clock on reserved takeover | Invalid sample, pinned last time and timeout exit 124. Retain the transient platform loss test |
| Cancel at exact expiry | Same sample sees cancellation. Cancel wins and the cancel command exits 0 with cancelled view |
| Held item zero after observed start | Arm exact expiry. Require exit 124, item zero uncertain, unfinished and reaped. Match uncertainty to outstanding dispatched keys |
| Unresolved dispatch on timely recovery | Ambiguous exit 1 with the dispatched key and no retry |

These distinctions follow `runstate.decide_priority` and the window journal.
Cancellation precedes timeout. Timeout precedes recovery ambiguity. An invalid
initial platform clock fails before publication with a clock error. A dispatch
record can precede a worker start. Preserve the plain native deadline run in
both modes with a held worker, real elapsed expiry, timeout, no sink or join
and full cleanup. Judge uncertainty from dispatch evidence. Never infer an
empty dispatch set from an absent start. Keep the unconditional held-item
assertion in the gated case.

## Competing answers

Retain the simultaneous barrier race with no preferred winner. Add two
separately counted orders for each Boolean and build. Use fresh parked runs,
the same revision, question and exact grant, real `workflow continue` and
loopback `workflowContinue`. Start the selected winner alone. Observe
`launch-G` and a live owner before sending the contender. Require its complete
refusal while the winner remains held. Compare the held history and launches
before and after contention. Only then release G.

* CLI ownership requires exit 0, empty stderr and the succeeded view matching
  status. The competing one-shot host exits 0 with HTTP 200, the fixed GraphQL
  error `RESOLVER` and no confirmation. Reject transport and validation errors.
* GraphQL ownership requires host exit 0, HTTP 200, no errors and exactly the
  confirmed continue revision matching the final journal. The CLI exits 1
  with empty stdout and exactly `noko: workflow continue: busy_acquire\n`.

Parse the complete response. Apply the same winner checks to the free race.
Check the unchanged parked prefix, one matching answer, one successor launch,
one ordered join, exact sink size and digest, and no pending question.
Retry through both channels and require stale refusal with unchanged state.
Do not count post-release rejection as contention.

## Isolation and acceptance

Use synthetic local fixtures only. Allow only fixture loopback, private
stores and fake workers. Exclude live providers, personal data, external
services and UI. Use monotonic start and end times in all three waits.
Exercise each loop with advancing fake monotonic time and a wall clock that
fails on access. Check bounded expiry and early completion without real signals.
Keep the unrelated-process protection tests. Register cleanup at acquisition.
On every failure release gates, close sockets and pipes, join senders, kill
owned child groups as needed, reap children and check identified orphans.
Bound cleanup too. Fail on leaked resources or missing prerequisites.

Use the pinned mise tasks already in the test aggregate. Keep new cases in
their existing runners. No new task is needed. Keep both real CLI and driver
builds in debug and speed, fatal bad-memory package tests, external consumers
and dependency checks. Runhost stays independent of controlsession and GraphQL.
Runstate stays independent of the store and host.

Retain audited `Window.lean` including `trace_join_unique` and
`AnswerCross.lean` including `consumed_is_immutable` and `sibling_preserved`.
Add a small audited Lean theorem under `tests/durable_window` via the existing
model runner. Model strict exact selection over optional decoded input and a
bounded sum. Prove success implies valid input and representable equality.
Prove absence, rejection and overflow cannot succeed. Check the converse
for valid sums. This assumes decoder validity. The binary cases test that link.

Keep both Quint suites, deterministic witnesses, full production decision
replay and compiled mutants. Add focused clock priority witnesses through
public `rs.decide_priority` in the window test tree. Cover just before,
equality, regression, loss, cancel tie and dispatched recovery. Compare
independent expectations after each step. Require pristine replay and specific
divergence for inclusive deadline and reversed priority mutants. Retain answer
consumption and ordering mutants. Compile failures cannot count as kills.
Models do not establish process timing or wire behavior.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for TMPDIR, TMP and TEMP. Keep binaries,
traces and complete logs under separate owned paths in `.raven`. Clean only
the private scratch run. Keep minimized regression traces under tests.

After approval and implementation the verification node owns these foreground
commands once. Record final exits and complete log paths. Missing evidence
leaves the gate open.

```sh
git diff --check HEAD
mise run --jobs 1 verify:durable-window ::: verify:answer-cross
```

The coordinator runs `mise run test` on integration. Independent review must
check the bootstrap exception, strict sample evidence and actual busy response
before acceptance. No build, proof or test result is claimed here.
