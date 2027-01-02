# Phase 6 · Prompt restart and fault acceptance

**Design approved. Implementation partial: the gate fails closed.** See
[implementation status](#implementation-status). Base `ae110eb` and Miko
`feda833` include accepted phases 1–4. The [admission plan](noko-prompt-retry-admission.md#acceptance-plan),
[authorized turns](noko-prompt-authorized-turns.md) and
[paired receipt](noko-prompt-receipt.md) govern this lane. Their progress
notes are historical. This gate checks process and IO evidence. Phase 5 owns
whole-route replay and mutants. Leave proofs, models, dependencies, vendor,
all existing tasks and the pending admission gate intact. That limit applied to
this lane. The [assembly](noko-prompt-admission-assembly.md) has since made
`verify:prompt-admission` depend on this gate, so it cannot pass while the
[observations below](#outstanding-observations) keep this task failing.

## Observations required for every case

After approval, add only `verify:prompt-stress` and append its name once to
`test.depends`. Run `tests/prompt_stress/check.py` against freshly built
`odin/cmd/noko` by absolute path in both checked debug and speed modes.
Use a separate native reader under that test directory and dedicated
`*_test.odin` files for private observations. Keep production parsing,
policy, scheduler, worker, Miko encoder, selection and replay in the path.

1. The parent records each command, exit, clean EOF on both streams and
   before/after file inventory. Record only safe case and operation IDs
   in reports. The sole allowed Claude executable is a local offline
   fixture. Claim an exclusive numbered PID marker **on entry**, before
   reading stdin (the existing turns fixture marks after EOF). Record
   argv and the complete wire separately, signal readiness after closing
   them and fail on any extra start. Count even a child that dies early.
2. For each created store after the caller exits, a fresh process uses `prompt_host_open`,
   `prompt_host_view` and close on the same store. Compare selected digest,
   revision, phase, full keys, parked/retried revisions, R/H, intent,
   both frame sizes, image, scheduler use, extra charge, effective limit,
   allowance, launches, fence and terminal result to case expectations.
   Cross-check CLI status, active and settled receipts and actual result
   bytes. Use the production receipt walk for per-record observations
   absent from status. Keep physical starts, committed Start and engine
   launch decisions separate, especially across interrupted Dispatch.
3. A denial requires its specific reason or disposition, zero additional
   starts and unchanged selected bytes, charges and results. Check the
   entire tree for unauthorized writes. Account explicitly for inert
   staging debris after faults and verified safety transitions. A crash,
   timeout or generic error cannot satisfy a denial.

## Runnable case inventory

The following are required groups in the new runner, each expanded to
named cases in both modes. Existing checks cited here remain in their
focused gates. Reuse their helpers and exact assertions where applicable.
No prior gate result substitutes for a new process, fault or scan witness.

### wire and restart

* Reuse the independent `tests/prompt_turns/check.py:record_bytes` oracle.
  Compare every byte through exactly one final LF and EOF, plus measured
  receipt length. Include quote, backslash, BS, FF, LF, CR, TAB, remaining
  nonzero C0 controls as six-byte escapes, preserved whitespace, multibyte
  UTF-8, U+2028/U+2029 and a supplementary character. NUL is a host denial.
  Prefix only repairs with exactly `[local handover: local overflow]\n` or
  `[local handover: provider refusal]\n` using one actual LF.
* Hold frame F fixed and test B = F−1, F, F+1 for initial and local repair.
  Require local park or repair denial below fit, and exact issue at and
  above fit. Include body alone fitting while handover crosses B. For
  provider refusal require old F ≤ B, so vary repair around **old F**
  by one and accept only the smaller frame. Also test initial refusal
  exactly at B. Reject changed equal size, shorter raw but larger encoded,
  unchanged body under fresh IDs and still oversized input. Mutate LF,
  escape and handover independently and require the comparator to fail.
* For each rejection, process one parks and exits. Status and plain resume
  preserve the park. Process two explicitly repairs. Require cumulative
  starts 0→1 local and 1→2 provider, same ticket, next attempt, one
  scheduler claim for the agent, extra charge 0→1 at Prompt_Retry, distinct
  nonzero grant/charge references and no second debit at Dispatch. Verify
  model, role, effort, argv and frozen input through join. Change PATH
  contents after snapshot to prove no reread. Cover success, failure and
  second refusal with one settlement and no new park.
* Reopen again for status, plain resume, authenticated identical R and
  original H (history despite advanced head), changed intent with same R
  (conflict), different R (consumed), wrong grant and missing consent
  even on repeat. Check both attempts across history and no third start.
  Retain `success_and_models`, `provider_recovery`, `repeated_refusal`
  and `interrupted_repair` as ordinary CLI controls.

### race and cuts

* Race independent repair callers against one parked H for identical,
  conflicting and distinct IDs. Hold the winner at a signalled owner
  boundary, observe contention before release, then retry the loser
  after exit. Require busy or serialized history with the correct
  classification, exactly one reservation, debit and successor start.
  Swap caller order. Also race busy cancel with a held worker and with
  damaged evidence. Require verified marker and drain only on valid
  history. Use pipes or exclusive ready/release records keyed by case,
  operation and occurrence. A sleep or merely spawning two PIDs proves
  no overlap.
* Drive production host processes through both histories. Stop immediately
  before and after actual image/file and directory sync, result staging,
  pending sync, selection rename, directory and volume barriers and
  acknowledgement. Cover initial Reserve, Dispatch, Start, rejection,
  Prompt_Retry, successor Dispatch, Start and settlement wherever each
  boundary occurs. Retry carries the image unchanged. Include lost ack
  and returned IO failure separately from process exit. Require a hit
  record and expected exit at each targeted operation. Interrupt fresh
  reopen before and after selected verification and repeat under a new
  owner. Never cut a parent leaving a live child unattended.
* Before rename require the old prefix, with a fresh explicit retry
  possible only from an intact unspent park. After rename in a process
  cut require the whole selected successor. No partial link, fallback or
  inferred park. A selected retry without Dispatch stays charged and
  blocked even after ack and owner loss. A selected Dispatch before issue
  has zero new physical starts and uncertain effects. After issue count
  the real start, fence unresolved effects and never redispatch. Check
  status, resume and explicit repeats after each cut. Only a clean live
  acknowledgement may proceed. These are process cuts, no power-loss claim.
* Reuse `Platform.barrier` and the runstore sync/select test patterns from
  `prompt_append_cuts_select_one_whole_prefix`. The host calls public
  `append_prompt` and `prompt_resume` reserves outside `prompt_do_append`.
  Its After_Reserve cannot witness Prompt_Retry. Where necessary expose
  only test-build callbacks adjacent to real operations, inert in normal
  builds, with no CLI or environment bypass. Never fabricate an ack.
* Target the interval after pending sync and before rename with a real
  cancellation marker. `prompt_select` checks an optional callback and
  `prompt_host_step` currently omits it on `append_prompt`. Require that
  a visible cancellation wins over a new reservation or Dispatch, with
  safety settlement still possible. A direct store test supplying its own
  callback cannot establish this host property. Record any failing prefix.

### integrity and authority

* Save a previously verified, distinct older engine image from the same
  run. Separately remove, truncate, flip and replace selected middle and
  last images with valid older bytes at the expected name. Leave valid
  alternatives present. Damage selected journal/receipt, result, source,
  binding and manifest independently. Require failed reader, status,
  resume, repair and cancel without fallback, marker, repair write or
  start. Restore exact bytes as a positive control. Unselected debris
  alone must be harmless. Reuse receipt history damage, mixed-version,
  unsupported-reader and golden tests. Try explicit repair on real legacy
  and ordinary monitored stores and confirm unchanged historical reads.
* Exercise `prompt_owner_ok`, `prompt_begin`, real policy lifecycle and
  `prompt_settle` with a matched positive turn. Change one input at a
  time before dispatch and again before issue. Cross real runs, owner
  token, generation, stamp, full key, step/node, role, boot, policy
  revision, mode, route, effort, grant, frozen bytes and input revision.
  Prove equal legacy fingerprint for route/effort substitutions. Include
  stale H, revoked or consumed right, substituted Stop and double issue.
  Require zero worker entries on denial. Observe held, dispatch, actual
  return, join, retirement and single spend. Settle held denial without
  inventing a return. Reject late or crossed callbacks and publication.
* Use platform clock/boot samples on live paths for regression, lost
  clock, stall and original deadline just before, at and past expiry.
  Retain `long_deadline` cases. Assert actual policy and worker limit
  min(remaining, 300000 ms) on both turns, no deadline reset and timeout
  at the turn cap even with run time left. Only joined clean Refused with
  matching committed Start parks. Extend `never_parks` and
  `prompt_turns_only_clean_refusal_classifies` through settlement for
  truncation, partial reply, missing Start, contested terminal evidence,
  cleanup failure, unknown teardown and stale generation. Deny repair.

### limits, requests and sweeps

* Extend `renewal` using observed U = scheduler use + prior charges.
  Below L reject supplied K. At depletion deny absent, equal, insufficient
  and above-C K. Accept L < K ≤ C with U < K, including equality at C.
  Compare sealed L, effective K, U+1 and unchanged counters on duplicate
  or heartbeat. Repeat with N=0 and valid renewal, then N=1 as control.
  Require `repair_allowance` independently of K. Exercise terminal Step_Limit,
  checked overflow, last attempt, request sequence, engine revision and
  journal settlement room on production native preflight boundaries.
* Extend `refused_before_creation` and turns grammar, typed and path tests
  across all six flags, missing/duplicate/unknown/misplaced fields,
  inactive data, decimal and narrowing limits, missing FILE or consent,
  noncanonical paths, HOME placement, model and unsupported plans/routes.
  Count zero snapshot/root opens for invalid grammar and typed requests
  with a valid control reaching each probe. For content denials check
  blank, NUL, malformed UTF-8 and combined 4096/4097 bytes. No invalid
  launch, Claim on bad initial input or reservation on bad repair.
* Keep receipt creation/reopen allocator tests. Sweep actual session
  allocations and resizes in create, snapshot, replay, repair, ownership
  check, dispatch and cleanup. Baseline each path, inject failure at
  each observed ordinal on a fresh case, prove the hit and finish with
  an uninjected success. Require nonempty allocation coverage overall.
  Identify allocation-free segments explicitly and exercise IO faults
  there. Sweep cancellation across selection, park, reserve, dispatch,
  pre-issue, running, join, settlement and reopen. Verify exact surviving
  prefix, no resurrection, drain and release of jobs, locks and handles,
  frozen storage wiped once after last borrower, and clean fresh reopen.
  Fatal on leaks, bad frees, unexpected success or missed injection.

## Privacy and gate evidence

Use distinct synthetic prompt, replacement, completion and credential
values with escapable bytes. Prove injection at the intended boundary.
Use canary replies on refused, partial and discarded output, and benign
verified success payloads with exact result checks. Scan **including**
result files. Scan raw UTF-8, wire and JSON escaped forms in every new
or changed durable file including pending evidence at cuts, argv, both
streams, diagnostics, captured logger and complete tool logs before
cleanup. Exclude only enumerated fixture inputs and exact wire captures
needed for comparison, and the original source bytes verified identical
to the plan for its input token. No basename or directory exemptions.
Seed every token/form into isolated copies per sink and require detection
by the same scanner. Report only case, sink and offset. Reject unreadable,
missing or unexpectedly empty evidence.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"`, private cwd, HOME, data, TMPDIR,
TMP and TEMP per case, fresh process environments with fixed sealed
grant paths across reopen. Clean only owned runs. Keep binaries and
complete logs in a unique resolved ignored `.raven` lane. Use pinned
mise tools offline. Check package boundaries with existing deps.py rules
before and after. Require vetted builds, single-thread native tests with
`ODIN_TEST_FAIL_ON_BAD_MEMORY=true`, checked exit and exact named test
inventory. Bound every wait, drain both pipes, release, terminate if
needed and reap all owned processes even on failure.

Compare observed case IDs, boundary hits, sweep ordinals, assertions
and scan witnesses against an independently enumerated manifest per
mode. Reject empty, skipped, duplicate, partial or unexpected rows.
Drop one marker, receipt observation, case and log terminator separately
to prove failure. Require complete tool output and final exit per command.

After approval and implementation the verification node owns
`git diff --check HEAD`, the supplied single-thread vet checks for
noko, runhost and runstore, exact base/pin/task comparison and
`mise run --jobs 1 verify:prompt-stress`. Record each exit and complete
log path. Preserve minimized failing cases and document any production
gap before the smallest compatible correction within approved scope.
Independent Neon review reports P0/P1 findings and verdict only, including
hardcoded assumptions and readability. The coordinator owns admission
wiring after both lanes and final aggregate verification. Migration stays open.

## Implementation status

Written without a compiler or interpreter available to the author. Nothing
below has been built or run yet.

### Production gap found and corrected

`prompt_host_step` passed no cancellation check to `append_prompt`. A marker
placed after the pending sync and before the rename still selected a Reserve,
Dispatch or Prompt_Retry. The host now checks the marker there and, when it
wins, proposes the same command as cancelled, which only closes the run.
`prompt_stress_late_marker_beats_reserve_dispatch_and_retry` is the case.
Driver builds add named cuts `prompt_before_rename:*` and
`prompt_after_ack:*`. Release builds compile the exit away.

### Requirement to assertion

`check.py` case names are listed in its `MANIFEST`.

| Requirement | Assertion |
| --- | --- |
| Entry start marker, early death | `entry_fake`, `start-before-stdin` |
| Ordinary CLI controls | `control-*` |
| Wire escapes, LF, handover, mutations | `wire-escapes`, `wire-handover-escapes` |
| B and old-frame boundaries | `local-bound-*`, `local-body-fits-handover-crosses`, `provider-bound-*`, `provider-larger-encoded`, `initial-refusal-at-limit` |
| Two-process repair, history, identity | `restart-history` |
| Caller race, busy cancel on damage | `race-first`, `race-swapped`, `busy-cancel-damaged` |
| Damaged and substituted files, debris | `integrity-parked`, `integrity-completed` |
| Older store kinds refuse repair | `legacy-repair`, `monitored-repair` |
| Allowance, content, boot, expiry | `zero-replacements`, `content-bounds`, `changed-boot`, `expired-deadline` |
| Process cuts | `cut-*` |
| Late cancellation, session allocations | the three `prompt_stress_*` native tests |
| Store, output and argv privacy | `privacy`, and a store scan after every cut |
| Native and runner log privacy | `check.py --scan-logs` in the task, per mode |

### Outstanding observations

The task exits nonzero after its checks until each item has an assertion.

1. Host-level cuts around directory and volume sync, image and result staging,
   pending sync, the point between rename and barriers, lost acknowledgement,
   returned IO failure, and interrupted reopen. Store-level selection cuts
   stay in `prompt_append_cuts_select_one_whole_prefix`.
2. One-at-a-time authority substitution through `prompt_owner_ok`,
   `prompt_begin` and `prompt_settle`, late callbacks, and the worker limit
   observation on both turns.
3. Settlement-level `never_parks` variants: partial reply, missing Start,
   contested evidence, cleanup failure, unknown teardown, stale generation.
4. Clock regression, lost clock, stall and exact deadline edges on live paths.
5. Renewal equality and overflow boundaries, terminal Step_Limit, last
   attempt, sequence, revision and settlement room on the native preflight.
6. Allocation sweeps of run and repair sessions, dispatch and cleanup, with
   each ordinal recorded in the manifest. Cancellation sweeps across running,
   join and settlement. Create and reopen sweeps stay in
   `tests/prompt_receipt`.
7. Production receipt walk per record, sealed model, role and effort through
   join, PATH change between snapshot and issue.
8. Captured logger and build log scans, per-sink seeded copies, a negative
   control that drops a log terminator, and typed-request probe counts.
