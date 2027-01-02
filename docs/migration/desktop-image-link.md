# Desktop image link L

**Invariant.** Every retained occurrence has one origin and one position in
the same exclusive history. Each forward start spends its own fresh right
once. Authorized P changes form exactly the delivered post prefix, even
when physical work leads it. A successful engine boundary consumes exactly
its requested evidence. A stopped lineage keeps all its effects, exclusions
and uncertainty and can acquire no further forward right. At most one
private disclosure follows the exact confirmed decision.

Design only against Noko 9787e432ebde32884c804afcf32063d515a3e01c,
[E](../../specs/desktopimage.qnt), [W](../../specs/desktopimagework.qnt)
(evidence pin 0031f15b169ada2d912124c310607a71f65e4475) and the supplied
desktopimageapproval.qnt at 70305988e3c4d45fa1c2d9d22dbab5410f2100b8
(Q, post-run review pending). The incoming copy is for inspection only.
The construction below gives a nonempty **model** product and a partial
field correspondence. Native L remains open. No authority, formal result,
replay, implementation permission or change to an acceptance gate follows.

## The relation to check

Use an ordered list of occurrences. Its addresses are independent of the
values being tested. Freeze the following typed columns before dispatch.
Here n means [imagenative](../../odin/desktopimage/native/engine_types.odin),
di desktopimage, dd desktopdelivery and local deliverylocal. Product and
union notation describes test data, including future observations. A name
from a private package specifies a layout, never permission to export it.

```text
Address = (plan: dd.Digest, journey, ordinal: u64)
Projection = (address: Address, component: E|Wp|Wv|Wh|Q, corpus: Directed|Seeded|Control,
              trace: string, row: u64, layer: Layer, within_row: u64)
Layer = Fixture|Codec|Child|Engine|Filesystem|Launcher|Owner|Recipient
Origin = (operation: n.Engine_Operation, attempt, generation, channel, child: dd.ID,
          grant: n.Engine_Grant, actor: Role, requested: di.Effect, action: u8,
          subject: Subject, purpose: Purpose, occurrence: u64)
Offer = (actual: di.Effect, opcode: n.Approval_Opcode, sequence: u32,
         subaction: Subaction, cut: Cut, sender: Peer, raw: []u8)
Side(T) = Missing | Inapplicable | Absent | Present(T)
Evidence(T) = (address: Address, layer: Layer, event_index: u64,
               source_address: Side(Address), value: Side(T))
Comparison(T) = (original, presented, independent, before, after: Evidence(T))
```

Role distinguishes proposer, operator, launcher, child, reviewer, owner,
recipient and unrelated peer with their actual facility identities.
Subject is the tagged original root/slot and pin, tool operand, ledger
slot, stream endpoint or decision below. Use the nine purposes and 16
subactions of [Q inputs](desktop-image-approval-protocol.md#q-state-and-input-partitions),
plus a separately typed enclosing instruction and cut (including entry,
return, initiation, physical result, observation and interruption). Keep
raw invalid values before converting enums. Use Side for every optional
column including Origin members before binding. Absent means witnessed
absence, inapplicable needs a named schema arm, missing blocks that claim.
Preserve present zero, empty slices and inactive tails. A planned fault
belongs to the fixture. Record its actual application independently.

Number physical events in capture order, with one-based occurrence per
origin without occurrence, and nested entry/return intervals. Project to
zero-based trace rows, including init, with ordered one-based within-row
positions. An address shared across projections denotes one event, counted
once. Distinct events with identical bytes get different addresses. Match
by position first, then compare all applicable columns including origin
against the independently frozen plan, both peers and retained originals.
Do not key a lookup by a suspect nonce or sort away inversions. Require
exact cardinality, contiguous order in each projection, matched intervals,
no unused evidence and explicit coverage of private steps. A component
held fixed has no invented trace row. An unobserved comparison stays open
even if its final value can be inferred.

## Independent field inventory

Use the following expansion rule throughout. Each named record contributes
**every** declared field recursively in declaration order, arrays by index
including unused slots, unions by tag and active arm, slices by length and
ordered contents. Compare scalar values and raw encoding separately. Do
not compare struct padding. Resolve borrowing pointers to immutable values
and separately record identity where continuity matters. For each table
entry instantiate Comparison at each read, copy and write, on failures
too. Retain the source event of each copy. The destination must have its
own reader. No expected trace field or function of a tested output supplies
an independent operand.

| Typed operands and independent source | Destination and required check |
|---|---|
| Approved export, build and inspected stage, original pins and exact owner bytes of n.Approval_Request R and n.Approval_Policy, installed policy digest, independent command argv and actual held/named roots | Issue, Bind, childAsk/Answer, Open, command authority, n.Approval_Projection and n.Engine_Input. Compare namespace, producer/run/attempt, overall deadline, five paths and IDs, build/bundle pins, dd.Bundle including eight members, icon, snapshots, revisions, floor, target, dependencies, every role argument count/word, policy hash, signing text, asset, network. Check Policy leaf, signer/team, identifiers, entitlements, layout, references, developer root, keychain and ID, selector/profile, six tool pins and timeouts. Check exact R and Policy hashes independently. |
| Authenticated Registration and Live/Peer from [host layout](desktop-image-evidence-binding.md#authenticated-host-value-layout), launch observation on each side and prior confirmed entries | Compare profile, epoch, lease, host, launcher, interpreter, entry, imports, approved code, principal, spawn generation and ID, endpoints, roots, channel, child, full argv including argv[0] (8/6/6), digest over following NUL-ended words, issue_parent. Bind one recipient. Compare Answer2.now, parent and Shared to each original, then Open.channel/child/argv/grant/request_bytes/policy_bytes and exact prior arm. Live, Peer, lookup correlation and barriers cannot come from bytes. |
| Owner-issued n.Engine_Grant G versus actual n.Engine_Boundary.grant, every Call body carrying G, Reply.grant, nested issuance and origin | Compare operation, Release namespace, caller, run, nonce, attempt, review, request, policy, manifest, workspace, metadata_owner, parent, destination.parent/leaf, network and deadline. P matches producer, workspace, store and R network with low five bits set, zero manifest. V/H zero workspace/store, retained manifest, only bits 5/6 allowed. H alone has review and destination under P. Enforce canonical zeros, independent principal, fresh nonce and operation generation, no bit 7. Recheck demanded bits per action. |
| Original local.Release_Baseline from independent locked witness, actual local.Release_Source_Expected and both read_source results, independent [source reader](../../tests/desktop_image/check.py) | Produce Answer, admission, 2–5, 7 and 8. Preserve four roots, two pins, original 558 metadata bytes, nine decoded creation rows, 17 ordered Stat/Stamp nodes, bytes, modes and custody. Compare all stage copies and pass the second source pointer to copy. Verify/Handoff Answer carries original registrations and retained evidence instead. No regeneration of baseline from first child read. |
| Actual FD 5 bytes both ways, offset, counts, EOF/error, authenticated endpoints, pending request and independent response | Codec and child/launcher session. Big-endian u32 length 1..1048576. NOKOIMA2 Open 1, Calls 2..8, Replies 130..137. Compare magic, direction, tag, channel, child, nonce, sequence, effect and entire selected body. R2 Produced, R3 Verified, R4 Approval, B5 G, R6 empty, B7 dispatch, B8 accepted, B9 Result. Reply echoes plus n.Engine_Outcome(status,primary,cleanup), now and G. Validate inactive fields, exact consumption and re-encoding. Wrong direction/profile never retries. |
| Independently held n.Engine_File(id,size,digest), n.Named_Pin, actual n.Engine_Tool_Request, n.Tool_Preflight, n.Tool_Invocation before/after including argv and tails, n.Tool_Execution, n.Tool_Observation, wait/stream and independent measurement | Engine, adapter and owner. Check boundary, scope, intent, attempt, request, paths, signature, mount, attachment, invocation uniqueness (96 slots per run), started/finished, reaping, overflow and cleanup. At 18/27 compare n.Engine_Submission_Dispatch(invocation,kind,input length/digest) to held archive/signed image and owner's dispatch. Compare raw parsed hint independently of both interpretations, n.Approval_Accepted(dispatch,submission_id), n.Submission_Receipt and retained records. Require distinct accepted IDs. Only unchanged, bound, cleanup-clean Not_Started excludes start on that report. |
| Original issue_parent, actual held and independent no-follow named P stats and listings on both sides, mutation result and creation capture | W and n.Approval_Parent_Chain(initial,count:u8,deltas:[4]Approval_Delta,final). Each delta is effect, action, subject n.Held_Metadata_Pin, before/after n.Held_File_Stamp. Require adjacency, exact listing change, unchanged siblings, widened link change +1/−1/0 for create/remove/rename, only allowed size/mtime/ctime differences, zero tail. Verify service and post-wait pairs independently through Retain. Next issue_parent equals preceding retained final. |
| Original creator, held and named independent reads and [offline records](../../tests/desktop_image/offline_final_records.py) | n.Approval_Snapshot(origin:n.Engine_Boundary,evidence:n.Held_Set_Evidence). Check material(at,run,attempt,request,uid,version_len/version,destination_len/destination,parent,expected), parent_stat, root/casks Stat and Creation, image/checksum/manifest/cask local_pin and Creation. Compare n.Engine_Set(parent,root,casks_dir,four Engine_File values) and n.Engine_Records checksum/manifest/cask bytes separately. Require exact membership, both passes, distinct identities and zero absent cask rows. |
| Creation at exclusive empty creation, physical revisions and sealed original metadata | Compare Binding(run,attempt,request,root,parent,slot,kind), Creation(binding,id,generation,born,stamp), Stat(id,mode,uid,gid,size,links,modified,changed,born,flags,generation), FilePin(parent,id,content,ticket,leaf,ticket_name,stat,provenance,binding,ticket_mode). Keep signed seconds, nanoseconds, generation zero, no atime, full fixed tails and Stamp(tag,digest). Candidate tool image alone has zero Creation and proven absence. Enforce [creation rules](desktop-image-creation-evidence.md) including both metadata populations. |
| Actual n.Engine_Result versus execution ledger, frozen originals and independent submission slots | Compare row, outcome, tool, both notary_ids, submissions and submission_dispatches, produced, verified, moved, receipt. Compare n.Approval_Result outcome, tool, phase, publication, completion, both slots(dispatch,diagnostic_id,accepted), produced/verified/moved to actuals through approval_result_from_engine. Preserve first primary and cleanup separately. Incomplete has zero issuance, no positive evidence. No child Receipt. |
| Actual NOKOIMT2 bytes and independent n.Approval_Terminal2_Expected inputs (current, producer and verifier grants, issue_parent, produced, verified, two submissions as applicable) | One B9, inner u32 length 105..3020, exact NOKOIMA1 opcode 9 payload, no second service. Compare call and evidence before provisional atomic storage. Incomplete, Production, Verification, Transfer maxima 379/13961/2886/21687. Check approval_terminal2_matches against retained inputs separately from parsing. Keep ordinary v1 and cross-profile negatives. |
| Authenticated reviewer record versus fresh Verify issuance and operator destination | At 47, H Answer/Open, R4 and every H use compare n.Engine_Approval.binding including request, manifest, attempt, asset, final measurement and destination, reviewer distinct from producer, decision and verification nonce. Compare retained n.Approval_Produced.record(grant,set,submissions,receipts) and four stamps, n.Approval_Verified.record(grant,produced,set) and produced_stamps, n.Approval_Moved.record(grant,verified,approval,set) and both stamp sets. |
| Independent stream drains, actual child and n.Engine_Child_Exit(child,handoff_nonce,clean_exit,reaped,descendants_gone), fresh destination reads, cleanup and owner decisions | Launcher validates retained Moved and original H input, compares wait, records, raw output and both EOFs, reservation and returned n.Engine_Receipt(moved,child), n.Approval_Receipt including four original and six moved stamps, private bytes actually exposed and recipient result. Preserve missing, partial, withheld and lost separately. |

Snapshot provenance is fixed. Candidate root comes from 8, sidecars 37/38.
Production carries Parents (2054 bytes), Candidate at 39 and three
n.Approval_Revision(effect,invocation,pin) at 24/25/28. Require distinct
digests, all ten pairwise invocation inequalities including both dispatches,
revision 1 (zero-based) content equal DMG dispatch and revision 2 full pin
equal final image. Verification carries Parents (1435), reuses Candidate at
41/46 with current P. H reads it at 49 before making distinct Copy and
three files, adds both cask nodes at 55. Transfer carries Parents (2673),
Sealed 56 and Durable 59. Sealed.parent_stat equals Move.before. Freeze
post-move P and root at 233, only root ctime may differ at rename, no
descendant change. Require exact reopen through 61. Stamp order is root,
image, checksum, manifest, Casks, cask. No refresh of old evidence.

Apply [the residual table](desktop-image-evidence-binding.md#proposed-residual-partition-for-link-l)
literally on each side and each nested use. Bits 0..5 framing, 6..19
admission and 20..31 evidence overlap at nested consumers. Keep **all**
differences per bit and the 20 separate payload columns launcher, argv,
principal, roots, policy, request, stage, stamps, set, invocation, kind,
destination, reviewer, decision, verification, manifest, asset, child,
grant issuer, issuance. E.g. changing just generation on the image sets
23 even if v1 agrees, changing digest and length also tests 26 and 27.
Compare against old storage even when both new copies agree.

## Row destinations and multiplicities

Use [E replay](../../tests/desktop_image/replay/README.md) for di.Row.
Compare op, input(attempt,effect,outcome,observed,binding,explicitKeychain),
reply, requested and s.phase/attempt against actual machine events.
Progress(count,last,stoppedAt,cut,custody,consumed) needs the engine
frontier and lease history. Content(app,frozen,zip,image,measured,
checksumRevision,caskRevision,manifestAttempt,manifestRevision) needs
the above reads. Both tickets(id,submitted,validated), mounted(status,
observed,detaches), publication(destination,moves,approvedAttempt,
approvedDestination,receiptAttempt), cleanup, reconciliation(submission,
id,drift), origStage and origInstall require the corresponding actual
tool, mount, review, namespace, cleanup and untouched root observations.
Public machine replay observes the finite projection. Engine_Result.row
exposes only a returned row, sometimes empty. Keep hidden intermediate
rows missing.

For [W replay](../../tests/desktop_image/work-replay.md) use work_replay/row.odin
Row unchanged. Read audit/state(operation,prefix,phase,stopped) from
registration, authorized append history, actual flight and fencing before
and after. Obtain input.op/sample from the actual offer and operands,
output.reply/change from disposition and recorded instructions even when
images agree. Apply its full sample table, including foreign, bad bind,
poll supersession, cross, mutate, repeated use, inspect and stopped probes.

Q has just audit and cursor (pc,lane,number,carry,scope), and edge
(offer,sample,disposition,output,effect,next). Use checked u32 for each.
Keep separately [the full logical row](desktop-image-approval-protocol.md#q-state-and-input-partitions)
as follows, twice for images.

* Actual dispatch and both endpoints supply op, slot, port, purpose,
  subaction, sender, both Frames and Facts, fill and successor. Frame
  retains direction/opcode/attempt, peer, child, channel, nonce, G, body,
  sequence/effect relations, status/errors and payload. Fact retains
  Time, cause, live mask, network byte, actual physical image, execution,
  ID, held/returned measurements, primary/cleanup, all 16 evidence bits,
  defects, five final reasons, delivery and actual owner image. Compare
  execution binding/cleanup, reap, overflow, parse, acceptance, owner
  record, exit, child, nonce, descendants, stdout, stderr, both EOFs
  and Received independently. Preserve raw evidence outside the masks.
* Owner reads winner, four contenders with free reads, all 22 base and
  23 final cells (stage, optional Frame/Fact, writes, confirmations),
  including untouched cells. Address by transaction family and P/V/H,
  submission kind or singleton. Child, launcher and owner independently
  read session(port,phase,live,validation,Open count,confirmation,sequence,
  clock,binding,right,operation), pending(slot,phase,request,response,Fact)
  and token(purpose,Frame,port,spent). Compare work flight, subaction,
  physical and observed images, Fact, both slots(intent,execution,hint,
  interpretation,dispatchAck,renewed,acceptedAck,measurement), mount,
  retry bar and sync against actual execution and physical witnesses.
* Launcher and recipient read finish(closure,wait,inspection,result,
  cleanup,right,exposure). All affected actors retain stop(port,phase,
  cause,Fact,uncertainty,epoch loss,containment) and first frontier.
  Independent event counts cover two submissions, move, sync, reopen,
  reservation, decision, disclosure, token uses and boundary completions.
  Compare exact counts before saturation. For each delta compare addressed
  slot, writes, deliveries, starts, exposures and observation Fact. Require
  actual disposition, emitted bytes and next demand(op,port,purpose).
* Derive entering and leaving pc/lane from those recorded instructions
  and return sites, number from the outstanding/next sequence, scope from
  deadline tie and optional network fullness. Carry is 5 times suspended
  plus correlation 0..4 (absent, exact, number, bytes, both). Preserve
  proposal counts and retired rank, omissions, ID equality, outer physical
  and inner physical marks per Q carryPair, sendFrom and savePhysical.
  Offer is the actual offered operation even when premature. Keep site
  codes 101..175, primitive and high outcome separately (sample =
  primitive + 256 times outcome). Compare next = pc + 318 times lane
  to the independently requested instruction. Check both copy instructions
  including selectors 0..7 (empty, old cell, pending, token, work, finish,
  presented, reference), every secondary copy and untouched field.
  Disposition 8 requires the actual pointwise arm, including cell stage,
  writes and confirmations. For offers 256..347 bind slot 1..23 and
  propose/commit/confirm/interrupt by quotient and remainder of offer−256
  by four. Check symbolic effect 4096 + 8 times (256 times offer plus
  primitive) + 6 where symbolic applies. Keep late, containment and
  restart residuals. A scalar alone cannot tell whether a slot was free.

### Ordered engine word

For clean direct callbacks the following is a compact literal inventory
from engine_{produce,verify,handoff,observe,tools,records,state}.odin.
Each symbol consumes an entry and its return, retaining **all** arguments
and returns of the corresponding Engine_Effects or Engine_Launcher field.
Prefix and suffix each child effect with C (current), except grants have
only suffix C. Include every nested C. Before V add validate_produced,
before H validate_produced, validate_verified, validate_approval in order.
No C for reconstructed prefixes. The symbol M is C measure, A is C
walk_app, S is C signature, F is C read_set. Tool T expands to

```text
C [M image for DMG except Create_Image] [M archive for App Submit]
C preflight C execute C [M image for DMG] [M archive for Zip or App Submit]
```

Use Storage, CLI, Main, App for ordered groups of four. Mounted group
U = A (T verify S) ×4, T validate, T assess, A, all mounted. Image
group D = T validate, T verify, S, T assess, T verify-image, all DMG.

| E | Body in order |
|---|---|
| 1,40,48 | consume |
| 2..8 | read_source / empty / empty / empty / keychain / read_source / copy_source C walk_stage_copy |
| 9..12,13..16 | T sign each, then A T verify S A each |
| 17..20 | A T zip A / A T submit A / A T staple / A T validate A |
| 21..24 | (T verify S) ×4 A / T assess A / A / A T create-image A |
| 25..32 | T sign / T verify S / T submit / T staple / T validate / T verify S / T assess / T verify-image |
| 33..35,43..45,51..53 | T attach / U / T detach |
| 36..39 | M image / write_record checksum / write_record manifest / close_candidate F Candidate |
| 41,42,46 | F Candidate / D / F Candidate |
| 47 | independent review, zero engine callbacks |
| 49,50,54 | F Candidate C copy_candidate F Copy / D / F Copy |
| 55..59 | write_record cask F Copy_With_Cask / seal F Sealed / move_exclusive / sync_parent / F Durable |
| 60..62 | validate_moved once before loop, then C waited C / C reinspect C / C reserve_receipt C |

Cross-check P/V/H totals. T = 34/12/12, M = 25/12/12, A = 22/2/2,
S = 14/5/5, F = 1/2/6. Thus C = (77/13/23) + 4T + M + A + S + F
+ (1/0/1) = 276/82/97, plus six launcher currents. This excludes
everything inside callbacks. At 3..5 reuse the locked evidence at 2,
never charge three fictitious source reads. Expand each callback's
internal plan separately by original fixture sizes, outcomes and retries.

## Constructive intersection

For a concrete prefix require exact agreement on shared event columns
and ordinary membership of the projected edges, independently of any
safety verdict. Here is a witness at the level of the three alphabets.
Use fresh starts, no fills or polls. Number Q by **entering pc**, never
by row index. Use due/clean unless specified. R means send/service/deliver,
B inserts commit and owner confirmation before delivery. Owner-only
transactions are propose/commit/confirm.

| E request | Q base word and closing edge | Work insertion |
|---|---|---|
| 1,40,48 | setup 1..9,131..139,191..199 respectively (Issue, Bind, ask, answer, Open), validations none/140..142/200..208, B5 at 10/143/209, use 15/148/214, R6 post and advance 19/152/218 | bind independent P on admission |
| 2..17 | 20..28 ×16 | (8,1),(9,2) at pc 24 |
| 18,27 | 29..57 and 67..95 | separate submissions |
| 19..26 | 58..66 ×8 | none |
| 28..38 | 96..104 ×11 | (35,3) at 100 |
| 39,46 | 105..114,162..171 | freeze at 110,167 |
| 41..45 | 153..161 ×5 | (42,2),(45,3) at 157 |
| 47 | Review 188..190, join confirmation | no Call |
| 49..56 | 219..227 ×8 | (49,4),(50,2),(53,3) at 223 |
| 57,58,59 | 228..237,238..247,248..257 | (57,5) once, freeze at 253 |
| 60,61,62 | validateMoved 274, 275..283,284..292,293..304 | use Durable again at inspection |

1. Begin E after selection before its first invocation. Choose attempt A
   or B, live route 3 at every clean request (matchingInput), except
   route 0 choice 11 at 18 for App ID B. DMG then uses the other ID.
   This constructs both release_a_run and release_b_run prefixes and
   the crossed ID orders. Pick AX, AY, BX or BY as the first fresh
   registration, preserving the independent name assignment. To contend,
   insert contenderOffer at 2 and competingIssueCommit refusal at 3 as
   in iap_journey_approval_ax_full_0896_run, select other fresh ranks
   via issueSamples when multiple proposals exist. Keep original peer
   and attempt coordinates, losers, retired proposals and both orders.
   Select strictFull at each clean Issue commit for full optional scope
   where needed. At 42 use reversedSubmission for the opposite ID order,
   at 80 otherSubmission for a distinct second ID. These are alternative
   paths, never edits to the retained due/clean journey.
2. Ordinary intervals use R6 pre, start, observe, R6 post, advance.
   Use stayOffer **instead of** last advance on each interior repetition,
   due on the last. Physical blocks insert physical before observation.
   For submit beginning u, pre at u, intent u+3, B7 u+4, renewed R6
   u+9, spawn u+12, observation u+13, adapter interpretation u+14,
   B8 u+15, engine interpretation u+20, R6 u+21, measurement u+24,
   R6 post u+25, advance u+28. Neither ack spends a spawn permit.
   Keep ID identity through 80..84, held input independently through
   46/84. Grant use waits for B5 delivery, E consumed waits for advance.
3. At the listed ordinary return pcs the outer start has occurred and
   observation is still due. Q repeatable and idleExchange hold. Offer
   (internalOffer,physicalNew) = (13,16) **as the physical-word selector**,
   then due/clean at lanes 14,15,16, due/physicalNew at 17, due/clean
   at 18,19,20,21. Send enters 14 directly. With empty outer carry the
   first carry is 481, service leaves 480, start selects 17, actual new
   gives 205, observation restores zero. Two answered Calls, same pc,
   no outer advance. The selector does not observe the result. Choose
   old or loss separately at 17. Bind W keys 0/1/2 for P/V/H. At
   deliveries 15 and 21, start 16, physical 17, observation 18 and
   local sync between 18 and 19 the time-ordered W keys are
   6,12,16,21,26,29. Phases 1,2,4,6,7,0, reply 1, changes
   2,4,6,8,9,10. Only post increments. Place candidate before SOURCE,
   work before first tool preparation, removal after detach and drain,
   copy after Candidate read and current before Copy read.
4. At Move use exactly 230,231,232,233,236 for the same W word without
   key 26, observation goes to 7. Check independent sync start 241,
   physical 242 and observation 243 and fresh reopen 251..253. Use
   physicalNew on all five successful base physical edges. At full
   prefix freeze key 35 once then use 38 at every dependent consumption.
   At each actual cross check key 32 for the exact clear interval.
   These are additional ordinary W rows when required. The clean
   0001/0354/0598 witnesses alone contain only init, bind, the words,
   freeze and one use (22/16/27 rows). Preserve all three originals.
5. After 39/46/59 insert 115..130/172..187/258..273 respectively.
   B9 then half-close, EOF out, EOF in, output, wait, reap, descendants,
   cleanup, Retain. Only confirmed Retain hands the actual value forward.
   Wait/Inspect have launcher pre, start, observation, post, advance.
   Reserve after pre and start 296 requires 297..299 then observation
   300 and final current through 303. E Received joins 304. Require
   cleanup 305, Decision 306..308, arm 309, disclosure 310 and recipient
   311 separately. Earlier wait evidence and later waited callback
   remain distinct.

Membership follows by choosing draw zero in Q and W and the listed keys
in applicable. The extra sends use extraCalls, intervening letters
outcomeSamples, stays plusInitial, W physical new is enabled at phase 2.
Fresh proposals permit the selected Issue commits. No omission, exhausted
number or stale hold occurs on this path. The plain Q skeleton costs
310/311 edges through exposure/recipient, plus 43 × 9 gives 697/698,
plus eight × nine gives 769/770 (771 rows with init). Sync is W-local
in this construction. Child Calls P/V/H are 87/16/28 before the eight
words (83 P base plus two renewals and two pre-measure currents),
93/20/34 afterwards. Count every contender, probe, additional current,
internal action and partial block separately. This is an abstract
schedule, **not** the callback word above. No existing short or full
trace gains insertions. Require separate original joined witnesses.

There is a size obstruction even before bounded IO. The 455 direct
child currents alone require 1365 send/service/delivery cuts if each
is realized explicitly. Including just validations, burns, 7/8 and
Terminal gives at least 282/85/102 child Calls respectively. A single
1024-step simulation without compression cannot witness that journey.
A fill to the sequence tail cannot stand for a few omitted callbacks.
Keep the seeded bound, require separately reviewed directed evidence
of the longer exact word and its membership, and never splice independent
initializations or count one current twice.

### Preservation and partial inverse

Induct over cuts. Empty histories give the three initial images, with W
reinitialized only for each new operation and prior evidence retained.
Private steps project to the same other prefixes. At a shared step each
projection must be enabled on its actual entering image. Compare demanded
ID to presented ID, token mint, pending, frame and echo separately against
their own origins and each other, then classify none/equal/previous/older/
next/later/invalid. A successful E complete increases last by one. The
five intervals above partition the repeated IDs and force the stay count.
A stay changes the origin even at the same port. Replacing a pre destroys
its predecessor, spending never renews it. A poll replacing W pre clears
phase 1 (key 11), otherwise key 10 preserves flight. Reacquire pre or
renewedSpawn after a superseding poll, and post after a poll at fresh
post. Preserve exact return lane, suspended work and prior spends.

At Issue bind independent originals once. Bind selects the sole recipient.
Answer copies exactly that entry. At service OR buffered number and other
differences separately with fresh comparisons. Preserve the bound request
through commit. Old/new store, confirmation and delivery are independent.
The W word changes only its flight until delivered post. Cross cannot pass
an outstanding site. Induction on appends gives initial, adjacent deltas
and final by substitution. Only a complete frozen chain may enter positive
Terminal. Compare originals at service, store together, and copy the same
provisional value through closure and confirmed Retain. Thus every later
successful view refers to the original creator despite equal projections.
No unlisted write follows from a copy. This last assertion requires the
independent write log and actual untouched reads. Equality alone cannot
exclude a second identical write.

For the inverse take the ordered union by Address of the independently
observed projections. Agreement on overlaps gives a unique value per
field, complete coverage and cardinality give exactly one row, and the
previous actual after fixes before. Reinsert the saved typed residuals
and re-encode every scalar including selectors, demands and chosen final
arm. This is a left inverse on covered histories up to independent names
and private stutters. For the other direction choose fresh distinct
typed atoms for simultaneously distinct originals, preserve aliases,
copy only from recorded source positions, instantiate a discrepancy by
changing the indicated side at its first read, and replay all later
comparisons against that same value. A permutation cannot exchange
same-attempt and same-peer. Require a consistent valuation for the whole
prefix, including raw bytes, counts, integer gaps and observed effects.
Reject any residual failing re-encoding or ordinary membership. This gives
a right inverse for the constructed scalar words at the model level.
It supplies no missing filesystem, host or engine fact.

For each single deletion keep exactly the same prefix and operands.
At the first differing site compare the named guard, all remaining
conjuncts, copy sources, full delta, disposition, next demand, safety
conjunct and suffix. A conjunction survives deletion only if every other
test holds. E.g. a pure number gap permits service under skipSequence,
a gap plus different bytes still fails secondSiteFault. Retain both
differences even inside one bit. Repeat for both operand sides and
unchanged v1 projections. If a different consumer reads only one of
two grouped fields, split the residual comparisons and leave correspondence
open unless both ordinary and faulty continuations agree. Never require
production to accept a mutant. No conclusion about 75 deletions from one
pair.

### Refusal domains and countercases

* Keep standalone probes even when no joined actor can offer them.
  Foreign preserves the incumbent, conflicting traffic on the winning
  stream fences. Preserve bad initial W bind, refused pre and inspect
  (0002), wrong pair, context, purpose, repeat spend, skipped cross,
  omitted sync/post, drift, extra mutation, reseal and premature use.
  Wrong effect 8 versus 9 in either direction shares pc 20. W key 7
  refuses before spend. A used 8 token presented at 9 cannot authorize
  work. A Q stay alone cannot detect either substitution.
* Truncate at each send, service, write, confirmation, delivery, start,
  physical, observe, sync, post and gap. Preserve no-start, known failure,
  parsed denial, loss with/without write, negative delivery or its loss,
  cancellation, expiry, revoke, restart and late completion. Stop W with
  keys 41..44 as applicable, clear armed pre only. E.g. after 6,12
  choose W 19 (lost new) and Q unknownNew at lane 17. W remains stopped
  at phase 4 with unchanged prefix. Or cancel at phase 2, record a late
  new with key 16 and reply observed, no new start. Require Q lateArm
  on actual outstanding work. Occupied Move records occupied, never
  retries. A failed 58 leaves the authorized rename. Compare containment
  separately without advancing work. Preserve Q windows 312..318,
  lost compares, abandonment, final evidence, reason sets, uncertain
  exposure and no second disclosure. W repeated containment reports do
  not automatically equal Q's one-shot containArm.
* Distinguish unsuccessful E complete, external stop, refused late row
  and a private veto leaving E suspended. At entry to 9 a clean Cancelled
  refusal can join E liveInput choice 7 after eight successes, last 8,
  consumed 1. Compare exact cleanup. At 18 unknown with no parsed ID,
  engine_stop projects absent ID and binding, no explicit keychain.
  E choice 1 retains matchingInput's App ID, archivedZip and keychain.
  No other live route offers that unknown tuple. Even occupied 57 in
  engine_stop lacks the destination binding retained by choice 12.
  Cleanup failure before a move can replace the stop with
  Lost_Acknowledgement where choice 13 requires one move. Preserve
  pre-cleanup and returned rows separately, including Contain on recovery.
  No normalization to a convenient E input.
* engine_prefix always begins A and engine_class names App A and DMG B.
  Only an independently consistent renaming can compare other journeys.
  Reconstructing 47 or seeing validate_approval proves no review.
  approval_terminal2_matches permits nil expectations and checks only
  present slot facts. An empty expected struct cannot attest originals.
  A valid substituted generation with unchanged S and stamps requires
  an independent full pin. A missing peer with identical Open bytes
  requires external denial. Neither is a successful link by decoding.
* Source copy syncs P after descendant creation. Bracketing mkdir does
  not establish W post before SOURCE. Generic C returns G/time/outcome,
  with no purpose, pair, barrier or pending owner observation. No proof
  that sync is covered by the same start, that nested starts fit a
  nonrecursive word, or that work creation/removal is observable at the
  required cuts. Keep the partial 0293 cancellation and earlier refusal
  distinctions of work-replay.md. The B5 gap below is a session challenge,
  never evidence that an honest engine sends a gap.

## First independent inventory, one Consume family

Propose only a future `odin/desktopimage/native/approval_link_darwin_test.odin`
(#+test, Darwin, package imagenative, private helpers). This location
allows direct use of the existing private passive codec without exporting
it to work_replay. No session, driver, ITF parser, generation script,
production dependency, new command or gate. Keep the entire Q reference
below as review data with its source pin. Test **only** the static mapping
and the independently observable payload. Do not execute Q or progress
a cursor in this unit.

Use `iap_control_ordinary_skipsequence_twin_0012_run`, 13 rows including
init, first difference 11 (Q prefix/ordinaryInput and skipSequence).
The following is the hand inventory from source, awaiting comparison
with the independently pinned retained trace by the coordinator. It is
never actual evidence. Each audit is the preceding cursor, row 0 uses
its own initial cursor. Edge order is offer, sample, disposition, output,
effect, next. Destination names identify required reads even if missing.

```text
 i   cursor             edge                   destination
 0   1,0,0,0,0          0,0,0,0,0,1            empty owner and peers
 1   2,0,0,5,0          1,1,1,14,14,2          Issue proposal
 2   3,0,0,0,1          1,1,2,0,26,3           Issue write
 3   4,0,0,0,1          1,1,3,0,39,4           Issue confirmation
 4   5,0,0,0,1          1,1,1,14,14,5          Bind proposal
 5   6,0,0,0,1          1,1,2,0,26,6           Bind write
 6   7,0,0,0,1          1,1,3,0,39,7           Bind confirmation
 7   8,0,0,0,1          1,1,1,14,14,8          childAsk
 8   9,0,0,0,1          1,1,3,63,47,9          childAnswer
 9  10,0,1,0,1          1,1,3,62,48,10         Open
10  11,0,1,2,1          1,5,1,14,14,11         Call sent, number mismatch
11  11,36,1,0,0       112,1,4,39,147,11459     service refusal
12 313,0,0,0,0          1,1,7,54,42,313        negative delivery
```

At 10 choose one fresh P, strict deadline, optional bits omitted, effect
1, occurrence 1, burn purpose. The independently prescribed next number
is 1 from the first-call rule. Offer 2, not an out-of-range integer.
There is no other discrepancy in the payload. Q buffers correlation 2.
At 11 gapService is applicable at pc 11, with clean independent service
operand. Negative uses reference, revocation targets old token even if
empty. Next is 11 + 318 × 36. At 12 deliveredNegative uses presented,
answer uses oldPending. No Burn write, consumption, W pair, start or
receipt. With only gapService deleted and no second fault, admitSite
falls through to cleanLetter wireService, cursor (12,0,1,0,1),
edge (112,1,1,31,23,12). This is pending service, still zero burns.
Keep the actual recorded mutant input separately if it uses due/gap
instead of this site offer. Never substitute this twin for its audit.

### Test-only API and independent values

```text
Case = enum u8 {Invalid, First, Gap, Other, Both, Zero, Last, Over}
Site = enum u8 {Invalid, Init, IssueOffer, IssueWrite, IssueConfirm,
                BindOffer, BindWrite, BindConfirm, Ask, Answer, Open,
                Send, Service, NegativeDelivery}
QCursor = (pc,lane,number,carry,scope: u32)
QEdge = (offer,sample,disposition,output,effect,next: u32)
Target = (index: u8, site: Site, audit,cursor: QCursor, edge: QEdge)
Reference = (channel,child: dd.ID, grant: Engine_Grant, next: u32, step: di.Effect)
Wire = (bytes: [318]u8, size: int)
Read = (value: Approval_Call, err: dd.Error, measured,written: int,
        measure_error,write_error: dd.Error, encoded: Wire, attempted_encode: bool)
Finding = enum u8 {Invalid, Exact, Number, Other, Both, Malformed}
Report = (finding: Finding, codec_fields: bool, missing_sites: u16, accepted: bool)
link_reference() -> Reference
link_input(Case) -> (Wire, dd.Error)
link_read(string) -> Read
link_compare(^Reference, ^Read) -> Finding
link_inventory([]Target, Case, ^Reference, ^Wire, ^Read) -> (Report, dd.Error)
```

The input builder uses only literal bytes and Case. In [wire vectors](../../odin/desktopimage/native/approval_wire_darwin_test.odin)
use approval_vector_grant verbatim, **never** approval_encode to build it.
Write NOKOIMA2 at 0..7, 5 at 8, IDs starting at 9,25,41 with first
octets 71,72,21 respectively and remaining 15 zero, big-endian sequence
at 57..60, effect 1 at 61, 255 grant bytes at 62..316. This is a payload,
no outer length. The existing generic reply header has a different
sequence and effect. Do not inherit them.

Build the reference independently of that buffer and decoder. Use the
separate channel and child literals from the Open envelope, G Produce,
Release, caller/run/nonce/attempt first octets 1/2/21/3, remaining bytes
zero, empty review, manifest and destination. Use dd.digest_bytes on the
separate approval_vector_request and approval_vector_policy literals,
device 0x05060708 with inodes 10,11,14 in order, network low five,
deadline 0x0100000000000001. Compare against the R overall literal
0x0102030405060708. The synthetic Release discriminator exercises
record grammar only. No release inputs, execution or real authority.

| Case | Sequence and change | Expected passive read | Comparison to first Call |
|---|---|---|---|
| First | 1 | None | Exact |
| Gap | 2 | None | Number |
| Other | 1, channel first byte 73 | None | Other |
| Both | 2, same channel change | None | Both |
| Zero | 0 | Record, empty | Malformed |
| Last | 65536 | None | Number |
| Over | 65537 | Record, empty | Malformed |

Other changes the **claim** on the same stream. A real foreign endpoint
requires another fixture. Only Gap supplies the proposed row-10 payload
for 0012. Other cases are independent comparisons, never alternate rows
patched into that trace. For Both the raw discrepancy pair is (1,1).
Keep the separate combined witnesses including the fresh mixed service
input in iap_combined_skipsequence_mixed_witness.

link_read receives only immutable input, calls approval_profile2_decode
on Approval_Call, records exact error and result. On success separately
measure and encode into disjoint storage, check sizes 317, both errors
None, exact bytes and guard at 317. On rejection require zero result,
no encode attempt. link_compare compares the decoded header, grant and
every inactive field to Reference and canonical empties, keeping sequence
inequality independent from every other difference. No owner verdict.

link_inventory compares to the frozen literal 13 targets by position
and field, separately checks input bytes against the case, checks actual
read and expected finding. Only here may expected data enter. Record
the row-10 codec fields as observed on Gap, including actual sequence,
never its send, sender, expected live number, correlation storage or
emission. All 13 full sites remain missing (mask 0x1fff), accepted=false.
No E or W execution. A matched negative is a completed codec comparison.
Invalid case, shape or count returns empty report and Invalid, capacity
failure Bounds, discrepancy Record with first field reported by the test.
Missing required static evidence fails the test. Missing runtime evidence
always blocks L, even on a green unit. Do not install a passing placeholder.

Use seven cases, 13 targets, one 318-byte input and one output at a time,
no file or heap work required. Keep the backing arrays fixed and immutable
through comparison, no borrowed result escape. Measure twice only if
testing determinism separately. Challenge every field on either side,
including equal substitutions, grant-only network bit 5, nonce/body
disagreement, effect 2, nonzero unused dispatch, magic/direction, each
proper prefix and one trailing byte, short destination with unchanged
canary. Expect structural Record for bad bytes and Bounds for short
output. Valid unequal G or effect must decode then differ. Mutate each
target scalar and site, drop row 12, duplicate row 10, swap confirmations,
change only selector or next, and falsely mark service observed. Require
detection at the changed field or first missing position. A static
literal comparison checks inventory integrity only. Actual Q row matching
requires independent retained bytes, observed sends and storage.

## Open limits and acceptance

Use the original [read budgets](desktop-image-bounded-reads.md#work-and-time-bounds)
including 1 MiB/256 small rows per unit, 4096 units, 100 ms, 16 MiB,
16 EINTR, 20 ms child poll ceiling, finite non-refilling attempt limits
and all tighter limits. Require same epoch and positive prior ≤ before
≤ owner ≤ after < G ≤ R with after < R independently at every use.
Keep exact u64 observations before rank compression. Equal clocks are
legal, a dense rank strictly between adjacent integers has no lift.
Count each child send once including loss. One pending request, 1..65536
per child, no wrap. For fill distance d = 0,1,2 at an eligible extraCalls
site with actual next n require exactly 65536−d−n nonnegative successful
same-purpose repetitions and compare each R separately. No implicit fill
at an ineligible lane. Interior can loop past capacity. Require concrete
65535/65536/65537 and stopped suffixes. Keep Answer2 limits
862703/934793/1004408, HostFields 65536, R/Policy 524288/262144 and
all original legal file sizes. No full-range success budget follows.

No new machine or exact algorithm for literal fixtures and field equality.
Keep [bounded-read obligations](desktop-image-bounded-reads.md#refinement-and-acceptance-still-required)
open for partial frames, offsets, suffixes, hash progress, attempt budgets,
clock transfer and precise resumption. If these require new retained
control, independent sync/start, nested authorization, delivery, retry
or persistence beyond E/W/Q, stop before implementation. Require a
reviewed invariant preserving suspended origin, spent rights, physical
prefix and non-refilling limits through every loss, Quint simulation,
exhaustive safety, isolated deletions and current replay. A genuinely
new exact algorithm requires a reviewed Lean theorem and completed proof
before dependent code. No new proof can be inferred from this inventory.

Preserve [Q acceptance](desktop-image-approval-protocol.md#coordinator-acceptance-and-subsequent-replay),
[W assurance](desktop-image-work-cuts.md#assurance-and-separate-replay),
[evidence acceptance](desktop-image-evidence-binding.md#review-and-acceptance)
and all placeholders unchanged. Require independent Q post-run review,
all 1184 numbered directed declarations, separate continuations, all 75
original refutations and their full first-difference audits. Keep W 1062
directed and ten controls, Q and W each 1000 Rust seed 12345 at 1024,
E 107 directed and 1000 at 80, 84620 rows, all invariants and six
controls. Preserve lowering, definedness, readiness, exhaustive ordinary
and separate Rust-first negative gates. Require strict independent names,
counts, hashes, field and fixture manifests before replay, original ITFs,
init and every row including refusals, frozen byte/depth budgets per
corpus, original and minimized failures. Keep actual consumer evidence
separate from model evidence. No use of incoming copies as trusted pins.

Require actual approval channel, owner, launcher finish, paired foreground
launcher and host tests, command entry and private output under the
[existing implementation cuts](desktop-image-approval.md#implementation-cuts-and-evidence-still-required).
Leave authenticated custody, permanent ID exclusion, serialization,
nonrollback, live clocks and cancellation through actual starts and
disclosure open. Require independent operator authorization, approved
artwork, release commit/version, toolchain and ticket layout, certificate,
team, keychain, timestamp and both live submissions, fresh independent
manifest/destination review and real final Gatekeeper evidence. Preserve
[publication and installation gates](desktop-release-image.md) including
separate publication approval, public re-download, tap, Sonoma install,
conflict, launch, upgrade, rollback, uninstall and profile preservation.
Keep platform association, authenticator, OS consent and managed launch
independent. Offline observations cannot supply these decisions.

Coordinator owns future checks, unchanged evidence keys, complete log
paths and final exits, search limits and retry rules. Preserve all scoped
vets, fatal-memory tests, dependency and importer checks, safety,
sanitizers, allocation and IO faults, source modes, custody, independent
readers, mutations, dry goldens and A/B journeys. Require independent
review of the checked revision and full suite once at final integration.
No verification ran for this design.
