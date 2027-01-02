# Desktop proof integration Dec 31

Survey ranks 10 and 11 remain open for exhaustive protocol checks and
differential replay. This is a source review, with no verification verdict.
Keep the existing gates and independent fixtures. The first integration
risk is **authorized recovery with a nonempty current bundle**.

## Evidence to retain

* `odin/instanceexecution/model.qnt:186–209` bounds active history to one
  per key and refuses duplicate dispatch. `proofs/Execution.lean` there proves
  `reachable_holds_one`, `terminal_is_final`, `cancel_keeps_others` and
  `exhausted_is_identity`. Keep its runs, proofs and replay on the default path.
  Overlap needs a separate invariant.
* `tests/app_shell/desktop_owner.py:115–202` races two opens, preserves the
  lock inode across death, discards damaged and stale requests, refuses held
  opens on shutdown or expiry and rejects old actions across A/B/A and
  member recreation. `tests/app_instances/desktop_runtime.py:149–187`
  requires distinct tickets, one dispatch and reap each, winners cancelled,
  completed, completed, plans 1=2≠3 and unchanged journals after late cancel.
  Lines 264–345 and 391–424 cover both file and directory sync cuts, both
  pre-send pauses, a competing winner, damaged journal, orphan versus reap,
  no early directory and no reuse of abandoned session 1. Retain child cuts,
  catalog, CLI and dispatch-loss cases too.
* `odin/workerhost/desktop_job_darwin_test.odin:23–54` rejects early,
  substituted and repeated writes and reopens Confirmed.
  `odin/desktopjobs/admission_darwin_test.odin:8–48` freezes two active IDs
  and both digest pairs with reload number zero. Neither checks the entire
  parent/child exchange.
* `tests/desktop_delivery/core/transaction_test.odin:93–154,158–216,220–252`
  follows production previews through each effect, compares restored or
  committed slots and repeat acknowledgements, fences grants and partial
  retirement and checks example codec round trips. Add an independent
  schedule oracle and crashes **during** undo. Keep
  `install/install_darwin_test.odin:607–666` under that suite, which
  interrupts committed uninstall twice and checks both retired inodes,
  missing icon and final removal. Keep all filesystem failures and
  `command/check.py:259–320`, including the foreign sentinel, upgrade,
  rollback, two read-only recoveries and uninstall.
* `odin/desktopdelivery/local/metadata_darwin_test.odin:54–179` already
  checks unstable/extra attributes, digest vectors, 3408-byte v3,
  canonical decoding, legacy absence and short output. Keep
  `tests/desktop_delivery/install/metadata_darwin_test.odin:120–298,314–410`
  for staged and installed substitutions, malformed wire, legacy reopen,
  unchanged state bytes/inode, no pending file and replaced state refusal.
  The remaining question is custody across intermediate saves and restart.

## Phase 1 · Independent Quint contracts

Place the following modules under `tests/deskproof/`. Each has `init`,
`step`, `safe`, directed `*_run` witnesses and the named refutations below.
Record op (`init` initially), all inputs and observable outputs in the
post-state. Use finite tags for exact equality, stale and foreign identities.
Preserve an old token through a switch or reuse. Never wrap it back to fresh.
Use boundary classes below, equal and above, instantiated at real widths in
replay. Split independent decisions from persistent histories. Use transient
observation steps that return to their originating state, saturating counters
at the first violation and retaining the violation. Target fewer than 10,000
reachable states per checker including trace fields. Split by interface if
necessary, preserving every transition and checking shared witnesses on both
sides. Never truncate exploration.

### Election and admission

1. **owner.qnt** models two contenders for one pinned app/run/lock chain,
   one serialized Open, two incarnations and selections A/B. Separate lock,
   host attachment, ready, submit, consume and rotate challenge, pending,
   delivery, reply and final read. Only the attached holder publishes ready.
   Require exact stamp, incarnation, challenge, lock, profile
   pin/materialization and live expiry on consumption.
   Delivery requires an attached, live, current and accepting host and a
   successful callback. Reply drains accepted and echoes the exact request.
   Recheck ready stamp, incarnation, chain and expiry before client Attached.
   Detach, stop and selection change clear pending and accepted. Unchanged
   selection at max(u64) remains valid, a changed one clears the stamp. Stop
   suppresses delivery. Refute `noAttach` with Elected then Attached, `noFence` with
   submit → crash → lock acquired after submission → Refused, and
   `noABA` with A/B/A rejecting the old Open. Include pre-submit takeover,
   challenge replay, replaced lock, failed publication and expiry at each cut.
2. **overlap.qnt** models one locked key, sessions 1,2,3, two selections
   and a fourth attempt. Fold active rows in admission order. Independently
   require strictly increasing nonzero IDs below nonzero next, live rows,
   revisions in 1..row, both digests, and last active equal to held (empty
   iff no held). Probe retired active, duplicates, reversal, zero, future,
   count −1/4, wrong held and mode/op. Preserve Denied → Not_Found → Stale
   → Invalid precedence. Concurrent Run at three is Busy, absent/outdated
   selection Unselected, next 0 or ≥ max(i64) Exhausted, predecessor valid.
   Future Reload is Busy with any Starting, otherwise Select or unchanged
   even at capacity. Distinguish this decision from physical slot availability.
   Refute `noFull` with Reserve/Start 1,2 on A, reload B, Reserve/Start 3,
   fourth Busy. Refute `noRace` with duplicate frozen next, one Reserve,
   stale loser and blocked reload. Keep each admitted selection/grant fixed.
   Targeted cancel cannot change peers. Exercise first Update, repeat Signal,
   unjournaled Unavailable, wrong session Not_Found, completion racing cancel,
   equal terminal retry without effect and conflicting Settled.
3. **handoff.qnt** follows one distinguished slot, a competing identical
   session and a different ticket. Link to the frozen cohort above. Separate
   offer serial/key take, affirmative review, launch enqueue, spawn and durable
   Intent, Prepare, durable Prepared, Prepared_Ack queued/flushed/received,
   Reserve publication, Reserved, durable Confirmed, Start_Ack queued/flushed/received, mkdir,
   Start, issue, terminal, stop, exit, reconcile and Idle. One service writer
   compares the exact predecessor. Track visible rename separately from
   successful directory sync. Sending requires successful persistence,
   matching record, owner, live deadline and no stop. Flush may mark
   Committed before receipt. Only live exact receipt enables the next child
   action. Allow buffered Reserved during stop to persist without sending.
   Keep reload/catalog Intent → Acknowledged separate from instance barriers.
   Duplicate take fails, stale invalidate preserves a newer offer, old ticket
   is Refused, wrong stop key Stale, exact live stop Requested. No second
   issue after loss, stale report or competing offer. A failed prepare
   yields AdmissionInterrupted, a failed reserved callback Indeterminate.
   Launch returns Pending with an enqueued ticket, Busy if all three slots
   are unavailable, or Indeterminate for an untargeted block. After enqueue,
   spawn checks the same-target peer for Confirmed, no pending ack, no block
   and a newly reviewed concurrent run or reload. Peer refusal is Busy.
   Generation exhaustion then returns Indeterminate and blocks the slot.
   Successful spawn returns Pending with a child and durable Intent.

   Refute `noPreparedLoss` with lost first ack, no Reserve, Prepared blocked
   even after competitor settles. Refute `noStartLoss` with lost second ack,
   reservation present but no mkdir/Start, exact exit and lock, confirmed
   abandonment then Idle with generation retained and next session advanced.
   Intent alone retires Refused for instance runs. Prepared, damaged evidence,
   busy lifetime, wrong birth/pin or uncertain wait cannot authorize reuse.
   Confirmed requires exact settled readback or proven absence. Preserve one
   terminal winner. Refute `noBlocked` with uncertain wait and no further
   signal. Probe late finish, broken write, owner loss and generation max
   (Indeterminate, blocked). Use separate faulty step variants bypassing
   Prepared persistence, Confirmed persistence, reviewed route and access
   level respectively (skipPrepared, skipConfirmed, replaceRoute,
   replaceLevel). Refute unchanged `safe` for each, requiring the first
   premature ack or unauthorized issue. Normal mismatched ordered access
   rows, input bytes, route, level, grant, stamp or missing consent issue zero.

### Installation and approval

4. **install.qnt** uses distinct current A, previous B, incoming C, foreign X,
   two roots, before/after receipt and a lock-local recovery origin. Use
   these independent effect lists. Begin with Write_Intent, finish with
   Publish_Receipt, Start_Cleanup then Remove_Tree for each occupied retired
   slot in current/previous order, then Clear_Intent.

   | Operation | Between intent and receipt |
   | --- | --- |
   | First install | Copy_Candidate C, exclusive candidate → current |
   | Upgrade | Copy C, retire B if present, swap candidate/current, move candidate → previous |
   | Rollback | Swap previous/current |
   | Uninstall | Retire current, then previous if present |

   Enumerate matching prefixes from physical IDs and pins, journal, receipt
   transaction/review/sequence, cleanup bits, partial and incomplete flags.
   Require exactly one next position for an admissible observation **within
   the selected schedule and origin**, excluding its end after intent clear.
   Sync stutters share a position. Before receipt undo moves in reverse,
   restore A/B, remove only recorded C, clear. Permit incomplete C only at
   initial copy or its restored cleanup. After receipt allow only remaining
   retirement and clear. Partial means precisely the next removal source.
   Preserve prior trees until commit and never remove current/previous.
   Crash before/after every effect and sync, dropping active transaction and
   recovery origin. Re-preview and capture a new origin under lock, including
   crashes during reverse moves and partial removal. Refute `noUndo` after
   upgrade swap and interrupted reversal, `noResume` after committed partial
   uninstall, `noRollback` after rollback receipt and repeated Complete.
   Require unchanged sequence on undo and exactly +1 on commit. Probe 0, 1,
   max−1 and max(u64), refusing fresh work at max as Malformed.

5. **approval.qnt** separates preview, acquired lease, consume attempted,
   positive reply, effect and release. Bind argv digest, caller/run, nonce,
   verified grant, root, verb, sequence, source, desired, transaction and
   review. Recovery desired equals expected current. Check monotonic raw ns,
   zero, expiry−1/equal/+1 and ticket remaining 600000000000 ns and one
   beyond. Reject lost/negative reply or expiry after reply without retrying
   the spent nonce. Preview and read-only Complete consume zero, mutation
   consumes once under custody. Recheck each decision. Refute `noSpentLoss`
   and `noApprovedRecovery` with nonempty A. Probe incompatible upgrade
   (Unauthorized), wrong rollback pin (Mismatch), changed root/review
   (Stale), active recovery conflict (Busy), expired fresh/recovery grant
   (Unauthorized), interrupted forward continuation, fenced, aliased or
   foreign layout (Recovery_Required). Denials produce no effect.
6. **custody.qnt** tracks one distinguished node and a sibling, parameterized
   by stage root/member, candidate, installed/retired, control and state.
   Bind stage seal to workspace and bundle pin in the independently pinned run
   store before publication. Missing evidence permits only observed absence.
   Keep source and newly created destination observations independent.
   Unused is zero, absent tag 1, present tag 2 with nonzero digest. Require
   no ACL, exact sole provenance name or confirmed absence, two identical
   observations, lengths 0/1/4096/4097 (present zero invalid). Move stamps
   with identities through swap and reopen. Preserve v1/v2 absence semantics,
   write v3 only on authorized save. Track pending file, sync, rename,
   directory sync, ready/removed and pending unlink for members 1..8 then
   root 9. Reopen before and after unlink, including missing top with exact
   pending removal. Refute `noResumeUnlink` for exact retirement and
   `noSubstitution` for changed stamp or inode after save blocking deletion.
   Include absent↔present, changed digest, wrong sibling and stale store.

No arithmetic or codec algorithm changes here. Keep existing Lean obligations.
Check bounded codec identity by enumerating every reachable record class in
replay. This does not prove arbitrary byte strings. If the algorithm changes,
first state and prove decode(encode(valid record)) = record and encoded size
within its format cap for that change, then compare native vectors.

### Phase 1 · Physical observations and historical regressions

The amendments follow [the reviewed deskproof repair](deskproof-repair.md).
The default `init` and the original directed names retain the abstract
obligations. Also check `safe` and definedness from `physicalInit` in each
amended model and from `physicalSerialInit` in handoff. Use the same `step`,
full searches and simulation bounds. Check the original negative predicates
and handoff mutants using their original initial relation. Keep the original
witnesses in the directed inventory.

| Model | Original | Added | Distinct physical observation |
| --- | ---: | ---: | --- |
| owner | 23 | 14 | Effective READY versus named READY bytes, OPEN versus PROCESS, accepted versus in-flight ack, and client wait versus final refusal |
| overlap | 7 | 4 | Historical query, policy on the live cohort, and the locked writer's result with its frozen binding, selection, next and ordered cohort |
| handoff | 35 | 10 | Registry serial versus hub ticket, enqueue versus slot turn, pre-send versus queued/flushed/received, and child failure versus parent stop |
| approval | 30 | 9 | Wire validation versus lock-local decision, outer versus installer lease, separate sampled authorization cuts, attempted nonce versus publication |
| custody | 16 | 9 | Sealed v3 apply versus converted Status, legacy absence versus live metadata, decoder rejection versus physical read bound, and inverse move versus committed removal |

Keep the old challenge replay with accepted work outstanding. In the
composed owner poll transfer accepted into an ack and drain it before OPEN
rename. Selection can invalidate READY authority with the old named record
still present. Keep the old submitted image until claim. Retain exact and
wrong nonce reads, and inspect the owner chain and expiry on the live
native observation. History exhaustion in the finite model and lock
contention have separate outcomes.

The same overlap prefix can have live policy Busy and writer Stale.
A changed selection can also yield live policy Reserve and writer Stale
with the same next session. The physical relation advances durable rows
only on writer Reserve. Record fit, prepare, reserved and create separately.
Check their native order, refusal bytes and peer state using the locked
store. Keep the independent slot capacity control.

The original handoff competitor can win after Prepared receipt in the
abstract relation. The physical relation observes a winner before the key
lock or competition blocked while the writer holds it. Keep settlement
immutable even when an exact live stop returns Requested or a reaped
ticket returns its terminal outcome. Check handoff, approval and custody
`dispatched` on each transition, including repeated real actions and
terminal stutter with a retained event.

Launcher ticket validation uses the ordered argument byte vector and an
independent digest class. Keep wire refusal before installer acquisition
distinct from a grant denial under a lease. A competing open description
can observe Busy while the holder retains custody. Compare snapshot,
grant, pre-attempt, reply and first effect samples in order. Keep a
side-effect-free clock probe distinct from an authorization failure.
A failed post-reply sample aborts before mutation with the nonce spent.
The command witness still independently checks authorized recovery with
the nonempty current pin and read-only Complete.

Use independent metadata observations for the control, state, root and
eight members before accepting occupied legacy Status. A successful v3
apply and a refused legacy Status may occur in one history. Keep an
abstract positive-length zero-digest input for malformed stamps. Exercise
the physical reader with real byte fixtures. A 4097-byte file reaches
Bounds at the read boundary. The separately retained decoder obligation
requires Record. Verify that a pending unlink follows committed retirement
authority and that live absence does not erase the historical pin.

The historical negative pairs live under `tests/deskproof/regressions/`.
Each model directory stores an exact prefix and its last passing preimage
as `.baseline` files. The receipt records the frozen probe and source
identities, original complete trace and log digests, first field and step,
exit codes, exact prefix digests and separate portable log digests.
Portable logs replace absolute trace paths with basenames. The complete
original ITFs remain in the coordinator archive. Baselines are inputs to
historical reproduction only. They never enter positive trace discovery.
Any routable positive fixture needs the approved same-history native
adapter and complete typed inputs. A model witness or a historical
expected difference leaves native correspondence open.

## Phase 2 · Only after coordinator acceptance

Use `tests/deskproof/replay/` as an external Odin consumer. Follow
`odin/appscreens/fence/replay/main.odin` for an argv-driven program with
its own strict ITF decoder using `core:encoding/json`. Reject malformed
rows before dispatch. Decode inputs
only, compare init and every post-state, refusal, counters and exact effect.
Use directed traces for every witness plus seeded ITF. Never drive effects
from expected fields. Use the following production boundaries.

* Call `appservice.desktop_owner_open/observe/select/attached/deliver/stop/close`
  (full `desktop_owner_` prefix), `desktopjobs.offer_publish/take/invalidate`,
  `launch/stop/snapshot`, `instanceexecution.cohort_add/decide_overlap/decide`.
  Use the private Darwin fixtures below only for inaccessible cuts.
  In `desktopjobs` use real workerhost socket pairs,
  slot files, sync/ack hooks and `slot_messages/child_barrier/slot_recover`.
  Pair with the existing driver through `instancehost.visit_reserve` and
  `run_darwin.odin:382–420` for actual store writes. Check persisted bytes,
  blocked/reaped/orphan flags and dispatch count. Preserve 5 s Open,
  15 ms polling, 3 slots, serial ceiling 2^56−1, recovered display cutoff
  2^53, duration 1..86399000 ms plus 2000 ms allowance, TERM/KILL at
  1000/1900 ms. Use event barriers and real clock units.
  Map owner `hostAttach` to the shell's attachment notification, `deliver`
  to the main-thread delivery call and its callback count, `reply` to the
  service poll that drains accepted, and `read` to the client's exact reply observation.
  The modeled read finishes the single client observation. It leaves the
  production reply file to its existing lifecycle. Map handoff `launch` to
  the public enqueue and `spawn` to the later slot turn calling `slot_spawn`.
  The `Enqueued` phase has no child or Intent. `Rejected` ends the modeled
  ticket with the physical slot idle and unblocked.
* Call `desktopdelivery.decide/capture_recovery` before and after each
  physical cut. Compare full preview, source/destination preimages, intent,
  next IDs/state, transaction, review stability and resolution. Round-trip
  state, receipt and journal through public encoders/decoders, require
  canonical re-encoding, truncated/trailing Record and over 256 KiB Bounds.
  Keep MAX_CHANGES 12 and 64 native iterations. Use `local.install_preview`
  and `local.apply` with real decide, private pinned roots and recorded
  callbacks. In `desktopdelivery/local` exercise private `save_next`,
  `observe_install`, `finish_unlink` and record codecs at intermediate
  inventories (4096-byte cap). Compare primary, cleanup, publication,
  remaining slots, lease balance and reopened identities. Identity drift
  during observation gives Identity/Recovery_Required, malformed record
  Record, contention Busy. Preserve uncertainty after attempted work,
  journal, sync or cleanup failure. Verify Committed versus Unchanged
  against receipt transaction on Complete.
* **Command witness required.** Drive the foreground launcher fixture with
  a journal after upgrade swap, receipt still A. Preview Recover then apply
  the exact review with a fresh ticket. Require one consume, restored A/B,
  Unchanged and repeat Complete. `odin/cmd/noko-desktop-delivery/launcher_darwin.odin:203–212`
  builds desired from the empty recover bundle. `installer_darwin.odin:46–50`
  normalizes only a policy copy. `local/install_darwin.odin:267–282,301–312`
  checks the original against A, predicting Unauthorized/Authority before
  consume and Recovery_Required publication. The fixture grant at
  `install_darwin_test.odin:236–252` supplies A directly. Keep a divergence
  open for the command owner to bind desired at grant construction. Never
  normalize replay input or relax grant equality to obtain a pass.

### Private Darwin fixtures

Follow `tests/catalog_lifecycle/check.py:557–566`. Keep one standalone
`*_darwin_test.odin` fixture per owner under `tests/deskproof/private/<owner>/`
with the production package name. For each run copy the current `odin/`
tree into private scratch preserving relative paths, excluding existing
`*_test.odin`, proofs, binaries and Raven output. Resolve pinned vendor
imports read-only as in that precedent. Add the fixture only to its copied
package. Verify production source bytes against the checkout before and
after execution. No production edits, exported hooks or test declarations
in the original packages. Keep the public replay against the checkout.

Run `odin test` on each staged package separately with `-vet -o:none`,
`-define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true -define:ODIN_TEST_THREADS=1`
and a distinct `-out:` under the run's Raven output. Require exit zero,
one completed test per fixture and every Phase 2 case and observation
assigned to that owner. Record fixture and source digests and reject
missing cases. Keep the original suites intact. Both the source declaration
count (`tests/app_shell/harness_test.py:test_counts`) and the first-run
summary (`tests/app_shell/harness.py`) must remain 18 for `appservice`
in `verify:app-shell` and 26 for `appscreens/instances` in
`verify:app-instances`. Leave the harness, mutation runs and mise rows unchanged.

* In `appservice` elect with a private HOME and no activation thread.
  Under the selection lock set generation to max(u64) and use `set_stamp`
  to publish the matching generation in memory. Require `update_selection`
  to retain the unchanged selection and `poll_owner` to publish a readable
  matching ready record. In separate cases populate and confirm a live
  pending or accepted request under the state lock, then release that lock.
  Change the private profile selection and require `update_selection` to
  return false, zero the stamp, clear pending and accepted and never wrap. Drive
  `poll_owner` under the same lock and require ready retirement and no reply
  or delivery. Close the owner after releasing the lock.
* In `appscreens/instances` (package `instances_screen`) use a real private
  target and fresh successful `desktop_preview` for each case. Hold target,
  payload and stamp stable. Supply counting selection and launch callbacks
  with no external effects. Require an unchanged affirmative control to
  reach launch once. Perturb one frozen `local.Review` field at a time
  before `desktop_authorize` (desktop_reader_darwin.odin:258–283). Require
  Stale and zero launches for comparison mismatches. Check the recomputed
  preview succeeds and differs before claiming this branch. Mode also
  drives preview. Test invalid requests separately with their specified
  refusal and zero launches. They cannot replace a Stale witness.
  Check deferred offer invalidation, cleared
  review, preview ID and payload after each authorization.
* Stage the socket and recovery cuts in `desktopjobs` and intermediate
  save, observation, unlink and codec cuts in `desktopdelivery/local`
  (package `deliverylocal`) by the same method.

## Coordinator evidence

On each machine change update its transitions, witnesses and replay mapping
together. Leave root configuration, dispatch, scheduling and all existing
gates unchanged. There is no deskproof group. The coordinator's stage 4
`formal.py group test` selects `.`. Give each file a module matching its
stem and conventional `init`, `step`, `safe` so default discovery can
simulate it and run its named witnesses. Expect one model part per file.
Add no deskproof manifest entries or exclusions. In particular,
`formal_group.py:config_at` rejects verify, refute and engine keys even
for unrelated groups. Project simulation cannot discharge the searches.

The offline executable reads private stores and uses sockets. Keep it
outside project replay discovery by using the self-decoding precedent
above, without a quint-odin import, decoder manifest or replay registration
(`.riela/reference/raven.md:418–421`). Never claim empty runtime inputs.
The coordinator must reconcile the dispatcher's stage 4 listing against
the existing inventory plus the new model parts. Any unresolved item,
unexpected build or replay, or missing declared inputs blocks integration.
This checkout lacks the coordinator's root `raven.json` required by
`config_at` for `.`. That prerequisite remains open. Do not supply a
partial manifest. Any future minimized ITF regression also needs a reviewed
positive route and complete runtime inputs before project integration.

For **each** Phase 1 file use only the following individual invocations,
from the checkout root. Substitute its path for MODEL and use separate
fresh random and directed directories per model under `.raven`. Stop on
any unsuccessful operation. Repeat the NAME line for every named negative
in that module and the MUTANT line for each of the four handoff mutations.

```sh
python3 -B scripts/migration/formal.py raven quint check MODEL
python3 -B scripts/migration/formal.py quint run MODEL --backend rust --invariant safe --max-samples 1000 --max-steps 60 --seed 12345 --n-traces 1000 --out-itf "$random/{seq}.itf.json"
python3 -B scripts/migration/formal.py quint test MODEL --backend rust --match '_run$' --seed 12345 --out-itf "$directed/{test}.itf.json"
python3 -B scripts/migration/formal.py raven quint verify MODEL --invariant safe
python3 -B scripts/migration/formal.py raven quint refute MODEL NAME
python3 -B scripts/migration/formal.py raven quint refute MODEL safe --step MUTANT
```

For the additional initial relations, append `--init physicalInit` (or
`--init physicalSerialInit` for the handoff ceiling) to the Rust simulation
and exhaustive verify commands. Use separate trace directories and evidence
keys for each initial relation. Inspect native observations separately
from these model verdicts.

Before searches compare the exact witness filenames and 1000 random
products to the expected inventory, requiring regular nonempty files as
in `tests/app_shell/check.py:traces_of`. Preserve all existing sample counts,
seeds, depths, negatives and replays separately. The wrapper's
`ensure_ready` requires `raven veil install --check` to report ready before
executing searches. Require definedness and exhaustive reachability for
safe, and actual violations for refutations (Rust first, 20000 × 60,
seed 42, then automatic Veil if needed). Exit 0 means holds for verify or
violated for refute, 1 opposite, 2 configuration error, 3 no verdict.
Missing engine leaves the gate open.

Keep the wrapper's shared budget, search history, verdict checks and
`result.json` manifests. Two heavy jobs globally, long jobs last, 180 s
per search. A timeout (124) gives no verdict. Never repeat it at unchanged
limits. Leave the single isolated system-kill retry to the wrapper.
No direct project commands or engine overrides. Any exceptional Java
request remains open for separate coordinator review of one named model
after native no verdict, with recorded reason and teardown. Record complete
log path, final exit, engine, states, bounds, seed, witness, commit, Raven
pin, tools, options and transitive inputs. Reuse intact matching passes
only, respecting mandatory fresh runs. In Phase 2 the coordinator runs
the native executable separately in a shared heavy slot with each model's
exact directed and random trace paths, checking file and step totals.
Key replay separately on current consumer, production dependencies, build
options, tools, fixture inputs and trace digests. Require complete logs
and final exits for every process including native fixtures. Keep binaries
and generated traces under `.raven`, minimized failing regressions under
tests. No skips or simulation-only acceptance.

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
Use `mktemp -d "$root/run.XXXXXXXX"` for private scratch, set TMPDIR, TMP
and TEMP there and give each native case a fresh private HOME inside it.
Use synthetic offline fixtures without credentials, providers or a visible
desktop. Borrow rows for one step, check allocations, move owners once,
join before freeing callback storage, close descriptors, reap children and
clean only that run. Coordinator retains package/importer checks, vet,
fatal bad-memory tests, applicable sanitizers, safety and package gates at
`-o:none`, release mode only as configured, and full integration once at
stage 4. No proof, replay or native pass is claimed here.
