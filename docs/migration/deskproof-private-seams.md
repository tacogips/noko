# Private Darwin observation points for desktop replay

## Invariant and decision requested

For each trace there is one owner of each live resource and one ordered
history. An observation must come from the call that owns the effect, or
from an independent read of that very object while the call is stopped at
the specified cut. A denied call cannot acquire the effect of an accepted
one. A child result, once published for a ticket and generation, remains
unchanged through writer failure, stop, wait, reconciliation and retirement.
The child can release the key before the parent returns. No ack without
durable exact publication and current authority, no progress on a stale
receipt, no second issue or winner, no reuse on uncertain evidence.

This requests independent approval of the **test boundaries** below. It
supplements [the base design](deskproof.md), [repair](deskproof-repair.md),
[owner fidelity](deskproof-owner-fidelity.md) and [the handoff correction](deskproof-handoff-counterexample.md).
All their obligations remain. This document changes no implementation,
transition, algorithm, model, proof, generated input, tool or acceptance
rule. It grants no production edit. A row needing an unavailable observation
fails explicitly. Keep its exact prefix and last good preimage. An adjacent
control cannot close it.

## Evidence available at design time

The supplied review `.riela/incoming/formal-desk-handoff-before-native.json`
approves phase one for handoff at
`7d3ce29fa5a522bf7ebb6db361a78b753122fab2`, correction
`3db3e00716f22109258a5f74866183c4f71d25c9`, model SHA-256
`07e0c0182b568cbb38bb85ec84c89028c91bec250709002443e9cb2a195924c3`.
It reports 28 retained safe conjuncts, 69 directed cases (35 + 10 + 24),
three 1,000 × 60 simulations, all 12 exhaustive checks of safe, tagStable,
pairStable and callbackClass at 64,015 / 1,625,043 / 812,717 states
(init / physicalInit / physicalSerialInit), seven original and eight
additional intended refutations and safe on all six pair/tag/class
negative prefixes. Preserve the cited desk-handoff7 log and summary,
deskref-handoff7 and deskmut7 logs, desk-handoff5 and both red
deskvfy-handoff6 physical logs. The frozen 12-state histories still fail
at edge 11. The correction changes the prediction at 9, observation at 10
and stability at 11. The review leaves native work and both minimized
physical regression pairs outstanding. It supplies no native pass.

The five `tests/deskproof/regressions/<lane>/receipt.baseline` sets and
portable logs preserve these first differences. Keep original, prefix
and preimage, their identities and exits, separate from positive discovery.

| Lane | Historical observation | Current source boundary |
| --- | --- | --- |
| Handoff | broken_prepare_run 5, spawn.turn unavailable | replay still stops at spawn, private jobs already drives real turns |
| Owner | aba_run 8, submitted wire became empty | pulse runs a whole poll, replay still looks ahead and undoes projection |
| Overlap | 101.itf.json 15, last.reason Busy versus Stale | query, policy, writer and pre-Start continuation now exist, same-next abstract divergence remains explicit |
| Approval | argv_binding_run 2, Unauthorized versus Allow | public policy lacks argv, reviewed wire, grant, conflict and receipt cuts still fail explicitly |
| Custody | absent_to_present_run 1, None versus Identity | installV3.apply, reread and legacyStatus now have separate diagnostics, same-history seal and intermediate save cuts remain missing |

Retain repair's historical install 228/61,000 and overlap 61 row controls,
owner generation evidence and all original failures. The peer-before-max
fixture now persists a targeted peer and the timer child has TERM modes.
Instances retains requested mode. Private custody distinguishes present
v3 and legacy refusal and still asserts actual absence. Source presence
proves no freeze or verdict. No complete new process logs or exits were
obtained here. Require coordinator receipts for each predecessor and the
exact reviewed inputs before enabling dependent work.

## Exclusive ownership and launch

Paths below use P = `tests/deskproof/private`, R = `tests/deskproof/replay`.
Names in the table are relative to the indicated directory. Each row has
one editor. Existing tests keep their names, positive and negative bodies
and ordinary execution. Add controls inside the named tests or companion
history. No new test declarations in product packages.

| Owner | File | Responsibility after approval |
| --- | --- | --- |
| Private jobs, P/desktopjobs | handoff_darwin_test.odin | stand-alone case setup, real writer fault and restoration, observations, reap, controls and existing markers |
| Private jobs, P/desktopjobs | child/main_darwin.odin | pinned offline child, callback observations and complete immutable report, existing timer and literal modes |
| Handoff, P/desktopjobs | handoff_steps_darwin.odin | staged package companion only, table, gates, turns, exact fault and actual replies for replay |
| Handoff, R/handoff | types_darwin.odin, itf_darwin.odin | typed inputs/observations and strict versioned decode respectively |
| Handoff, R/handoff | fixture_darwin.odin, admission_darwin.odin | resource/session lifetime and start provenance, then offer, review, admission and step requests |
| Handoff, R/handoff | replay_darwin.odin, compare_darwin.odin, replay_darwin_test.odin | ordered execution, field comparisons, paired positive and tamper tests respectively |
| Owner, P/appservice | owner_steps_darwin.odin | staged synchronous election, poll and client observations |
| Owner, R/owner | itf_darwin.odin, wire_darwin.odin, fixture_darwin.odin, replay_darwin.odin, owner_darwin_test.odin | typed history, independent file images, resources, step comparison, mailbox and negative controls respectively |
| Overlap, R/overlap | overlap_darwin_test.odin | paired fixture controls only. Keep wire_darwin.odin, store_darwin.odin, run_darwin.odin, slots_darwin.odin and replay_darwin.odin as existing consumers |
| Approval, P/launcher | approval_steps_darwin.odin | synchronous staged command-package ticket and session observations |
| Approval, R/approval | wire_darwin.odin, fixture_darwin.odin, replay_darwin.odin, records_darwin.odin, approval_darwin_test.odin | input and event validation, physical roots/transport, history, independent record comparisons, paired controls respectively |
| Custody, P/desktopdelivery/local | custody_steps_darwin.odin | staged deliverylocal metadata, save and removal observations |
| Custody, R/custody | wire_darwin.odin, native_darwin.odin, inventory_darwin.odin, record_fixture_darwin.odin | schema, resources, independent live inventory, raw file and codec controls respectively |
| Custody, R/custody | stage_darwin.odin, installed_darwin.odin, replay_darwin.odin, custody_darwin_test.odin | seal/copy, transaction cuts, ordered comparisons, paired controls respectively |

First freeze the reviewed Instances reader and
P/instances/review_authorize_darwin_test.odin with its 33 cases, then the
offline child and private jobs test including the added subcases before
handoff consumes them. Freeze P/desktopdelivery/local/custody_darwin_test.odin
and its diagnosed setup before custody replay. A missing actual-absence
pass stays outstanding. Keep P/appservice/generation_max_darwin_test.odin
unchanged. Serialize approval and custody integration on deliverylocal.
Any predecessor edit invalidates downstream evidence. Preserve independent
review and formal/proof acceptance before dependent native edits. Keep
install, other tests, command_cut_darwin.odin, command_witness.py, main,
check.py, cases.json, harnesses, mutations, manifests, discovery, pins and
vendor frozen. No script, scratch source rewrite or generated bridge edit.

**One route per trace.** Keep the checkout `MODEL TRACE.itf.json ...`
entry. Before effects bind the complete trace digest to coordinator-provided
model revision, schema, start, directed identity or seed/index and inventory.
Use a separately staged foreground companion only for a history needing
private access, selected at init. The checkout adapter owns decoding and
comparison. The companion owns **all** calls on that history's state,
including public calls. No public enqueue followed by transplantation,
second launch, second registry, fallback on failure or reopening an
independent transaction to answer a missing step. Ordinary package tests
and legacy direct calls continue synchronously without companion setup.
No environment switch, filename, expected outcome or failed parse selects
a permissive mode. A required missing companion is an error.

The coordinator stages the digest-checked production copy, relative
imports and plist per P/check.py, with only the assigned non-test companion
in its copied package. For launcher use the existing-main package via a
synchronous staged package test entry supplied by the coordinator. For
other packages use a coordinator-owned foreground entry calling the staged
companion. No checkout product symbol exposes private access. P/check.py
copies exactly one test and separately builds the sibling `noko`. It does
**not** copy steps files. Its ordinary test must compile alone. Keep the
fault subcase self-contained there. Staged replay must independently match
that frozen case's inputs, events and outputs. Without a coordinator entry,
transport and exact staged-source manifest, replay is blocked.

Use one pinned executable per selected lane, no PATH search, shell, arbitrary
path or verb from ITF. The coordinator fixes the absolute sibling path and
digest before dispatch. Validate the private parent, regular executable,
owner, mode and no-link identity before the sole foreground spawn. The
runner owns its pipes and wait status. The companion cannot launch another
companion. Only the jobs writer can spawn the sealed offline worker, once
per accepted spawn, including a separately authorized later generation.
One init, one request and one reply per indexed row
including init and stutter, then one close acknowledgment, EOF and checked
exit. Bind version, lane, trace identity, start and monotone index to each
frame. Use fixed-width tagged fields with checked lengths, at most 1 MiB
per frame, one request outstanding, exact validated inventory row count
(61 including init for full depth-60 simulations, directed length from its
own inventory). Keep larger files local and compare their full contents
there, sending bounded observations. Never trim a valid input to fit.
Use a 300 s outer watchdog per ordinary private invocation as today.
Bound companion work by the declared inventory and an absolute per-history
budget recorded before launch including all real deadline waits and cleanup.
Limit each ordinary interaction to 8 s, with separately declared real
deadline waits ending at the original deadline plus 4 s for observation.
No progress-based extension. Missing a cut fails. Keep the 60 s command
cut-helper bound. Reject duplicate, skipped, stale, truncated, oversized,
extra or trailing messages and any unclean close. Never pass a trace path,
expected fields, future rows, credentials or handles encoded as integers
across processes as authority. Compare matching private pins and bytes
through independently opened descriptors at public checkpoints.

Validate the whole input before launch, including exact vars, metadata,
indexed rows, duplicate keys, canonical integers, bounds, enum and operand
combinations. Preserve each decoder's existing limits including custody's
16 MiB. Dispatch only typed operation inputs and the validated action
discriminator. Return actual result, pre/post images, call counts, errors
and cleanup. Check init, last and every field after every step. Execute
identical dispatched rows again. Legal stutter retains the event and
performs zero effects. Never silently advance an in-flight operation across
a stutter. For each new observation require a matching unmodified positive
fixture and single-field tamper with the same stimuli, mode, start and
preimage. Prove the edit hit the intended occurrence and the comparison
fails there. Structural corruption fails before any effect. Preserve all
existing altered fixtures unchanged. A missing helper, mismatched digest
or unrelated earlier rejection cannot count as detecting a semantic mutant.
Use separately bound negative inventory entries for mutated bytes.

## Handoff at the first file sync

### One real invocation

Use fresh homes for subcases under broken_prepare_run, broken_reserved_run,
expiry_run and owner_loss_run. Conjoin every subcase with its original
case before emitting its single marker. Keep serial_run, timer, workerhost,
all 31 names and every original assertion. Never add a new Cut or print a
marker for a subcase. Keep 64 sync and 16 ack entries per witness, fail
on overflow. Record errors in hook-local storage, restore before assertions
or logging. A cleanup error fails the test even after a successful body.

1. Elect a real private owner, attach and wait for exact READY. The existing
   activation thread runs appservice only. Never run Jobs.service,
   open_elected (it spawns service), or another slot poller. Open with
   desktopjobs.open, borrowed run and lock descriptors, pinned sibling,
   incarnation, authority and hooks. Jobs duplicates both descriptors.
   Recover the three Idle slots synchronously and release initialization
   locks. Keep the legacy replay's by-value table with dir/owner −1 and
   held locks solely for its existing enqueue controls. Physical mode
   owns the returned pointer without copying Jobs.
2. For the two exact words start (offer_serial, Hub.next_ticket) at (0,0)
   or (2^56−2,0). Publish successor key 1, take serial 1 or 2^56−1 with
   key 1, allocate **ticket 1**, review B Concurrent, launch once, spawn,
   enter key, accept Prepare 1, lose expiry, observe child, persist broken.
   No peer, duplicate launch, sync transition or extra service turn.
   Separate the existing enqueue helper's duplicate refusal probe from
   this word. Keep it in ordinary controls. Seed (0,6) only for the bound
   independent-ticket run, take key 2 after wrong key 1 and obtain ticket
   7 via hub_post_desktop. Preserve actual hub queue ownership and limits.
   Do not offset physical tickets by peer count. Check Busy and untargeted
   consumption, stale invalidation, duplicate take, gaps, max and overflow.
   Keep the ordinary fresh-registry serial-ceiling fixture negative.
3. Select B through real reload and preview before the run. Check both
   digest pairs, stamp, key, operation, grant, selection, cohort, next and
   authority. Use launch → pending with copied argv, no pid or Intent →
   slot_turn → slot_spawn → desktop_spawn of the single pinned child.
   Check exact pid/birth, generation, ticket, wire, durable Intent before
   flush and no ack. Use child_open, host.run_desktop and child_prepare
   under visit_reserve. Arm before-prepare before spawn, flush Intent,
   wait for entry, sample the store lock, release the gate and poll the
   socket. Readability alone is insufficient. Require the matching
   Before_File_Sync for Prepared while still live. The synchronous call
   to slot_messages owns this entire receive and write. Never invoke
   another turn, wait/reap, stop, flush, transaction or competing writer
   while it is suspended. For the staged stream serve the next permitted
   observation requests inline at that hook. Do not look ahead to choose
   the failure. Keep a composed slot_turn control in a separate history.
4. Use the existing test Authority.verify duration input of 1,000 ms for
   the short expiry witness. The real slot computes now + duration + 2,000
   and the child validates the same deadline. Bracket spawn with wh.now_ms,
   check nonzero, ordering and overflow, then observe time strictly below
   deadline at hook entry and at or beyond it before accepting expiry.
   No clock override, record edit, synthetic stop, socket closure, signal,
   sleep-as-proof or expiry before frame validation. Preserve child_open's
   2,000 ms handshake, 5 ms polling, 3,000 ms readiness waits, 8,000 ms
   gate/timer backstops and 4,000 ms reap. Leave no child gate held while
   waiting for natural barrier failure. The short authority is a timing
   fixture. In a verify_elected history use its unmodified Reviewed result.
   Ungranted literal fit_review uses 300,000 ms, thus 302,000 ms on wire,
   beyond P/check.py's 300 s. Never relabel the short run as that control.
   Budget the full wait separately in foreground replay or keep it open.
5. For owner loss before expiry, READY detachment alone does not break
   child_parent_live. Serialize against owner_run with the owner's selection
   mutex after readiness, outside the state mutex. While the writer is
   paused, move only the exact private app.lock name to a fresh exclusive
   scratch name in the same directory. Keep its locked inode open. Prove
   named binding lost, original descriptor intact, child failure strictly
   before deadline, then restore that inode without replacement and recheck
   pins before releasing selection. For the successful-write/no-queue
   owner-loss control keep the name absent through the fresh owner_bound
   check. Never reenter a selection-taking call under this guard. No change
   to user permissions, flags or settings. Preserve the existing independent
   post-flush READY-loss case.
6. Record callback entry and actual boolean return separately from the
   surrounding alive checks. The child writes the exact existing result
   text only after run_desktop returns. For these subcases publish once
   through a checked exclusive private temporary, complete write, close
   and exclusive rename, with a separate bounded completion record for
   callback phase, return, pid/birth, ticket, generation, deadline and
   samples. Check child_close and exit. Do not rely on existence of
   `result`, a partial file or gate() after loss (it calls child_live).
   In the sync hook wait for **finished child** via timer_peek's
   waitid(EXITED|NOHANG|NOWAIT), retry EINTR within budget, require exact
   pid, CLD_EXITED and code 1. This leaves production the sole reap.
   Verify the complete report and stable inode before installing the
   fault, then reread after the writer and after reap. Never hold the
   child alive awaiting a parent ack after failure.

### A real failed persistence call with no successful file sync

In odin/workerhost/desktop_job_darwin.odin:265–316 write_all and the first
pin check precede Before_File_Sync. The intervening syscall before
After_File_Sync is c_fsync(fd) on the **temporary file**. The hook has
no fd or success argument. A directory redirection here cannot fail that
call. The following narrowly bounded descriptor substitution is proposed
for independent review in the isolated test process only.

* Before receiving, open independent run and instance-store directories
  by checked component walk with DIRECTORY, NOFOLLOW and CLOEXEC. Verify
  named and open device/inode, ownership and private mode against the
  elected run and frozen store. Use fresh openat descriptions, never a
  dup for a lock probe or the descriptor under fault for observation.
  Inventory the run directory before and during the hook using fresh
  descriptions for enumeration. Retain exact Intent bytes and pin,
  original instances.img bytes and pin, and the Idle peers. Open a private
  pipe after spawn, mark both ends close-on-exec, and first demonstrate
  that fsync on its read end fails with the platform's unsupported-fd
  error. Record return and errno. Keep a regular-file success control.
* With activation excluded by selection and no other descriptor churn,
  keep the selection guard from before descriptor preparation through
  restoration, with no state lock held. Keep all gate reads synchronous
  on the writer thread. In particular no test thread runs a second Jobs
  call. Preopen the witnesses and pipe, then
  open and close one disposable lowest-free descriptor immediately before
  slot_messages. Its number is **only a candidate**. Do not scan process
  descriptors, guess a fixed number or overwrite on number alone. At the
  hook require exactly one new `.desktop-` plus 24 hex temporary, no
  other delta, independent no-follow read of exactly the sealed Prepared
  record and EOF, and wh.desktop_file_at on that name and candidate.
  Require regular, private 0600, one link, matching device/inode, size,
  write-only status, CLOEXEC, final offset and disjointness from every
  retained descriptor including standard streams. The O_EXCL creation,
  empty preimage for this name, one writer, and independent read-only
  open distinguish the actual writer from a second open of the same file.
  Reject reuse, ambiguity,
  unexpected opens or any failed check before substitution. Retain a
  CLOEXEC duplicate of the verified writer's open description and original
  fd flags. Revalidate after child completion immediately before dup2.
* Only then substitute the calibrated pipe end over this exact writer
  number, verify the pipe identity, clear thread-local errno immediately
  before returning. At After_File_Sync capture errno **first**, before
  the existing disk read or any other call. Restore the saved description
  with dup2 and exact descriptor flags immediately, even on an unexpected
  result. Verify temp name, open pin, offset, contents and flags again.
  Workerhost alone closes its restored fd. Close the backup and pipe
  ends exactly once. Use an armed restoration guard for all fault paths,
  never restore over a number already released or reused. On uncertainty
  fail and contain the process, never continue that history.
* Require the calibrated error at the actual sync, exactly the two file
  callbacks, no directory callbacks, unchanged named predecessor and
  retained complete temporary, no other injected failure, failed slot
  write and no ack. The matching no-fault twin must pass both pin checks,
  rename and sync. A second control performs the same save, replacement
  and restoration with a duplicate of the original writable description
  instead of the pipe and must succeed. A mismatched candidate must be
  rejected without dup2 or a changed descriptor. The hook alone, residual
  errno alone, a failed re-pin,
  or a missing rename cannot certify the syscall. If identity, restoration
  or attribution cannot be proved, **leave the pre-sync row open**.
  This witnesses a real desktop_slot_write failure before file sync
  succeeds. A literal write(2) error after child exit is impossible at
  this hook because those bytes were already written. Direct capture of
  the raw c_fsync return or a pre-write barrier would need separately
  reviewed workerhost access outside this grant. Never claim either.

For the later After_File_Sync predecessor move retain and restore the
exact predecessor, prove the failed recheck and distinguish it from a
file-sync error. After rename redirect only Jobs.dir for the directory
fsync, restoring its own saved description and flags before subsequent
access. Read through the independent directory throughout. Prove visible
new bytes but old saved predecessor on failure. Keep success, wrong
predecessor and wrong-phase controls. An After callback runs even on
failure. Do not assert durability solely from its occurrence.

### Required observations

* During Prepare prove directory writer contention on a fresh store open
  using nonblocking flock, then free acquisition and release after child
  return. Only take this diagnostic sample outside the actual fault
  substitution. No competing run. Compare raw instances.img, then
  independently reread execution_transact after return. Require unchanged
  selection, next 1, zero rows, ENOENT for run-1, no receipt, reserved,
  Create, Start, engine, issue or journal. Preserve
  `false/Starting/0/AdmissionInterrupted` byte for byte. Before reap require
  saved and named Intent, failed, stop_at set, channel −1, ack Empty,
  zero ack hooks and internal Requested. Record actual visible snapshot
  separately. slot_messages does not call show. slot_turn can reap before
  show. Never invent a public Requested observation.
* Require slot_wait exact status 256, pid zero, reaped, non-orphan,
  non-busy, blocked Indeterminate, unchanged evidence and no reuse after
  slot_recover. Keep independent abstract keyHeld, blocked and retirement
  obligations open where the live service has released the key or latched
  failure. Fresh-owner recovery requires real reacquisition, birth/gone,
  lifetime lock, synced reread, exact pins and reconciliation.
* In the no-fault expiry twin observe all four hooks, saved Prepared,
  one pre-send callback with sent=false, no queue, flush or receipt,
  failed=false and Prepared still insufficient for reuse. For Reserved
  first require real Prepared ack queue, flush, receipt and durable
  reservation, next 2 and one Starting row. Require
  `true/Starting/1/Indeterminate` on failed child_start, unchanged
  reservation and no mkdir, Start or issue. Preserve the original
  Confirmed directory failure with visible Confirmed and saved Prepared.
  Distinguish successful callback then authorization loss and abandonment.
* Keep Instance and Concurrent at all three failure cuts, loss before
  and after observation, successful sync after loss, stopped buffered
  Reserved, both pre-send, queued, flushed, lost and stale receipts,
  real socket short reads, acknowledged Reload and Catalog, peer modes,
  targeted Busy before generation exhaustion, Full and untargeted block.
  A pre-send hook precedes fresh checks. Require sending and outgoing
  frame for queue, actual flush for sent=true and child evidence for
  receipt. desktop_queue only rejects closed or already sending. Do not
  synthesize a queue failure by corrupting the slot. A closed channel
  cannot deliver a second Reserved. A notice has no Prepare callback.
  Preserve unsupported retries, generic post-receipt failures and
  unobservable interleavings as explicit gaps.
* Keep the reviewed Source affirmative and offered Start, dismissal,
  replacement, stale key, mode edit with equal argv, invalid input,
  zero selection/launch on mismatch and payload wipe. Compare ordered
  access rows, input bytes, route, level, grant, stamp and consent one
  edit at a time at Source, verify_elected and child validation. Literal
  zero-access preview, the test verifier, child host.run_desktop and
  wire_seed's synthetic Catalog peer cannot certify the full CLI path.
  Require real catalog config/store pins, durable selection, grant,
  preview, run root, descriptors 5/6 and actual notice/receipt. Keep
  missing CLI or catalog coverage open. Preserve 2..320 args, 524288
  bytes including terminators, no NUL, child socket/lifetime 3/4,
  three slots, display cutoff 2^53, max u64 and duration 1..86399000 ms
  plus 2000 (Reload budget 2000), invalid 0 and 86399001.
* Preserve competitor-before-key Stale and, in a **separate** contention
  history, blocked writer through Prepare receipt until real release,
  then stale frozen writer. Never unlock to let a competitor win. Keep
  terminal-before-stop, exact Requested while busy, settled after reap,
  wrong key Stale, late repeated finishes, damaged records, wrong pins
  and birth, orphan versus wait, uncertainty without further signals,
  abandonment without ID reuse and generation-retaining Idle. Keep both
  timer children, ready event, Running brackets [0,50), [950,1000),
  [1000,1050), [1850,1900), [1900,1950) ms as applicable, one TERM
  and only the ignoring child one KILL, exact signal and reap.
* Keep distinct legacy 38-member Slot plus last, frozen 54-member Slot
  plus last and dispatched, and current with exact four-field history.
  Validate previous pair and recompute exchange and expected from event
  history independently, including stutter. Preserve both serial and key
  operands, original comparisons, altered issued/index and serial
  negatives. Idle-zero applies initially and where actually required.
  Keep both complete frozen words and minimized physicalInit and
  physicalSerialInit pairs under the counterexample document's routing
  rules. No historical violation enters ordinary positive replay.

## Other reviewed histories

### Overlap needs no private function

Keep the public walk over one pinned store. Use the actual preimage and
frozen root, birth, row, selection and revision, next, ordered sessions
and count. Compare historical run_queries, live decide_overlap and
host.run_desktop separately. The writer checks the frozen tuple **before**
policy. Freeze at 1, fill three, then probe the frozen request for Busy /
Busy / Stale. Freeze A, reload B with next unchanged, then probe for
Reserve / Reserve / Stale. Only writer Reserve advances physical history.
Keep the second historical post-state disagreement red. Retain both
recorded101 histories including the original step 15 and suffix.

Use run_guarded's fit → prepare → durable reserved → Create → before Start
continuation in one invocation. Independently pin the store directory
against the frozen device/inode. At reserved and before Create require
no-follow lookup of the correct run-N to fail with ENOENT only. Before
Start require a newly opened private 0700 directory at that name, matching
device/inode on descriptor and name. Retain predecessor and peer pins,
enumerate and compare the denied pre/post names as well as byte-identical
store and zero callbacks. An lstat alone cannot prove descriptor custody.
If the existing callback surface cannot expose that paired observation,
keep it open for a scoped run_darwin.odin review. Do not infer mkdir from
a before hook. Compare the suffix before teardown, then exact Cancelled
or Settled, no engine. Ordinary publication-only mode still refuses
reserved, requires Indeterminate and zero Create/Start. Keep physical
three-slot Busy versus two-slot Pending independent of store capacity.

Preserve sessions 1..3 and fourth attempt, two plans with both digests
and fit-owned grants, A/A/B, race and equal reload, Starting exclusion,
all malformed probes including count −1/4, retired, duplicate, reversed,
future and wrong held, Denied → Not_Found → Stale → Invalid, Unselected,
next 0, max(i64)−1/equal/+1. Preserve first cancel label, repeat Signal,
Unavailable, wrong session, racing completion, equal retry and Settled.
Keep all existing positive and altered capacity, writer, policy, callback,
frozen tuple, duplicate-field and abstract divergence fixtures.

### Owner

Follow the complete election and read tables in owner fidelity. One
synchronous owner, no activation worker or pulse for these histories.
Use desktop_owner_open, independent nonblocking app.lock and OPEN_LOCK
descriptions, pinned chain and prior READY checks. Distinguish Held,
free probe, two-incarnation HistoryLimit and mismatched prior root or
lock Refused before retirement. Observe READY, PROCESS, REPLY retirement
in order even if absent, OPEN unchanged, fresh incarnation and persisted
selection. Keep crash, replacement and stop/shutdown distinct. Missing
means actual missing status. Keep short, unsafe and failed reads separate.

Hold selection across poll_owner, release for desktop_owner_change and
select. Under state capture accepted transfer and clear, then release
state before IO. Observe named versus effective READY, refresh and
validation, local ack drain before OPEN, PROCESS retirement, claim rename,
sync, read and retirement, exact claim checks, challenge rotation and
pending admission. Keep immutable submitted, claimed, accepted, in-flight
and replied images. Require aba_run step 8 original wire then stale refusal
and zero deliveries. Test detach and expiry at each cut, failure before
rename versus visible unsynced publication, failed rotation, shutdown,
both max-generation mailboxes and stopped probe. No immutable flags,
permission changes or artificially rewound projection. Use private
scratch name faults only at demonstrably equivalent boundaries.

Exercise one real attach_owner loop decision for a submitted client,
holding serialization and original pins. Retain 5 s Open and 15/25 ms
client/service waits. Check expiry, chain, flock, client lock, named READY
pins, stamp and incarnation before lookup. Missing READY under contention
waits. Stale submitted identity refuses before lookup. Bound wrong nonce
waits after lookup. Exact echo requires private READY reread, matching
stamp/incarnation, chain and expiry again. Change each independently.
Rotation alone permits attach. Keep REPLY intact across probes including
A/B/A, before republish, stop, successful and failed retirement and death.
Never restart a terminated client to simulate another observation.

Today attach_owner and poll_owner have no intermediate observer.
The staged file can call whole operations and inspect accessible fields.
Local ack, attempted retirement counts, exact lookup and intermediate
claim/rotation cannot be certified by copying the code. Where needed,
reserve a separate review of odin/appservice/owner_darwin.odin for private
factoring of the same iteration and poll with unchanged caller, order,
locks, short circuits, waits, cleanup and composed controls. No such edit
here. Preserve the ordinary mailbox test and every historical schedule.

### Approval

Bind the original ticket digest to actual ordered arguments “up”, “A”,
“B”. Test swapping the last two with ticket unchanged, and independently
changing the digest with argv unchanged. Use lengths 2,1,1 from the
typed vectors, exclude array padding, reject embedded NUL. Launcher
args_digest adds a NUL after each argument. Keep it distinct from the
desktop job digest. Preserve the 474-byte NOKODLV1 frame, exact widths,
mode/flag bounds, parent socket peer and uid, SO_NOSIGPIPE, fd layout
3..8, root chain, lease contention and five-second transfer timeout.
Use read_ticket and open_session through the real offline foreground
parent. The symbolic argv vector exercises the digest predicate only.
It cannot replace a valid command. read_ticket checks nonzero caller/run,
not arbitrary equality against another identity. Exercise exact grant
equality at the actual downstream check. Report any earlier mismatch.

Keep raw ns vectors separate from actual CLOCK_MONOTONIC_RAW observations.
DEADLINE 800000000000, LIVE 200000000000, remaining window 600000000000
inclusive and one beyond, zero, expiry−1/equal/+1, equal and regressing
samples inside the window. Guard before subtraction. Require positive
nondecreasing accepted samples at ticket, installer snapshot, grant,
before send, positive reply and before first enactment. Rejected clock
probe leaves state unchanged. Actual refusal aborts. Never inject time
into production or replace an exact sample with live_deadline().

Hold outer run lease separately from install_run's independent flock,
adapter.acquire, install_locked, release, final snapshot check and close.
Probe acquireConflict and consumeConflict from new descriptions while
the holder remains acquired. Require Busy for competitor, no transfer or
extra attempt. Observe nonce attempt before transfer, negative, lost and
late replies, spent retry, exact one consume through continuation and
zero on preview, refusal before attempt and read-only Complete. Observe
first effect, journal, receipt publication, cleanup and actual inode
changes separately. Preserve attempted-work uncertainty. Check primary,
cleanup, decision, publication, release balance and caller/run/nonce,
verified, root, verb, sequence, source, desired, transaction and review
edits. Require real incompatible, rollback mismatch, interrupted fresh,
fenced, aliased and foreign preimages. An edited Snapshot alone proves
only policy. Keep all ordinary lost-reply, repeated consume/stutter,
tamper, contention and interrupted upgrade cases.

The current launcher has no session-wide prior sample. install_grant_matches
samples internally and install_locked proceeds from successful consume to
enactment without the requested independent clock veto. No private test
can add that protection. Raw sampled predicate factoring in
odin/cmd/noko-desktop-delivery/launcher_darwin.odin and observation of
installer cuts in odin/desktopdelivery/local/install_darwin.odin require
separate approval. A new prior-sample rule, adapter interface or pre-effect
check is a production behavior decision with its own reviewed gates.
Keep those obligations open. Do not mint grants or compare a simulated
answer as native.

Keep command_witness.py unchanged with command, cut-helper, source,
toolchain, both digests and revision. The coordinator's foreground
prepare_command_cut entry takes only borrowed nonnegative RUN_FD and
B,A,C pins (32 hex, colon, 64 hex), validates private path and lease.
Retain argv and over-window refusal, post-upgrade-swap receipt A sequence
2, preview unchanged, empty desired refused, exact Recover desired A,
one consume, original A/B inodes restored, scratch slots cleared,
Unchanged, repeat Complete with record and consume count unchanged.

### Custody

Use one workspace, independently pinned run store and install root.
Keep store alive through workspace close. Bind with
workspace_bind_stage_metadata. Record actual ACL absence, exact names,
length and bytes independently twice on the descriptor and verify name
and pin again. Empty list plus ENOATTR on both reads is tag 1 with zero
digest. Sole com.apple.provenance of 1..4096 bytes with stable nonzero
digest is tag 2. Unused is zero. Keep ACL, foreign, extra, unstable,
zero, one, 4096 and 4097 reader vectors through observe_provenance.
Compare full digest before mapping equality classes. Malformed positive
length zero digest belongs separately to valid_stamp and record tests.
A zero byte cannot supply that reader witness.

Require stage_seal_metadata, load_stage_metadata and verify_stage_tree
against actual workspace, bundle, store, source and sibling. Missing seal
only permits proven absence. Check stale store, workspace, bundle,
sibling, both presence changes and digest drift. Follow stage_from_build's
seal-before-publish_generation order, then copy_from_stage, copy_current,
independent creation observations and real placement. Pin candidate class
3 to the newly created inode and retain it through installV3(candidate).
Do not recreate a second stage via probe_stage or install_v3. These
remain composed controls. No stage production edit. An unisolatable
publication or missing offline build preimage leaves that cut open.

Check sealed v3 apply, Status reread and converted legacy Status separately.
Count one control, one candidate, eight members and 20 pending creations
(4 + 2 × 8), distinguish 11 final named objects from intermediate files.
Check preview, apply and Status lease pairs separately, one consume,
control/state/root, all eight member IDs, sibling, stamps, canonical bytes,
journal, receipt and slot placement. Bind source and destination separately.
Do not assign independent inode classes to one object as proof of distinct
siblings. Preserve exact foreignControl refusal and its entire inventory.
Require the requested physical layout, including actual root-only presence
where specified. Report any extra ambient stamps.

**Occupied legacy success still requires actual tag 1 everywhere** on
control, state, root, sibling and all eight members. Keep legacy_run/v1,
legacy_run/v2 and legacy_drift_run unconditional. Keep the ordinary live
inventory test's Ready/Identity comparison, v3 positive and same-inode
legacy refusal, byte and inode preservation and zero additional consume.
Implicit legacy_absence, scripted metadata or a successful refusal cannot
earn an absence marker. If natural private creation lacks the required
layout, report first case, step, node, version, tag, pin and cleanup and
leave that gate open. Never strip or set system provenance, change ACL,
permissions, OS settings or user data, skip by host or choose expectations
from observed output. Only authorized save may upgrade to v3.

Keep 3408-byte canonical v3, truncated/trailing Record, physical 4097
Bounds versus independent decoder Record at cap 4096. Drive save_next
through fresh pending, write_pending bytes, file sync and readback,
close, predecessor and scope checks, rename, directory sync, recheck
and final in-memory publication. Observe visible and durable bytes
separately. Crash drops owners and reopens real names. Never infer
durability from a surviving rename. Observe_install must validate each
reopened layout. Separate inverse moves before receipt from committed
retirement. Require actual matching receipt, cleanup authority and exact
pending pin for finish_unlink, members 8 down to 1 then root 9. Verify
remove_owned, parent sync and completion save independently, including
partial, already absent and exact missing top. Substituted inode, sibling
or stamp prevents deletion. Keep historical pins after absence, no
rollback of a published v3 save, and uncertainty on sync or cleanup
failure. Preserve repeated reopen and terminal stutter controls.

The created callback sees empty nodes. It cannot report later write or
sync success. Existing seeded crash images remain controls. Intermediate
write_pending/save_next and remove_owned/finish_unlink cuts not reachable
through whole calls remain blocked pending separate private factoring
review of odin/desktopdelivery/local/install_records_darwin.odin and
install_tree_darwin.odin. Likewise any missing jobs cut requiring changes
to odin/desktopjobs/slot_darwin.odin remains outside this proposal.

## Cleanup and coordinator gates

Resolve the checkout build root with scripts/odin_paths.py before HOME
changes. Use a fresh private run.XXXXXXXX there, TMPDIR/TMP/TEMP inside,
fresh private HOME and XDG paths per case, umask 077, telemetry disabled,
offline synthetic inputs only. No real home, provider, credential, visible
desktop or global setting. Binaries, generated traces and complete logs
stay under coordinator-owned .raven. Clean only owned scratch. Pin and
verify production, fixture, helper, child and plist digests before and
after. No access to shared installations is needed for fixture code.

Check bounds before arithmetic, sizes, allocation and full append counts.
One stable owner per handle and allocation. Clone borrowed data before
row or arena expiry. Use checked poly-data thread creation, lifetime
comments, mutex or release/acquire and join before reading results.
On all exits stop accepting work, release gates, restore faults, close
channels, wake and join workers, reap each owned child exactly once,
clear pending and offers, detach callbacks, destroy Jobs, stop/join
activation, close owner and witnesses, then free backing. No signal after
uncertain wait and no free after uncertain join. Handle short IO, EINTR,
sync, close, restoration and cleanup errors before reporting success.
Retain first mismatch plus all cleanup failures. Never log raw authority.

Require exact singleton finished tests and marker sets appservice 2,
Instances 33, desktopjobs 31 and deliverylocal 27, original harness
counts 18/26. Preserve all directed sets (owner 52, overlap 11, handoff
69, approval 39, custody 25, install 13), all original names, negatives,
mutants, regressions, proof and replay obligations. Keep MAX_CHANGES 12,
64 installer iterations, 256 KiB public record cap and the four Execution
theorems. No arithmetic or codec change. Stop for theorem-first review
if one becomes necessary.

Coordinator alone retains individual formal.py checks, ready Veil,
definedness and exhaustive safety at every approved start, additional
handoff properties, Rust simulation 1,000 samples and traces per start
at depth 60 seed 12345, directed seed 12345, Rust-first refutations
20,000 × 60 seed 42 and intended failing edges. Keep the sub-10,000 state
target open without truncation. Two heavy slots globally, long last,
180 s per search, no identical timeout retry, one isolated system-kill
retry, missing engine or timeout no verdict. Only documented single-model
Java fallback after native no verdict with immediate teardown. Reuse only
intact matching source, transitive import, options, tools and Raven pin
evidence. Preserve previous verdicts. Key current replay separately by
consumer, dependencies, fixture, build and trace digests. Demand exact
nonempty inventories, file and row totals, full log paths and terminal
exits for every process. No partial-log credit.

Keep scoped Odin check/vet, changed and importer tests with fatal bad
memory, allocation failure controls, applicable address/thread sanitizers,
safety, package and check-mode gates at -o:none, speed only in configured
release mode. Defer complete discovery, all remaining models, proofs,
mutations, acceptance and one full mise run test to final integration.
No checks were run for this design.
