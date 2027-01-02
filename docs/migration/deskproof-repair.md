# Desktop proof repair

This addendum extends [deskproof.md](deskproof.md) at checkout
`bb8bd1d74dfe97e3338e0030179d1ba467894480`. Its Phase 1 contracts, Phase 2
observations and coordinator gates remain requirements. This is a proposal
for independent review. No formal or native verdict follows from source review.

## Invariants to preserve

* Consent binds the original operation and every field of the successful
  preview. A failed comparison reaches neither selection nor launch.
* An Open belongs to one live incarnation and selection. Only claim removes
  the submission in a normal poll, only a valid claim rotates the challenge,
  only successful delivery earns a reply, and only the exact still-live
  client observation attaches. A/B/A never restores old authority.
* Capacity cannot authorize stale work. A writer must hold the exact reviewed
  binding, selection, predecessor and active cohort under the key lock.
  Denial leaves the store and all peers unchanged.
* One service writer owns the slot. Enqueue creates neither child nor Intent.
  Every ack requires the exact durable predecessor and live authority. Only
  exact live receipt enables child progress. At most one issue and terminal
  winner are possible. Reuse requires positive reconciliation evidence.
* Every mutation needs exact ticket and grant, continuous custody and one
  successful consume. An attempted nonce stays spent across loss and denial.
  Accepted authorization samples are positive, nondecreasing and strictly
  before expiry. Preview, Complete and refusals have zero mutation effects.
* Absence needs evidence. The seal binds workspace, bundle and independent
  store. Each created inode gets its own observation. Moves preserve pins
  and stamps. Only the exact authorized pending retirement can be unlinked.

## Evidence and order

Use the independent adjudication in `.riela/formal-desk-repair-plan.json`
and historical `.riela/incoming/formal-d2-*.json` and logs. Log names below
are relative to that incoming directory. They locate first differences,
without establishing a current pass or the cause of later unexecuted rows.

1. Freeze the original models, sources, options, input inventory and failure
   logs by digest. The coordinator recovers exact ITFs and complete process
   logs first. If unavailable, collect a fresh scoped reproduction under the
   original contract and identify it separately. Preserve the full original,
   seed, failing prefix, preimage, step, expected and observed field and exit.
   Reduce deterministic failures and replay before and after repair. Keep
   minimized failures under tests through separately reviewed positive routing
   with complete inputs. Never rewrite an old expected row. For a contract
   dispute keep a separate regression demonstrating the original disagreement
   and a new positive witness using the same stimuli. An expected disagreement
   is never a passing differential replay.
2. Review the invariants and scopes first. Protect Instances immediately.
   In parallel isolate the two private jobs failures and recover the private
   custody diagnostic. These changes use existing obligations. For an actual
   state transition change, including clock handling, first specify the
   amended Quint transitions and observations. Keep original checks executable
   separately, retain every old invariant, guard obligation, input class,
   named path, negative and mutant, and add the proposed distinctions. Check
   shared histories on both interfaces if split. Record the semantic reason,
   old and new verdicts, trace correspondence and every residual difference.
   Require independent review of the amendment and coordinator completion of
   current scoped simulation, exhaustive checks, refutations and proofs before
   any dependent native change, including its adapter. A disagreement alone
   never justifies changing a specification.
3. Implement one observable cut at a time. Start with the first failing
   prefix, then the corresponding controls, directed inventory and seeded
   histories. Keep physical failures visible through cleanup. Stop the
   affected lane at any impossible mapping or missing evidence. Other
   independent lanes may proceed. Independent review accepts only the checked
   revision. Integration stays open until every obligation has a verdict.

No new exact algorithm is proposed. Retain the existing Lean proofs including
the four Execution theorems in the base contract. If arithmetic or a codec
must change, stop that scope. State and prove the full theorem first, including
for every valid record r, decode(encode(r)) = r and size(encode(r)) ≤ format
cap, with widths and overflow preconditions. Require review, current proof,
ABI checks and native boundary vectors. Bounded samples cannot replace proof.

## Exclusive edit scopes after approval

Paths in the table use D = `tests/deskproof`, P = `tests/deskproof/private`,
R = `tests/deskproof/replay`, O = `odin`. Directory grants are recursive.
The last column requires explicit separate seam approval and the predecessor
gates above. It grants no general production or tooling access.

| Lane | Exclusive first increment | Conditional files only |
| --- | --- | --- |
| Instances | O/appscreens/instances/desktop_reader_darwin.odin and P/instances/review_authorize_darwin_test.odin | none |
| Private jobs | P/desktopjobs/handoff_darwin_test.odin and P/desktopjobs/child/main_darwin.odin | none |
| Private custody | P/desktopdelivery/local/custody_darwin_test.odin after full diagnosis | none |
| Owner | R/owner/ | P/appservice/owner_steps_darwin.odin and O/appservice/owner_darwin.odin |
| Overlap | R/overlap/ | none |
| Handoff | R/handoff/ | P/desktopjobs/handoff_steps_darwin.odin and O/desktopjobs/slot_darwin.odin |
| Approval | R/approval/ | P/launcher/approval_steps_darwin.odin, O/cmd/noko-desktop-delivery/launcher_darwin.odin and O/desktopdelivery/local/install_darwin.odin |
| Custody | R/custody/ | P/desktopdelivery/local/custody_steps_darwin.odin, O/desktopdelivery/local/install_records_darwin.odin and O/desktopdelivery/local/install_tree_darwin.odin |

One separate contract editor exclusively reserves D/{owner,overlap,handoff,
approval,custody}.qnt and the base design for reviewed amendments. Reviewers
do not edit. Freeze the offline child and Instances change before Handoff
uses them. Freeze private custody setup before custody replay consumes it.
Serialize shared deliverylocal integration and invalidate affected evidence
after either change. Keep install, appservice generation tests, existing
command witness, check.py, cases.json, main runner, harnesses, mutation paths,
discovery, pins and vendor unchanged. The coordinator owns staging, helper
entry points, routing and evidence. No tooling edit is assigned here.

## Replay boundary

Keep the checkout executable's existing argv form `MODEL TRACE.itf.json ...`.
Reject duplicate paths, malformed or duplicate fields, unknown actions,
invalid widths and missing inputs before dispatch. Compare init, every
event, full projection, counters, refusal and exact effects. Negative tests
must corrupt each added observation and demonstrate rejection. Decode only
the operation and its operands for execution. Never consult a later row,
use expected state as a fixture, reverse a physical effect in projection or
fill unavailable data with defaults.

For inaccessible cuts use a separately staged non-test file in the owning
package, distinct from the single-test fixtures. Follow the base scratch
copy and digest checks, including the plist template. A foreground companion
receives a bounded stream of trace identity, increasing row number, operation
and typed operands. It owns one history from init through close. Return
row identity, actual result, before/after observations and cleanup status.
Reject missing, repeated, out-of-order or trailing replies and nonzero exit.
Use a synchronous staged package test where a command already owns main.
Keep private state and calls to public operations on that state together.
Use checkout public calls and independent rereads at accessible checkpoints,
binding both sides by full request, store device/inode, stamp, ticket,
generation and record bytes as applicable. Never splice a second registry,
owner or transaction into the trace. An independent public control cannot
certify a missing same-history observation. Leave such a row open.

Prefer existing hooks and real barriers. Private production factoring must
leave the ordinary caller executing the same functions in the same order,
with identical locks, predicates, errors and cleanup. Require a composed
ordinary-call control alongside each split path. No production test exports,
setters, global overrides, extra writers or original-package test declarations.

**Finding.** Handoff replay currently requires Idle, generation zero and
zero offer starts on every observation (R/handoff/replay_darwin.odin).
Make these exact initial or applicable pre-spawn checks, then compare actual
disk and callbacks at every subsequent phase. Handoff, approval and custody
also retain the prior event on terminal stutter. Repeated inputs can be real
actions, including late finish and repeated consume. Add an explicit
transition discriminator alongside the retained event for ambiguous cases.
Exercise both repeated action and stutter with physical counters. Never
deduplicate actions by equality or infer dispatch from expected output.

## Repairs under existing contracts

### Instances

`instances-none.log` records Choice_Mode step 2 equality and step 3 Completed
with one selection and launch instead of Stale with zero. Both the reader
and test feed the edited mode back into preview. Idle Run and Concurrent
share the run tail and digest inputs (instanceexecution/local/admission_darwin.odin
96–109 and 338–385). Equal argv cannot establish consent.

Publish the requested mode privately with the successful preview ID, owned
payload and Review after all fallible work. Clear it with desktop_review_clear
on every existing invalidation and deferred cleanup. Preserve Source key,
stamp, revision and offer checks including start_instance_offer, which
already consumed the offer. Keep missing callbacks and malformed payload
refusals first. Validate candidate mode and operand shape through the current
command_tail and preview path, preserving Refused/InvalidInput. For a valid
mode edit rebuild using the separately saved request and its own tail.
For unchanged mode reuse the successful rebuild. Require the full rebuilt
Review to equal the frozen value before selection and pass only checked
arguments onward. No digest, wire or downstream verify_elected change.

In the fixture capture original intent before the single edit. Check the
positive Concurrent recomputation equals the original except mode. Separately
require the original-mode recomputation succeeds, equals the original and
differs from the edited value. Keep all 33 cases, affirmative Run and Reload,
add exact Concurrent and direct versus offered Start controls within the
existing test. Observe selection stamp, callback counts, admission, reader
validity, zero writes, stale offer invalidation, wiped payload and cleared
mode, ID and Review. Include dismissal and replacement.

### Private jobs

`desktopjobs-none.log` has two independent failures. For
`spawn_peer_before_generation_run` step 1 the fixture called slot_block with
an empty target, correctly causing untargeted Indeterminate. Persist the
same-target Confirmed peer on slot 1, hold its lifetime lock on a separate
open description and use slot_recover to populate the view. Assert exact
binding and nonempty visible target before launch. Expect Pending then Busy
before generation exhaustion, unchanged max generation and idle unblocked
rejected slot. Retain untargeted, generation-only blocked Indeterminate,
ack pending, incompatible mode and Full controls.

For timer step 4 KILL was false. SIGSTOP alone cannot establish a later
Running wait. Instrument pid, birth, elapsed, wait class/status, signals,
reap and uncertainty. Use a timer-only offline child ignoring TERM with
a readiness barrier before request_stop and independent of socket closure.
Observe real elapsed cuts below and at the 1000/1900 ms thresholds, one
TERM then one KILL and exact reap. Report missed timing cuts. Exercise a
normal TERM exit and uncertain wait with no further signal separately.
An early exit cannot satisfy the KILL case. Neither failure warrants changing
production timers or peer policy.

### Private custody

`desktopdelivery-local-none.log` shows the missing #load template, now
staged by P/check.py. `deskpriv2.log` reports a finished failed test and
truncates before the assertion. Recover the full
`desktopdelivery-local-none/test.log` with terminal status or collect fresh
scoped evidence. Identify first custody_eq case, step, field, expected,
actual and setup. Check lines 730–770 for ambient control/self and tree
stamp assumptions even in malformed codec cases. Compare legacy_absence
and isolate metadata, save, pending, swap and retirement cases. This is a
hypothesis only. Retain all 27 markers and change only proven fixture errors.

## Phase mapping and disputed contracts

The following pairs cannot be asserted as one result at one boundary.
Preserve both observations. Where an old schedule cannot occur under native
locking or lifecycle rules, retain it as an independent abstract obligation
and record the unresolved native correspondence. A separate reachable
witness adds evidence but cannot silently discharge that row.

### Owner

`owner-named.log` loses the original wire at aba_run step 8. A ready pulse
runs a whole poll and the background service can also claim OPEN. The log
cannot select the poll. Use one synchronous owner without an activation
loop. Release selection for public changes and hold it across a poll.
Read files and state under their actual locks. Keep immutable submitted,
claimed, accepted and replied images. Split refresh, reply publication,
rename/read/retire, rotation and pending admission at existing cuts.
Step 8 must still show the original bytes before claim, then refusal and
zero callbacks. Remove follow-row prediction and synthetic rollback.

**Finding.** owner_darwin.odin 378–425 moves accepted to local ack and
clears the field under state lock *before* ready publication. Selection
changes invalidate the stamp's authority without immediately unlinking
READY. Model physical bytes, effective readiness, accepted in memory and
in-flight ack separately. Logical reply drains the obligation. Check actual
transfer and fault loss separately. Keep replay_challenge_run with accepted
outstanding and add the composed drain-before-claim history. Arbitrary
reordering under the selection lock remains disputed.

Distinguish two-incarnation history exhaustion from actual flock contention.
Test a third free lock independently, persisted B on re-election, generation
max while live, stop then boundary probe without resurrection, failed ready
or rotation followed by fault shutdown and attempted retirement. Preserve
both max pending/accepted cases. Exercise detach and expiry between claim
and rotation, stopped consume, replacement, both takeover cuts and every
expiry cut. Test exact and wrong nonce through the real final client check
(lines 118–128), including ready reread, incarnation, chain and live expiry.
A nonmatching reply may continue waiting. Record that separately from final
refusal. Leave the reply file intact. Preserve 5 s Open, 15 ms client and
25 ms service waits.

### Overlap

`overlap-sim.log` identifies sim/101.itf.json index 4 step 15 Busy versus
Stale. Obtain that exact prefix before assigning cause. Independently
minimize freezeTwo at next 1 then fill three live rows then frozen Run,
and freeze A then Reload B on empty cohort then frozen Run. The first
tests capacity against stale next. The second invalidates selection with
unchanged next. A capacity question concerns current rows, while consent
cannot transfer to a different selection.

Retain query and independently record decide_overlap on the live preimage.
Add frozen binding, selection, next, ordered sessions and count, plus the
locked run_desktop outcome. Advance durable rows only on actual authorized
Reserve. Require policy Busy at three, policy Reserve for eligible B and
writer Stale on either invalidated tuple. Check fit, prepare, reserved,
create and unchanged denied bytes. Keep race_run, A/A/B full, Starting
reload refusal, equal reload, malformed probes, Denied → Not_Found → Stale
→ Invalid, zero/max(i64), first cancel label, repeated Signal, Unavailable,
wrong session, terminal race, equal retry and conflicting Settled. Observe
physical job capacity independently. No writer reorder or credential refresh.

### Handoff

`handoff-named.log` stops at broken_prepare_run step 5 before a write.
Drive slot_turn on the actual enqueued Jobs with no competing service.
Use real workerhost sockets, sync and ack hooks and the pinned gated child.
Observe pending ownership, Intent, exact predecessor, rename visibility,
directory durability, queue, flush and receipt separately for Prepared
and Confirmed. The pre-send hook precedes queue success. Inspect actual
sending state. Flush may show Committed without child receipt. Test broken
writes, wrong predecessor, stale frames, both losses, buffered Reserved
under stop without ack, owner loss and expiry. Compare child
AdmissionInterrupted and Indeterminate independently of parent status.

Use the locked instancehost path to observe Reserve, next ID, mkdir, Start,
issue and terminal journal. Check each ordered access row, input bytes,
route, level, grant, stamp and consent substitution through Source review,
verify_elected and child revalidation at the earliest applicable boundary.
Require zero issues and one for exact, retaining both digest pairs. Use
pinned catalog descriptors and separate Reload and Catalog Acknowledged
paths. Exercise every peer class and max generation. Capture pid/birth,
deadline, stop, wait, orphan versus reap, buffered exit, damaged evidence,
busy lifetime, wrong pin/birth, uncertain block, settlement, abandonment
and generation-retaining Idle. Prepared alone stays blocked. Never reuse
an abandoned session. Keep all compare_darwin fields and dispatch-loss tests.

Separate registry successor allocation from stale token operations and hub
ticket allocation. offer_publish owns its counter. Seed an explicit legal
preimage for ceiling tests before the history, never force an arbitrary
successor mid-run. Keep old gap and stale publish probes and negative serial
fixture. Bind taken serial and key to an independently increasing admission
ticket including Busy and untargeted consumption. Test unequal values.
A terminal winner cannot change even when exact stop returns Requested for
visible busy or the settled outcome after reap. Keep wrong-key Stale and
test finish-before-stop at both cuts. Retain competing_reserve_run after
Prepared receipt. The writer holds the key across prepare and Reserve,
so additionally demonstrate competitor-before-lock Stale and blocked
competition until release. Never unlock to realize the abstract schedule.
Review queue/flush and exit/reconcile/retire interleavings against the same
atomic sections. Preserve three slots, serial ceiling 2^56−1, display cutoff
2^53, max(u64), duration 1..86399000 ms plus 2000 ms.

### Approval

`approval-named.log` shows argv_binding_run step 2 Unauthorized versus Allow.
The adapter changes a tag while dd.decide has no argv input. Feed actual
ordered argv bytes and the distinct ticket digest to the private predicate
shared with read_ticket. Retain peer, wire, session, lease and grant checks.
Separate raw-ns predicate tests from real-clock apply and command evidence.
Use zero, window 600000000000 and one beyond, expiry−1/equal/+1, equal
successive samples and a regression still inside the window. Guard before
subtraction. Keep the five-second transfer timeout independent.

Propose a per-session last accepted authorization sample initialized at
ticket validation. Carry it across pre-attempt, positive reply and first
mutation. Check the install snapshot and grant sample in order too.
A narrow synchronous adapter observation may pass each local sample to
the launcher for comparison with its session value. Keep local clock and
grant checks mandatory for every adapter, with local prior-sample checks
even without launcher state. The observation can only veto. Review adapter
compatibility and all importers before this seam. Recheck after consume
before first enactment, retaining attempted-work uncertainty and spent
nonce on failure. Never restart or reconsume during authorized continuation.
Separate a side-effect-free rejected clock probe from an actual failed
authorization, which must abort. No injected production clock or grant mint.

Model outer run lock, installer acquire/release, attempted send, reply and
effect independently. Invalid wire may precede installer acquisition.
A competing open description under an existing lease observes Busy without
transferring that lease. Check acquire conflict and consume(conflict)
separately, recording which actor attempted each and zero extra consumes.
Do not report the holder as a failed competitor. Distinguish interrupted
fresh continuation from exact authorized Recover and read-only Complete.
Test caller, run, nonce, verified, root, verb, sequence, source, desired,
transaction and review independently, incompatible upgrade, rollback pin,
fenced, aliased and foreign layouts, expired and rejected recovery. Use
real physical preimages and offline transport negative, lost and late replies
alongside callback tests. Compare decision, primary, cleanup, publication,
lease balance, nonce attempts, effects, journal, receipt and inode inventory.

The base empty-desired prediction is historical. Launcher lines 203–213
already bind Recover to expected current. Preserve the empty-pin rejection.
The coordinator supplies a separate foreground main importing R/approval
and calling prepare_command_cut with exactly a borrowed nonnegative RUN_FD
and B,A,C pins (32 hex generation, colon, 64 hex digest). Reject malformed
arguments, lost lease and nonprivate paths. Use command_witness.py with
its command, cut-helper, source, toolchain, both digests and revision options.
Keep argv and over-window refusals, post-upgrade-swap preview with receipt A,
fresh exact apply consuming once, restored A/B inodes, cleared temporary
slots, unchanged receipt, Unchanged and repeat Complete with no new consume.

### Custody

`custody-named.log` reports Identity at absent_to_present_run step 1,
inventory(2), before substitution. R/custody/installed_darwin.odin shares
one primary label across initial apply and converted Status. Give each a
distinct diagnostic. Require sealed v3 install, full reread, creation
counts, lease balance and exact control, state, root and eight members.
Log the first divergent node, version, tag, pin and cleanup. If apply
fails, isolate descriptor/path, stage inventory and copy_current first.
Legacy conversion discards metadata evidence. Require independently
observed absence everywhere for successful occupied v1/v2 physical cases.
Use deterministic private absent vectors for codec and observation checks
and separate live v3 present and drift controls. Never remove provenance,
claim synthetic vectors prove live absence or skip a host class. Missing
physical prerequisites leave that case open. Denied or read-only legacy
access preserves bytes and inode. Only authorized save upgrades to v3.

Drive both samples through observe_provenance using actual byte fixtures,
ACL, sole exact name, extra/foreign names, ENOATTR, unstable reads and
lengths 0/1/4096/4097. Compare complete digests, unused zero, absent tag 1
and present tag 2 with nonzero digest. **Finding.** custody.qnt includes
a positive-length zero-digest class. The reader hashes bytes internally.
Exercise malformed zero stamps through valid_stamp and record validation
separately. A zero byte is not a zero digest. Keep any unmatched reader
obligation open for semantic review.

Keep one workspace and pinned run store through seal, stagePublish, create,
candidate inode class 3 and placement. Test missing seal with and without
absence, wrong store/workspace/bundle/sibling, both presence changes and
changed digest. Observe new destination independently. Decode every stored
field and installed sibling from disk. Use actual stage and copy paths.
If publication cannot be isolated with existing calls, return for separate
seam review. No stage production edit is included.

Drive save_next, observe_install and finish_unlink through pending file,
fileSync, rename, directorySync, crash/reopen, legacyDrift, substitution,
unlink, parentSync and completion save. Observe staged bytes, visible name,
durable record and in-memory pins separately. Check each side of each cut,
members 8 down to 1 then root 9, exact missing top, partial and already
absent resume. Substituted identity, sibling or stamp retains evidence
and prevents all deletion. Require actual committed cleanup authority
before retirement. Test inverse moves before receipt separately. A legacy
swap cannot promise a still-legacy journal after an authorized native save.
Track historical pins separately from live absence after removal.

A 4097-byte physical file exceeds record_bytes' 4096 cap before decoding.
Retain the oversized Record decoder obligation and separately require
physical Bounds. Include truncated/trailing Record and canonical 3408-byte
v3. Neither result substitutes for the other. Preserve uncertainty on
sync, journal, attempted work or cleanup failure.

## Coordinator acceptance

Use the exact individual wrapper sequence and evidence rules in the base
contract for every affected file. Preserve all original directed filenames
and add witnesses separately. The original inventory is as follows.

| Module | Directed | Required violations |
| --- | ---: | --- |
| owner | 23 | noAttach, noFence, noABA |
| overlap | 7 | noFull, noRace |
| handoff | 35 | noPreparedLoss, noStartLoss, noBlocked |
| approval | 30 | noSpentLoss, noApprovedRecovery |
| custody | 16 | noResumeUnlink, noSubstitution |
| install | 13 | noUndo, noResume, noRollback |

Require definedness and exhaustive safe via Veil after readiness check,
Rust simulation 1000 samples and traces each at depth 60 seed 12345,
directed Rust tests and Rust-first refutations 20000 × 60 seed 42. Require
unchanged safe to fail on skipPrepared, skipConfirmed, replaceRoute and
replaceLevel at premature ack or unauthorized issue. Keep the base state
target without truncation. Two heavy jobs globally, long last, 180 seconds
per search. Timeout gives no verdict and no identical retry. One isolated
system-kill retry. Missing engine leaves the gate open. Only the coordinator
may consider Java after native no verdict for one documented model with
immediate teardown. Never modify shared installations.

Retain install-named.log and install-sim.log (228 and 61000 rows per
deskrun1.log), overlap-named.log (61 rows) and appservice-none.log and
deskpriv1.log as historical controls. Keep install inverse swap, vacant
sequence zero versus occupied projection, review drift, sync cuts, codec
round trips and malformed controls, MAX_CHANGES 12, 64 iterations and
256 KiB public record cap. Require fresh current replay whenever inputs
change. Record exact file and step totals, full log path and terminal exit
for every process. Key formal evidence by model, transitive imports,
options, tools and Raven pin with commit, engine, states, bounds and seed.
Key replay separately by trace digests, current consumer and production
dependencies, fixture inputs, tools and build options. Reuse only intact
matching passes. Never count excerpts, missing rows or partial logs.

Follow the base private scratch and isolated HOME procedure. Keep artifacts
under .raven, offline synthetic inputs only. Borrow rows for one step, check
allocation failures, move owners once, synchronize shared observations,
stop and join before freeing callback storage, close descriptors and reap
each child. Keep one successful staged test per owner with exact marker
sets appservice 2, instances 33, desktopjobs 31, deliverylocal 27 and
original harness counts 18/26. Require scoped odin check and vet, package
and importer tests, fatal bad-memory mode, applicable sanitizers, safety,
package and check-mode gates at -o:none, release only as configured.

**Finding.** A root raven.json exists here, unlike the earlier survey.
Presence alone establishes no discovery verdict. Defer full project
discovery reconciliation, all original suites, mutation controls and
the complete mise run test to final integration once. No manifest change,
exclusion or new registration is authorized. All checks and unresolved
correspondences remain open at design handoff.
