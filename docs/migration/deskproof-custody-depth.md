# Custody depth after a refused physical install

## Invariant and decision

A history has one physical install attempt. Refusal spends that attempt
without consuming the grant, installing a record or authorizing another
apply. A separately observed candidate may still be held by its owner.
While held after that refusal, every observation must preserve the exact
candidate, source, foreign control, event, authority, placement and effect
counts. Closing still requires independent cleanup. No hold can certify
a missing earlier observation.

Propose one additional **terminal guard** for the existing non-dispatch
transition in [custody.qnt](../../tests/deskproof/custody.qnt), subject to
independent review. It represents the owner remaining parked with the
uninstalled candidate. It makes the model extendible. It cannot establish
native correspondence. There is already a conflicting inventory prediction
before the dead end. Keep both that conflict and the independent legacy
failure open. This is source analysis only.

## What stopped

The supplied `.riela/incoming/custody-depth.json` identifies source SHA-256
`0c70c94320c3e8476c83f456a2b9c34710f4d046c1ce5dbc13e28eb599c3bd85`
(the checkout model) and Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`.
In that directory `desk-custody6.log` names commit
`ad4553de0b1520cc84d67f1439148d180f29f65b`, reports 25 directed cases
and ranges 61–61 and 5–61. For physicalInit, indices 0–714 have 61 rows,
715–999 end early, 135 StageRoot and 150 StageMember. All 285 summaries
end at create/Created, Candidate, physical, applied (applyTried), closed.
The total is 50,832 of 61,000, short by 10,168. The summary omits some
guards. The two complete examples and the transition relation explain the
failure without assuming all short files have identical inputs.

Both seed 12345 examples have five dispatched rows, indexed from zero.

| Row | 998.itf.json | 999.itf.json |
| --- | --- | --- |
| 0 | physicalInit | physicalInit |
| 1 | installV3("foreignControl") → Identity | validateStamp(absent) → Valid |
| 2 | observe("Control", present, present) → Observed, tag 2 | installV3("foreignControl") → Identity |
| 3 | stage("StageMember", "absent") → sealRead, index 1, Pinned | same |
| 4 | create("Candidate", present, present) → Created, inode 3, digest(1) | create("Candidate", noRead, noRead) → Created, inode 3, absent |

Keep the originals byte for byte. Their SHA-256 values in table order are
`941a690f08d584d5442e2cf6c319d8fac45df05766c35b8976cfd0def6de6b4d` and
`fc14f1ba80fdc83be41bf48298a80a4a6ac8adce67f4f8fc497c531bca417cb8`.

**Shortest derived witness, four rows.** Take 999 without row 1 or 998
without row 2. Each omitted action preserves s and the next operation
overwrites last without consulting it. Foreign control gives nil control,
so install fails, sets applyTried and increments both lease counts to one.
It leaves domain and slot None, stored blank and blocked false. Missing
seal with both source pins absent permits staging and immediate creation
without publication. A valid pair of reads changes Stage to Candidate.
The minimum needs a failed attempt, a successful stage and a successful
create in that order. Only foreignControl can fail from None. Success
would install and no action clears the record. After stage the noncandidate
install fixtures require None. Candidate install requires creation first
and always succeeds on a reachable candidate with an unused attempt.
An exact sealed source requires one extra successful publishStage(2).
Five is the sampled minimum, four the semantic minimum including init.

### Exhaustion of step

In the final state the domain is a stage kind, destination is a valid
nonnil pin, both records blank, save None, placement [nil,nil], exists
empty, opened, blocked, synced and complete false, receipt and pending
zero. The following are failing conjuncts for every branch.

| Alternatives | Why disabled |
| --- | --- |
| validateStamp, observe, stage | domain must be None |
| publishStage, create | slot must be Stage. Create also needs nil destination |
| installV3 | all require !applyTried. Only candidate matches this slot |
| inventory | even the Candidate version 3 arm requires !physical. The other arm requires None |
| legacyStatus, swap | need opened and Installed. Legacy also needs v3 |
| inverseMove, commitRetirement | need opened and Retired |
| all saves, publish, crash | need opened. Publish needs an active save and crash a nonzero version |
| reopen, legacyDrift | need nonzero version. Drift also needs Installed and version below 3 |
| substitute | needs nonzero pending present in exists |
| unlink, parentSync | need opened and nonzero pending. Unlink also needs Retired |
| stutter | neither complete nor blocked |

This is a real deadlock of the old explicit step relation. It says nothing
about a hung Darwin process or an actual inability to clean up. Exhaustive
state safety and defined indexing can hold at a sink. Neither requires a
successor. A bounded random search can return no violation on short paths.
Depth 60 is a ceiling there. [Transport](deskproof-transport.md#inventory-and-dependency-order)
separately requires 60 transitions after init **per file**. It does not
guarantee 60 product mutations, eventual installation, fairness or replay
success.

## Minimal amendment for review

Define a pure predicate on the current state and event. In Quint notation
the proposed change is confined to the model's stutter guard and its new
predicate. Keep step's alternative list and order.

```quint
val heldCandidate = and {
  s.physical, s.applyTried, s.slot == "Candidate",
  s.domain == "StageRoot" or s.domain == "StageMember",
  s.destination.inode == 3, valid(s.destination),
  s.stored == blank, s.staged == blank, s.save == "None",
  not(s.opened), not(s.blocked), s.installed == noInventory,
  s.leaseAcquires == 1, s.leaseReleases == 1, s.creations == 0,
  last.op == "create", last.arg == "Candidate", last.result == "Created",
  last.index == 3, last.observedStamp == s.destination.stamp,
}
action stutter: bool = all {
  s.stored.complete or s.blocked or heldCandidate,
  s' = s, last' = last, dispatched' = false,
}
```

The attempt is exhausted only for this history. Zero creations here counts
the install projection, never an excuse to omit the actual candidate
creation. Preserve the successful create event even on the second hold.
Do not require prior dispatched=true on repetitions. Leave blocked false,
retain the original refusal in history and never restart, clear applyTried,
invent a receipt or repeat an apply with a reused grant. Marking the
refusal itself terminal would change earlier choices. Repeated real apply
would require fresh physical evidence and different lease accounting.

**Coverage argument.** None admits stage even after refusal. Stage with
missing seal admits create, as does published Stage. Unpublished sealed
Stage admits publication. Candidate admits historical inventory(3) or
physical candidate install with an unused attempt. The remaining reachable
Candidate is exactly the case above, since only create enters it and only
the failed apply leaves a tried blank record. Installed and Retired always
have a nonzero record and admit crash when open or reopen when closed,
even on failure. Those exhaust reachable slots. The new successor retains
its own guard. This proves existence of arbitrary finite extensions in
the relation. Actual generated lengths still require measurement.

**Equivalence boundary.** Every old edge and finite prefix remains legal.
At each new edge the old enabled set was empty, so erase the maximal new
hold suffix to recover an old history. No new dispatch can follow it.
The first hold changes dispatched to false, then the entire row apart
from ITF index can repeat. No old safe clause or negative predicate reads
dispatched. All their inputs and all indexing domains are unchanged.
Expect no new init states and eight additional physical valuations of
(s,last,dispatched) with false dispatch, from two stage kinds × missing
or published exact seal × two successful create pairs. Check this prediction
against actual engine counting and inspect every difference. This changes
deadlock and infinite behavior deliberately. It gives no equivalence of
liveness, generator choice schedules or file numbers. Do not promise the
same seeded prefixes after regeneration.

## Replay obligation and limits

Review the model alone first. After coordinator verification, separately
review the corresponding terminal check and paired tests in
`tests/deskproof/replay/custody/{replay_darwin,custody_darwin_test}.odin`
and the custody companion under the existing
[private seams](deskproof-private-seams.md#custody) ownership. No change
to production, generator, transport protocol, wire schema, tool pins,
proofs or inventory rules. No exact algorithm change.

Today replay_steps permits false dispatch only after blocked or complete
and checks the lease. Historical rows without dispatched remain real
dispatches. For the added case require current physical mode and the
guard from **actual preceding** state and retained event on both sides.
Require witnessed foreign refusal, no intervening apply, successful
same-history source checks and candidate creation. Preserve the existing
blocked/complete arms independently. For each model-generated hold use
transport action 3, op zero, no operands, indexed request and fresh reply.
The live owner stays parked. Independently check retained descriptor/name
pins, stamps, bytes, seal, store, candidate and foreign control, absent
installed names, placement, journal, lease balance and unchanged callback,
consume, creation, write, sync, move and removal counters. Compare every
last and s field and dispatch mode. No product dispatch, no cached reply,
no extension by copying rows. Keep the same workspace and store through
close, join before freeing, check cleanup, EOF and exits. A missing
observable or inability to park safely blocks that row.

**Earlier conflict.** In both supplied files the refusal's last.observed
is layout(absent) with only control replaced by nil. It includes state 21,
root 1, sibling 2 and members 31–38. The separate s.installed is empty.
In `installed_darwin.odin`, foreign_control checks Identity,
Recovery_Required decision and publication, no consume or product
creations, one apply lease pair, preserved foreign control and absent
state, current app and candidate. It leaves the event inventory empty.
`custody_native_foreign_control_refuses_before_consumption_or_copy`
explicitly expects Inventory{}. With those outcomes compare_event /
compare_inventory predicts first inventory difference
`last.observed.state.inode` (21 versus 0) at 998 row 1 and 999 row 2,
assuming earlier checks succeed. This is a source prediction, not a run.
One observation cannot simultaneously be those two inventories. Preserve
both expectations pending separate review of what object each pin can
actually witness. Never fill an empty observation from layout or conflate
source and installed objects.

Also advance explicitly refuses sealRead at its boundary, lacks standalone
publication/create cuts and rejects candidate install. The foreign fixture
itself stages and seals for preview. A subsequent missing seal needs an
independently demonstrated same-history preimage. Disposable probe_stage,
a second install or a creation callback cannot establish it, later sync
or the missing save/unlink cuts. Thus the depth amendment alone cannot
deliver a passing native corpus.

**Independent hardware blocker.** Incoming `deskpriv8.log` and
`custody-native.log` report failed deliverylocal.deskproof_deliverylocal_custody.
At step 1 of legacy_run/v1, legacy_run/v2 and legacy_drift_run,
legacy.root.absent expected tag 1 with zero digest and observed tag 2
with nonzero digest. All three remain unconditional. Require real stable
absence on control, state, root, sibling and all eight members, no ACL,
two empty name lists and ENOATTR probes with pin rechecks. Preserve actual
presence refusals, full digests, same-inode controls and zero extra consume.
Keep genuine physical layouts, including root-only presence where required.
Leave the fixture gate open. Keep marker sets 2/33/31/27 for appservice,
Instances, desktopjobs and deliverylocal, singleton completion and original
18/26 harness counts. No partial credit.

## Coordinator checks after review

1. Freeze original inputs, complete traces, receipts, logs and first
   differences before changes. Retrieve missing originals independently.
   The summary and two ITFs cannot replace the other 998 files. Preserve
   all old replays including short prefixes separately. Keep the four-row
   reductions, original five-row cases, their last good preimages and
   extensions as separate controls outside the frozen named inventory.
2. Use the [individual commands](deskproof.md#phase-1--physical-observations-and-historical-regressions)
   below with M=tests/deskproof/custody.qnt and separate fresh coordinator
   output directories under .raven. Each line is an argument tail to
   `python3 -B scripts/migration/formal.py`. Require ready Veil via
   `raven veil install --check` before searches.

```sh
raven quint check "$M"
quint run "$M" --backend rust --invariant safe --max-samples 1000 --max-steps 60 --seed 12345 --n-traces 1000 --out-itf "$abstract/{seq}.itf.json"
quint run "$M" --backend rust --invariant safe --max-samples 1000 --max-steps 60 --seed 12345 --n-traces 1000 --out-itf "$physical/{seq}.itf.json" --init physicalInit
quint test "$M" --backend rust --match '_run$' --seed 12345 --out-itf "$directed/{test}.itf.json"
raven quint verify "$M" --invariant safe
raven quint verify "$M" --invariant safe --init physicalInit
raven quint refute "$M" noResumeUnlink
raven quint refute "$M" noSubstitution
```

3. Before exhaustive searches require regular nonempty ITFs, exact names,
   indices and contiguous rows. Preserve 16 original plus 9 physical runs
   in declaration order, lengths
   `18 96 9 9 9 9 9 6 7 8 9 5 6 9 10 12 12 3 6 6 4 3 6 17 5`
   (25/293). Require 0–999 each with 61 rows from each start, 122,000
   random custody rows. Across all lanes retain 209/2,538 named and
   12,000/732,000 random over 12 starts. No resampling, truncation,
   padding, offsets or substitution of controls. Compare common prefixes,
   dispatched operations and all fields, account for every changed path
   and retain every finding.
4. Require exhaustive safe and definedness at both starts including nth
   in allAbsent, inverseMove, commitRetirement, step, swap and safe.
   Incoming `deskvfy-custody6.log` and `deskvfy-custody6physicalInit.log`
   report 30,534 and 28,682 states respectively. Keep the sub-10,000
   target open without cutting the search. Refute from original init,
   Rust first 20,000 × 60 seed 42 then automatic Veil if needed. Inspect
   actual resumed non-Identity unlink and substituted Identity unlink
   with deletion prevented. Preserve all directed variants, old negatives,
   handoff mutants and properties, codec vectors, four Execution theorems,
   MAX_CHANGES 12, 64 iterations and 256 KiB public cap.
5. Before native acceptance require the private predecessor gates and
   current integrated consumer replay. Test first and repeated holds in
   all eight classes. Reject premature holds before refusal, after refusal
   alone, during Stage, after failed create or with unused attempt. Mutate
   each retained observation singly at first and later holds, including
   dispatch, pin, event, lease and effect counts. Require paired unchanged
   positives and first exact mismatch. Preserve real repeated reopen,
   blocked stutter and later redispatch, both wire eras, 16 MiB trace
   limit and 3408/4096/4097 record distinctions. Keep scoped Odin check
   and vet, changed package and importer tests, fatal bad memory, applicable
   sanitizers and safety. Full suite once at final integration only.

Key formal evidence by model and transitive inputs, options, tool versions
and Raven commit. Key replay separately by traces, fixtures, current
consumer and production build inputs. Record revision, engine, seeds,
bounds, counts, complete log path and terminal exit per process. Supplied
reports lack complete exit receipts here and confer no pass. Reuse intact
matching passes only. Keep two heavy slots globally, long jobs last,
180 seconds per search, no identical timeout retry, one isolated retry
after system kill. Missing engine or timeout gives no verdict. Java only
for a documented single-model native no verdict with immediate teardown.
Any changed verdict or unexplained behavior remains a finding. No formal,
native or integration checks were run for this design.
