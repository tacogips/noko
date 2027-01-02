# What the refused install can witness

## Invariant and decision

Every nonzero pin in a physical observation needs a named object at that
cut in that history, a checked descriptor identity and an independently
observed stamp. Preserve the binding across later reads and moves. A
refusal preserves the preimage and conveys no new authority. A terminal
observation preserves the entire preceding actual image and event with
zero product effects.

**Keep 998 and 999 RED.** This is the separate analysis requested in
[custody depth](deskproof-custody-depth.md#replay-obligation-and-limits).
There is no realizable equality for the two inventories under the existing
contract. The decisive contradiction is a required pin on
`.delivery-control/state` and a required ENOENT for that very name.
Even a machine with ideal provenance cannot meet both. No comparator,
fixture, model, admission or authority change is authorized here. Request
independent review of this conclusion and the first controls below.

### Evidence boundary

The incoming depth review covers the extension of stutter. The
[current source](../../tests/deskproof/custody.qnt) still uses the same
install observation. In `.riela/incoming`, `formal-custody-current-verdict.json`
approves 42ae80e1 for follow-on work only. `deskvfy-custody11.log` and
`deskvfy-custody11physicalInit.log` report safe and definedness at 30,534
and 28,690 states. `deskref-custody11.log` retains the two violations.
`custclass1.log` counts 273 physical histories with 9,968 held rows and
7,765 other physical stutters. These are model observations. In particular
the success implication in safe constrains installed equality only on
primary None. It cannot establish physical existence on refusal.

Keep [998](../../tests/deskproof/regressions/custody/998/README.md) and
[999](../../tests/deskproof/regressions/custody/999/README.md), both
receipts, all bytes, hashes, first-row ranges and prefix reconstructions
unchanged outside discovery. The terminal results recorded in
`.riela/incoming/custody-old1.log` are below. Numbers after all/min are
prefix lengths including init. Rows are zero based.

| Case | Last good, exit 0 | First red and longer attempts, each exit 1 | Row |
| --- | --- | --- | --- |
| 998 all | 1 | 2, 4, 5 | 1 |
| 998 min | 1 | 2, 3, 4 | 1 |
| 999 all | 2 | 3, 4, 5 | 2 |
| 999 min | 1 | 2, 3, 4 | 1 |

All red attempts stop at `last.observed.state.inode expected=21 actual=0`.
999 all validates an absent stamp first. 998 all has an additional
Control observation **after** refusal. Both reductions retain refusal,
StageMember absent and Candidate creation after init. No suffix has a
native verdict. Preserve the original custody regression one directory
up, the short histories, and the regenerated corpus separately. Seeded
indices cease to identify the same histories after the depth amendment.

## Attribution at the first difference

Use R = `tests/deskproof/replay/custody` and L =
`odin/desktopdelivery/local`. In custody.qnt lines 149–170, sourceLayout
is a pure constructor. The foreign branch clears only control. Failure
retains s except for applyTried and the two lease increments. The event
still contains every other layout pin. In R/replay_darwin.odin,
replay_steps clears driver.event before dispatch. compare_event checks
input, index, result, primary, cleanup, codec and bytes before
compare_inventory checks control then state, root, sibling, member count
and members, each inode before tag and digest. observedStamp and
compare_state follow. Agreement on nil control explains the first
difference. Later differences below follow from source, without claiming
those comparisons ran.

| Field | Old foreign prediction | Physical source and refusal boundary |
| --- | --- | --- |
| last.observed.control | nil | The foreign directory exists. Its raw identity survives, its metadata fails acceptance. No accepted control class 20. |
| state | 21 | On committed install the final named record matches the last pending creation and canonical bytes. Here no pending creation and no state name exist. Neither the in-memory root in Outcome.state nor the store seal is this file. |
| root | 1 | Successful Current binds installed Noko.app to the moved candidate. Here both names are missing. Workspace source/Noko.app belongs to staging. |
| sibling | 2 | R/inventory_darwin.odin project_inventory uses actual.members[0] for this stamp and install_v3 retains its inode. There is no installed member here. |
| members | 31 through 38 in order | Successful read_inventory walks the installed bundle and checks against creation identities and record evidence. The eight source nodes have separate identities. No installed parent or member exists here. |
| s.installed | noInventory | Both sides retain no installed inventory. This field cannot discharge the event comparison. |

All old nonnil foreign pins require tag 1, digest zero. Native
`Inventory{}` has zero count and unused pins (0, tag 0, digest 0).
Absent provenance presupposes a live object. An absent name supplies
no metadata stamp. Class numbers are symbolic, never Darwin inode
literals. Even on success the sibling view and member 0 (class 31)
share a backing object in today's projection. Preserve both comparisons
and the alias evidence. Two labels cannot prove distinctness. Require
an independently pinned sibling distinct from the distinguished node,
with an explicit role mapping before crediting any source/destination
relation. In particular candidate install's use of s.sourceSibling
cannot establish identity with a copied member by equal stamps.

There is no second independent inventory in the grant, preview, fixture
creation array, source seal or codec. Preview precedes the foreign
directory. Source evidence covers no state record. A hypothetical planned
layout has no measured pins. Prepopulating a record or app breaks the
preimage. A second successful transaction changes the history. Preserve
the entire prediction and the entire actual observation independently.
Never project a zero Disk_Inventory through project_inventory, which
assigns classes by role, fill missing fields from layout, compare a
subset, or treat nil as a wildcard.

## First separate increment for review

Propose only additive direct controls in R/custody_darwin_test.odin,
inside `custody_native_foreign_control_refuses_before_consumption_or_copy`
or private test helpers there. Keep its existing assertions and direct
driver intact. No production or adapter edits, new route, baseline edits
or acceptance markers. This increment can check the native refusal and
the sensitivity of the comparisons independently of integrated replay.
Respect the predecessor freeze before dependent lane work.

1. Retain the original direct call. Add a fresh physical driver twin
   with init then the real advance for foreignControl, fresh event and
   index/result captured. Use the existing R/installed_darwin.odin
   foreign_control sequence exactly once per fixture. Require stage_tree,
   bound store and seal, clean Install preview (Allow, Preview, Unchanged,
   first Write_Intent, bounded review and unused nonce), then the existing
   foreign preimage and apply. Preserve the pre-apply identity check.
   In L/install_darwin.odin install_locked calls load_install_record
   before observe_install, decide, consume or copy. L/install_records_darwin.odin
   opens control first. Invalid metadata fails open_install_node with
   Identity before the lone-directory listing check. A plain empty
   control could instead produce Recovery_Required as primary.
2. The helper discards the raw Outcome. For assertions beyond its checks
   use a separate fresh public fixture following the same setup with
   stage_tree, bind_and_seal, preview_grant and the existing foreign
   fixture recipe. Capture the actual local.apply return once. Snapshot
   the control descriptor and name, contents, metadata, source tree,
   store and lease counters before and after. Do not feed this fixture's
   values back into the driver. Require unchanged pins and bytes.
   Assert apply primary Identity, cleanup None, decision and publication
   both Recovery_Required, empty remaining, root-only initial state,
   zero transaction, no held lease or callback error. Require one preview
   pair and one apply pair (two total, only one projected), no Status,
   zero consumes, nonce still unused, no inspections and zero product
   control, pending, candidate and member creations. Fixture setup owns
   the foreign directory. Reopen it no-follow under the pinned root,
   check device/inode and foreign evidence, empty listing and ENOENT for
   state and .pending under that descriptor, Current, Candidate and other
   slots under the root. Preserve existing checks. Treat any other lookup
   error as failure. Check close and cleanup. Record separately anything
   requiring a pre/post hook beyond existing checks, including complete
   before/after metadata and attempted-effect counts. A zero final count
   alone cannot prove no transient writes.
3. Check the whole native event against the direct refusal contract
   (installV3, foreignControl, both noRead, output index 3, Identity,
   primary Identity, cleanup and codec None, bytes 0, empty inventory,
   unused observedStamp). Check the whole physical initial projection
   with only applyTried true and leaseAcquires/leaseReleases 1. In
   particular domain/slot None, blank records, missing projected seal,
   nil pins and placement, empty exists, closed, unblocked, zero receipt
   and creations. The fixture's real seal remains independently present.
   Use compare_event and compare_state with current true and separately
   assert the raw outcome checks. This is a native unit positive only.
   Never serialize it as a replacement passing trace.
4. Pair each positive with a single change to a detached comparison
   operand. Keep actual results immutable. Require the exact step,
   field and values. For example change result Identity to Installed,
   primary Identity to None, cleanup None to IO, bytes 0 to 1,
   state pin nil to a valid nonnil pin as one typed substitution
   (first difference state.inode), or leaseReleases 1 to 0. Independently
   change applyTried, creations, installed and each other observed role.
   Exercise member length 0 versus 8. Use a separate real successful
   v3 control with all pins present for single scalar inode mutations
   including 21 to 22, sibling and each ordered member. Check stamps
   and full digest drift separately. Never count a malformed pin or
   early parse failure as a semantic detection. If exact diagnostics
   need external capture, require coordinator transcripts before credit.
5. Reproduce every table entry separately with the receipt procedure
   and archive current-consumer outcomes separately. Use the frozen
   decoded event against the fresh refusal to demand the original
   first difference, with its genuine preimage for each case. No
   invented positive for the old row. A different first failure, missing
   control or unexpected green is a finding. Review the exact diff,
   paired diagnostics, unchanged original assertions and all exits
   independently before expanding scope.

## Why the suffix needs another decision

**Observation and seal.** The model leaves domain None after refusal
and permits observations, stamp validation and stage. Actual fixture
resources survive. R/replay_darwin.odin observe_public creates a disposable
install for Status. It cannot witness 998 row 2 on the retained foreign
control. That control cannot simultaneously carry a foreign name and
satisfy two sole-provenance reads of length 1, digest class 1. Keep
the independent reader-vector control through observe_provenance
distinct from any claim about that descriptor. Require an explicit
reviewed object binding for such a sample. 999 row 1 is a stamp predicate,
not evidence about any file.

Both originals demand sealRead("absent"), index 1, Pinned at row 3
(reductions row 2). StageMember selects a member, StageRoot index 0
selects the root. Fix the actual member and distinct sibling path in
the reviewed fixture before execution. Do not infer either from expected
pins. R/native_darwin.odin bind_and_seal already bound the store and
called stage_seal_metadata on the populated tree **before preview**.
L/stage_metadata_darwin.odin exclusively writes, syncs and checks the
generation file. Failed control admission does not unseal it. Projected
s.seal missing cannot prove physical absence. Preview itself returns
before copy. This does not authorize omitting its existing sealed setup.

A future independent private control should first demonstrate the
preconditions on separate fresh histories. Keep the bound workspace,
generation, bundle digest, store and source fixed. Observe genuine
missing name by ENOENT and load_stage_metadata returning empty without
error, then verify_stage_tree with that evidence. Empty evidence requires
tag 1 on **every** node via stage_metadata_matches, including root and
all eight members. An unbound store can also return empty and cannot
qualify. Contrast a real seal, retained file pin, exact bytes, checksum,
workspace and bundle, loaded creation and complete tree verification.
Require independent paired ACL, name, probe, length and byte reads,
descriptor/name rechecks and full digest comparisons before classification.
Keep missing with presence, stale store, wrong workspace, bundle, sibling,
both presence directions and digest drift as refusals. None establishes
a transition from the sealed refusal to missing. No store switch, fresh
generation, replay restart or hidden reset. Even exact needs measured
source digest class 1 and absent sibling. Require actual seal before
publish_generation, store 2 success versus 3 refusal, with publication
and source rechecks in the same invocation. A prebuilt tree alone cannot
certify publication. R/installed_darwin.odin advance stops explicitly at
sealRead and lacks stagePublish and create dispatch.

**Candidate.** In both reductions row 3 (original row 4) create returns
Created at index 3. 998 requires present/present, 999 noRead/noRead.
Require independent reads on the newly created destination, distinct
from source, and the exact retained descriptor/name, bytes and stamp.
Keep noRead/present refusal with unchanged Stage. Model creations zero
counts installed objects only. It cannot stand in for observing one
actual candidate creation.

In L/install_tree_darwin.odin copy_candidate requires an active matching
transaction and journal, matching bundle and vacant Candidate. Authorized
apply has already consumed and written intent before this copy.
copy_from_stage loads and verifies the source, creates the directory,
calls created_current on the empty object, rechecks the record, changes
mode, syncs, verifies, saves candidate identity and copies members under
copy_current checks, then rechecks source and placement. A callback
alone proves neither successful creation through those checks nor later
writes or sync. Refused apply has returned without that transaction,
journal or consume. There is no suspended copy to resume. A standalone
scratch directory cannot witness this product cut. R/stage_darwin.odin
probe_stage consumes on a disposable root. A second apply is forbidden.

Even on the unused-attempt path (physical_stage_placement_run), require
a reviewed mapping of the earlier create to an actual cut, accounting
for pre-copy lease, consume, journal and effects in their real order.
A parked callback inside apply would already have those effects. It
cannot represent a blank pre-apply history by deferring their reporting.
advance rejects installV3("candidate"). A future continuation must carry
the same class 3 inode through real placement and independent Status,
without restaging or calling install_v3 afresh. Keep separate preview,
apply and Status pairs, one consume, one control, one candidate, eight
members, 20 pending creations and 11 final objects, exact journal,
receipt, record and complete inventory. Retain root-only presence and
all-absent controls. No private access alone repairs a wrong ordering.

### Boundary for a future proposal

After the direct controls, require independent adjudication of the
model preconditions **before** dependent replay work. A future additive
specification would need to distinguish requested layout from measured
accepted inventory, bind the actual initial seal and reader target, and
identify the authority and transaction phase owning candidate creation.
For each proposed edge require a real preimage, operation, postimage
and retained-resource mapping, including the refused and unused-attempt
branches. Show where every old input, observation and negative still
runs. A separately specified unsealed preimage cannot satisfy the old
sealed history. Neither a renamed expectation nor a different domain
closes 998/999. Without independent witnesses leave these obligations
red. No replacement model, altered guards, new authority, production
factoring or schema change here. Any such proposal needs its own scope
and review, invariant first, coordinator simulation and exhaustive
checks before dependent Odin, theorem first for any exact algorithm.

## Transport and terminal observations

Follow [private seams](deskproof-private-seams.md#custody),
[transport](deskproof-transport.md) and [launch admission](deskproof-launch-abi.md#admission-and-calls).
Incoming formal-transport-freeze2.json covers the shared link only.
Keep the checked-out reader responsible for strict whole-input decode,
comparison and independent checkpoint reads. Bind the same owned bytes,
digest, revision, history identity, row count, start and route before
effects. Preserve 16 MiB, exact keys, canonical integers, legal operands
and contiguous indices. Bound custody is lane 4, schema 3, starts 1 or
2. Historical custody remains unbound and dispatches rows lacking
dispatched. Public bound uses fd 9 only, zero optional images, no open.
Keep public direct refusal and composed controls. A history needing
private cuts uses the staged deliverylocal custody_steps_darwin.odin
companion from init for **all** stateful calls, including public ones.
Require the frozen predecessor, authorized entry, pinned sources and
exclusive projection transfer on fd 12, no worker. No route selection
by failure, filename, future expected outputs or host capability.

Keep NDPL/NDPP/NDPF v1. One indexed request and fresh hash-bound reply
per row, one outstanding, 1 MiB frame cap. Init action 1 op zero, real
dispatch action 2 with only approved typed operands. For install send
fixture, never result index 3 or expected pins. Preserve actual before,
event, after, ordered cut occurrences, errors, raw evidence and counts.
Compare all fields in order before advancing. Missing evidence is
unavailable or failure, never observed zero. Abort on the first difference
and retain cleanup errors. Only independent controls can investigate
later cuts while this prefix fails.

For a future reachable hold, both ends must establish custody.qnt
heldCandidate from prior **actual** state and retained event plus witnessed
history. Require physical, tried once by foreign refusal, lease counts
1/1, no intervening apply, StageRoot or StageMember, Candidate with
valid destination 3, blank stored and staged, save None, closed,
unblocked, empty installed and zero install creations. Require successful
same-history seal checks, publication where needed and create Candidate
Created index 3 with matching observedStamp. Keep blocked and complete
arms independent, including legal later dispatch. Repeated real dispatch
still executes. Today's replay_steps admits only blocked or complete.

Each first and repeated hold uses action 3, op zero, no operands.
Keep the owner parked and reobserve source, sibling, candidate, foreign
control, workspace, store, seal, names, placement, record, journal,
receipt, authority and all bytes and pins. Verify absent installed names
separately from the held object. Retain last and s exactly, dispatched
false. No callback, consume, lease, creation, write, sync, move, unlink,
redispatch or implicit continuation. Reject cached replies and any
post-hold dispatch. Pair first and later holds across all eight classes
(two domains × missing or exact published × two valid read pairs) with
single-field tampering of each event, pin, counter and dispatch. Reject
holds before or just after refusal, in Stage, after unsuccessful create
and with unused attempt. Require exact first differences and real
unchanged positives. A fabricated parked state earns no replay credit.

Keep one stable owner, clone retained borrowed data, close root and
workspace before store, release gates and join before freeing. Require
Close at N, request EOF, Closed(N,0,0), drained reply EOF, checked closes,
diagnostics and sole successful reap. Preserve absolute budgets, abort
and containment on uncertainty.

## Gates left open

* Preserve deliverylocal.deskproof_deliverylocal_custody failure in
  deskpriv8.log and the incoming reviews. At step 1 of legacy_run v1,
  v2 and legacy_drift_run, legacy.root.absent needs tag 1 zero digest
  and saw tag 2 nonzero. Require genuine absence everywhere including
  control, state, root, sibling and eight members, no ACL, two empty lists
  and ENOATTR probes. Keep present refusals, same-inode and zero extra
  consume controls. No environmental intervention or substitute evidence.
  Require predecessor freeze, singleton markers 2/33/31/27 and harness
  counts 18/26. Serialize approval and custody integration.
* Preserve all [depth gates](deskproof-custody-depth.md#coordinator-checks-after-review),
  including 25/293 custody directed, both 1,000 × 60 starts seed 12345,
  61 rows each, all lanes 209/2,538 and 12,000/732,000, exhaustive safe
  and definedness, Rust-first noResumeUnlink and noSubstitution
  20,000 × 60 seed 42. Keep prior verdicts, mutants, handoff properties,
  reader and codec controls, 3408/4096/4097 distinctions, MAX_CHANGES 12,
  64 iterations, 256 KiB cap and four Execution theorems. Intermediate
  save, crash, inverse, retirement, unlink and parent sync observations,
  liveness and the sub-10,000 target remain separate obligations.
* Coordinator owns checks. Reuse only intact matching evidence including
  imports, options, tools and Raven pin. Key current replay separately.
  Require complete log paths and terminal exits. Keep two heavy slots,
  180 s per search and existing no-verdict and retry rules. Require scoped
  check/vet, changed and importer tests, fatal bad memory, applicable
  sanitizers, safety, package and mode checks, independent review and
  current integrated replay. Full suite once at final integration and
  release acceptance remain open. This document records source analysis
  only. No build, proof, model run, test or replay was performed.
