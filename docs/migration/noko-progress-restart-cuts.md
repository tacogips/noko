# RC3 and RC5 progress across owner loss

Design review approved this plan. Implementation is written. No build, proof,
model or process case has run. No passing gate is claimed. See
[implementation status](#implementation-status).

## Scope and baseline

Apply [RC3 and RC5](recovery-cases.md) to the single monitored local agent
in [durable turn progress](noko-run-progress.md). Preserve its grant, binding
v4, journal, proof contracts and legacy behavior. Use the existing CLI syntax.
Keep scheduler, connectors, metering, permissions, git, other routes and
dependency pins unchanged. No transport retry policy or new user flags.

First reproduce both gaps in [the existing suite](../../tests/run_progress/check.py).
Capture its two relevant `UNSUPPORTED` lines and the original process results.
Show that `After_Dispatch` already follows host receipt publication and that
`RH_FAKE_NOW` cannot change from valid to expired on a chosen wake.
Run the new probes against the original driver with a bounded handshake.
Record missing events separately from wrong decisions. Preserve first exit,
diagnostic, phase, selected revision and independent launch counts before
cleanup or repair. After instrumentation, retain the first behavioral failure
and its smallest reproducer. Fix only demonstrated defects in this scope.

## Decisions to check

1. Keep the original start, boot, deadline and spent units across owners.
   Sample before claim, on wake, before consuming a right and at settlement.
   Cancel wins over lost time, regression or boot mismatch, then expiry,
   then pending uncertainty and stall. Preserve outstanding uncertainty even
   when a stop wins. Latch a failed check. A later good sample cannot clear it.
2. Measure wall advance and monotonic elapsed independently from paired
   origins in milliseconds. Reject invalid readings or regression before
   unsigned subtraction. Either elapsed value reaching the duration closes
   admission. Cap a live wait by the smaller remaining budget and the next
   watchdog wake. A delay equal to remaining time cannot authorize a retry.
   Never reset elapsed on resume or infer it from a new process origin.
3. Select only the journal head and its matching evidence chain. An image,
   entry or receipt alone grants nothing. Validate key, revision, digest,
   engine image, charge and receipt lineage. Reject missing or conflicting
   selected bytes. Ignore unselected debris. Reuse only identical immutable
   bytes. Unknown append or failed acknowledgement grants no effect.
4. Only a fresh applied Claim carried by Dispatch can issue Launch. Require
   definite append, chain acceptance, host receipt, current owner and stamp,
   matching grant, key, generation and dispatch revision, and a fresh safe
   sample. Consume once. Rebuild and receipt repair issue zero rights.
   A surviving Reserved key can pass a new authorized claim. A selected
   Dispatch without settlement remains unresolved even if the harness saw
   zero children. Never infer a safe retry from silence or elapsed time.
5. Fence at Stop_Attempt. Require exit, physical join, retirement and a
   matching definitive terminal receipt covering all effects or reconciliation.
   A kill or PID disappearance alone proves no settlement. Keep unresolved
   work fenced. Reject late output and completion. Heartbeats restore neither
   time nor allowance. Only eligible safe rerun can reserve the same ticket
   at attempt plus one. Charge once at Replace_Reserve within all bounds.
   Keep one scheduler claim and at most one winning completion.

## Owners and driver interface

Keep private Darwin helpers in `odin/runhost`. Guard declarations, imports
used solely for injection, strings, configuration reads and calls with
`when RUNHOST_DRIVER`. Preserve existing driver modes when unarmed.
Runhost owns samples, waits, dispatch and host receipts. Flowrun retains
child ownership. Recovery owns watchdog decisions. Runstate owns priority
and rebuild. Runstore owns selection and sync. Keep runprogress pure and
reuse its admission, outcome and replacement predicates. No test dependency
in these packages. Keep replay an external consumer.

Use the platform clock and wait seam. Script bounded rows by named phase
and occurrence with wall, elapsed, validity and boot identity. Keep samples
stable between advances. Feed actual production decisions. The native host
uses one boot-relative clock. Represent sleep by advancing its scripted
timeline from the original start by the larger valid advance. Signal loss
through the existing lost sample path. Keep paired origins in the harness
across restart. Check conversion and overflow separately. Never synthesize
a stop record or decide permission in the driver. This tests host response
to suspension and time loss. It cannot establish native clock accuracy.

Use private inherited pipes with fixed bounded frames and separate replies.
Bind each event to owner, operation, attempt, revision, point and occurrence.
Require an exact ready frame before advancing, releasing or killing the owner.
Use bounded blocking reads with an independent real timeout. No polling
sleeps. Reject malformed, duplicate, missing, exhausted or unused script
rows and unexpected EOF. Mark control pipes close-on-exec in the owner. Keep buffers
session-owned through join. Copy retained scalars and release all owned
buffers once with their allocator. Check allocation failure, cancellation,
descriptor cleanup, leaks and double frees on normal and error exits.

## Process matrix

Add `tests/progress_cuts`. Use real `odin/cmd/noko` and the existing
[offline provider](../../tests/run_progress/provider.py) through the adapter.
Use fresh stores per row and both debug and `-o:speed` builds. For each cut
run a control that continues and a separate abrupt owner death on each side.
Wait for owner exit. Inspect selected bytes before repair. Open status in a
fresh process and resume as owner two with matching authority. Repeat reopen.
Check mismatched authority cannot launch. Compare decoded journal and engine
history with reports and independent provider PID, request, effect and exit
records after each stage. Record counts before and after resume separately.
Use bounded teardown for every fixture child even on failure. Distinguish
harness cleanup from a join witnessed by the coordinator.

| Cut or stimulus | Required observation |
| --- | --- |
| Suspend the host at the pre-claim wait after Reserve. Advance wall through expiry with elapsed nearly fixed. Repeat at exact equality. | Wake through the production resample. Zero launches, requests and effects through resume. Persist deadline. Use a driver pause where no initial backoff exists. |
| Advance elapsed to the limit with wall lagging. Regress wall or elapsed separately. Lose elapsed or change boot on reopen. | No extra time or automatic launch. Distinguish expiry from clock loss. Check one millisecond before the limit as a positive control. |
| Cancel while paused, together with expiry, during a live wait and after successor receipt before consumption. | Busy cancel wins. Zero starts before initial claim or one total after first start. No queued launch on reopen. |
| Before and after progress_publish, fresh image sync and evidence sync, then immediately before st.append | Previous head only. Check actual image write and sync boundaries inside the immutable write path for this image. An initial unclaimed reservation has zero launches and no unknown effect. A valid fresh claim can launch once. |
| Immediately after successful append before progress_post_append, then before and after publish_receipt | New head survives. Repair a missing host receipt without issuing a right. Cut initial Dispatch here with zero launches and no redispatch. Cut Complete here with one launch and one durable result. |
| After real start, after one side effect with partial or unreadable response, and before terminal settlement | One launch. Preserve the observed effect count. No redispatch or substitution even after stall time. A late child cannot publish. Keep unknown visible. |
| Before and after Stop_Confirmed preparation and its owning commit | Preparation alone leaves the old fence. Unsafe confirmation records no successor. Safe eligible confirmation and Replace_Reserve share one commit in mon_stop_settle. Check both sides through progress_publish_replace. No intermediate durable confirmation is assumed. |
| Before and after successor Claim and Dispatch commit, then before and after actual successor start | One launch before claim. A safe reserved successor with fresh authority may reach two total. Loss after committed claim before start leaves one total. Loss after start leaves two. No third launch, refund or duplicate result. |

Exercise the same publication cuts on issued work as on initial claim.
Bracket the real sync call and successful durable return separately.
Keep rename and sync failure controls in runstore. Process death does not
simulate power loss. Keep host acknowledgement distinct from provider evidence.
Run heartbeat stall with a late terminal result during drain. Require join
before the second start, one winning cursor advance and only successor output.
Repeat with missing receipt, exhausted allowance and root limit one. Require
one launch and no replacement. Preserve distinct provider overflow with one
launch and no unchanged retry. Keep stale envelope injection in native tests.

Run unarmed normal CLI controls in both modes. Pass identical injection
settings and pipes to plain binaries. Require ordinary behavior, no event,
no script consumption and no injection names or markers in the binary.
Require the armed driver to respond as a positive control.

## Proof and acceptance

* Add a pinned runnable Lean theorem beside the existing runprogress proof.
  Define the issue and consume equations above. Prove by cases that reopen
  clears the right, a selected Dispatch alone cannot recreate it and a
  successful consume leaves no second consume before a fresh claim. Derive
  strict time bounds and cancellation exclusion from the guards. Check zero,
  equality, regression and maximum values. No admits or new axioms. Preserve
  existing proofs. The theorem assumes truthful durability and join inputs.
* Add bounded Quint actions for samples, waits, staged publication, selection,
  acknowledgement, consumption, fence, confirmation, replacement and reopen.
  Record operation and inputs from init. Require deterministic witnesses for
  both sides of each cut and each clock race including successful controls.
  Replay decoded inputs through production priority, prepare, chain checks,
  rebuild, image restore and launch decisions. Compare actual head, receipt,
  key, phase, clocks, cause, charges, rights and effects at every step.
  Never seed actual state from expectations. Require compiling mutants for
  equality allowed, lost time ignored, orphan selected, receipt bypass,
  replayed launch and unsafe confirmation. Pin first failing trace, step,
  operation and fields. Retain seed and minimized failing ITF under tests.
* Check public imports with external consumers and the package dependency
  helper before and after. Keep runprogress free of runhost, runstore and
  concrete providers. Keep runstate free of recovery. Run checked ownership
  tests and both replay modes. Fail closed on missing pinned prerequisites,
  missing witnesses, timeout, skipped cases or incomplete logs.

## Integration handoff

Add `verify:progress-cuts` beside `verify:run-progress` in mise.toml with
the same prerequisites and Raven shell. Include it in `test`. Keep existing
gates intact. Replace only the two proven unsupported entries with executable
case links. Leave local overflow, live stale envelope injection, nudge,
handover, legacy stall and queued tick transfer explicit. Keep smaller-input
retry, remote reconciliation and connector timing outside this lane.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP, TEMP,
data and synthetic fixtures. Clean only that run. Separate binaries, proofs,
traces and logs under lane-specific `.raven` paths. Use no network, live
providers, credentials, user data, external services or interactive UI.
Scan diagnostics and monitor files for synthetic prompt and response canaries.

The verification node owns one foreground run of each command below.
Record final exits and complete log paths. The coordinator runs
`mise run test` on integrated sources. Reconcile shared mise entries and
runhost call sites at integration. Review, implementation, proof, verification
and independent final review remain open.

```sh
git diff --check HEAD
mise run --jobs 1 verify:progress-cuts ::: verify:run-progress
```

## Implementation status

Nothing below has been built or run. The implementing turn could not run the
toolchain. The verification node owns the first evidence.

Written.

* Driver clocks and pipe barriers in `odin/runhost/cuts_darwin.odin`.
* [Process cases](../../tests/progress_cuts/check.py) and
  [the proof and replay gate](../../tests/progress_cuts/gate.py).
* `odin/runprogress/proofs/Restart.lean`, the Quint model and its replay.
* `verify:progress-cuts` in mise.toml and in `test`.

One defect was found by reading the code. No probe has reproduced it yet. Host
recovery rotates an unclaimed reservation to a higher attempt. The engine
accepted only its original key for the first claim. A restart before the first
claim could then never launch. `odin/recovery/engine.odin` now accepts a higher
attempt of the same ticket and records it as the first key. Older attempts and
other tickets stay refused. `odin/recovery/rotated_claim_test.odin` covers the
rule. Independent review must confirm this contract change.

The receipt decision types in runhost are now public for the external replay.

The test turn corrected one expectation before any run. A provider gets the
remaining time as its budget. The one millisecond boundary control therefore
checks that the right is issued and consumed. It does not expect a provider
result. The same turn added image and entry cuts for Complete and replacement,
continue controls for those rows, canary scans and a stricter proof audit check.

Open.

* Comparison of decoded journal and engine history with provider records after
  each process stage.
* Baseline reproduction against the original driver and its first diagnostics.
* A retained seed trace and minimized failing ITF under tests.
* The replay does not call `runstate.prepare`, `rebuild` or image restore. It
  composes the host order between append, acceptance, receipt and issue. The
  existing runprogress replay still covers rebuild and restore.
* Driver allocation failure, leak and double free checks.
* Local overflow, live stale envelope injection, nudge, handover, legacy stall
  and queued tick transfer.

Integration notes. Reconcile the shared mise.toml entries. Hook sites touch
`coordinator.odin`, `progress_drive_darwin.odin`,
`progress_store_darwin.odin` and `fs_darwin.odin` under `RUNHOST_DRIVER`.
