# Binding desktop image evidence to the registered launch

Design for the first two [continuity gaps](desktop-image-creation-evidence.md#cross-process-continuity-remains-blocked).
Independent review is required. Production stays closed. The third gap
(polling during long reads) remains separate.

**Invariant.** For each accepted use there is exactly one earlier authenticated
origin for each expected value, selected by the live owner's registration.
Every copy agrees in full with that origin. A changed revision has an unbroken
chain of permitted mutations by the appointed actor. Neither a matching
projection nor a later observation establishes an origin. Evidence can survive
a stopped invocation. Permission cannot.

## Smallest transport change

[Approval_Open, Approval_Call and Approval_Reply](../../odin/desktopimage/native/approval_wire_darwin.odin)
are closed. Open runs the wrong way for exporting originals. Even the successful
opcode 9 Result carries only S and four or six tag/hash stamps for a set.
Change birth by one nanosecond with S and stamps fixed. The same Terminal
would have to decode to two different held pins. Verify doesn't even return a
parent revision. No other child Call has an evidence field for these facts.
The [independent confirmation](desktop-image-approval.md#who-can-authorize)
precedes creation. It cannot export future values. There is no later child
upload on that facility. A new stat, extra Current, opaque token or hash
doesn't solve this.

Propose **one separately registered profile 2**. Enrich the value returned
at the existing childAnswer and replace only the Terminal payload in that
profile. Use the existing authenticated owner session at the launcher and
the existing FD 5 request/reply. No extra message, lookup, acknowledgement,
descriptor, helper, writer, monitoring process or durable transaction.
This requires explicit approval of a new Terminal encoding on FD 5 and a
richer host answer. It is outside the earlier no-new-bytes design. If either
is unavailable, deny before launch. No such owner, channel adapter or
release launcher is provided here.

Keep v1 byte acceptance, rejection and limits exactly as they are. Pin the
profile in independently provisioned code requirements and immutable Issue
and Bind on both ends before Open. No negotiation, probing, retry or
downgrade. A v1 registration has no live path requiring these values. Never
reinterpret a v1 success as profile 2. Keep delivery, R, Policy, G, command,
engine, public output, private Receipt and downstream contracts unchanged.

## Establish the independent inputs

1. In the approved foreground wrapper hold one non-reentrant journey guard
   over one [OfflineRun](../../odin/cmd/noko-desktop-delivery/offline_launcher.py),
   its run lock, original roots, build handles, separate exclusive release
   parent P and external owner lease through finish or containment. Apply
   [all request prerequisites](desktop-image-approval.md#form-the-request-under-one-lease),
   including dry presence refusal, reviewed export, compiler vectors, artwork,
   floor and mode. Call configure_build with release true and fixture_versions
   false, review_icon, then exactly
   `invoke(["build","--version",version,"--build-number",decimal], authorize=True)`,
   `invoke(["stage","--build",build_pin], authorize=True)` and
   `invoke(["inspect","--bundle",bundle_pin])`. Check the actual exit, stdout
   and diagnostics tuple and strict single Output each time, original arguments,
   expected consumption and custody. Require clean Allow and matching returned
   pins, number, version and tree as applicable. Keep the 474-byte NOKODLV1
   exchange, mappings and nonce history separate. Never invoke an image
   verb through it.
2. Establish sole writer and authenticated executable, arguments, roots and
   spawn custody **before** dispatch of each delivery invocation and through
   its actual finality. The approved stage producer already transfers its
   original nine pins before exit. In [stage](../../odin/desktopdelivery/local/stage_darwin.odin)
   it rewalks tree.creation, calls [stage_seal_metadata](../../odin/desktopdelivery/local/stage_metadata_darwin.odin)
   into the bound launcher-owned store before publish_generation and checks
   the published tree. Require that exact exclusive creation, readback, sync,
   immutable name and continuous exclusion from before creation through
   acquisition. Require the bound store, never the optional absent path.
   Record the build inventory immediately on clean build and compare after
   stage. Immediately on clean stage, before another invocation, the private
   bridge takes the first independent locked inventory of the published
   generation and sealed file under the same lease. Preserve its named and
   held identity and bytes. Recheck around inspect. The producer's sealed
   pins are creation evidence. The bridge establishes the stable post-publish
   stats at this first observation, never claims they are creation stats.
   OfflineRun._spawn returns after wait and its output cannot attest the
   writer or exclude intervening writes. Require independent enforcement
   spanning that interval, including no surviving writer. Without it even
   a valid checksum cannot authorize the first inventory. No post-exit
   authentication by recycled PID.
3. Use local.workspace_open on the original workspace and metadata owner,
   workspace_bind_stage_metadata and local.inspect_staged on the actual
   Bundle_Pin. Keep the complete returned dd.Bundle independently of both
   the command summary and R. Compare all observations including build
   digest and icon. Freeze exact independently derived R, hash and installed
   Policy bytes and pin, stage, inventory and original P stat at Issue.
   Keep raw Build_Pin and Bundle_Pin separate from tree_digest. Compare
   the launcher's copies to the external owner's protected originals.
   Recheck roots, source, sealed inventory and policy at admission, throughout
   custody, between invocations, at retention, review and finish. Never
   nest work_lock from a current callback. Use stable retained handles,
   named checks and continuous exclusion while the child holds that lock,
   and separate locked comparisons outside it. No launcher set FD spans a child.

### Source witness API

[Release_Source](../../odin/desktopdelivery/local/release_source_darwin.odin)
already has a file-private _continuity, captured after release_revalidate
and release_custody. release_source_same_continuity compares two snapshots.
It cannot compare the first to independent staging. Add these narrow operations
in that file. Signatures below are design notation. Release_Baseline is a
fixed opaque value wrapping Release_Source_Continuity. Build_Baseline holds
its build pin, build box, build record and three image node witnesses.
Roots is four Release_Source_Root values in workspace, metadata owner,
source, toolchain order. The launcher supplies original paths and IDs.

```text
inspect_build_baseline(^Workspace, dd.Build_Pin, mem.Allocator)
    -> (Build_Baseline, dd.Outcome)
inspect_release_baseline(^Workspace, Roots, ^Build_Baseline, dd.Bundle_Pin, mem.Allocator)
    -> (Release_Baseline, dd.Outcome)
baseline_equal(^Release_Baseline, ^Release_Baseline) -> bool
baseline_matches(^Release_Baseline, ^Release_Source) -> bool
baseline_encode([]u8, ^Release_Baseline) -> (int, dd.Error)
baseline_decode([]u8, Roots, dd.Build_Pin, dd.Bundle_Pin)
    -> (Release_Baseline, dd.Error)
```

Inspection is launcher inventory only. Reuse locked no-follow opens, exact
listings, stable node and metadata checks, pinned record reads, final rewalk,
checked closes and unlock. Compare the build subset before returning the
full inventory. Require release_decode_evidence on the exact named 0400 file,
magic, checksum, workspace, whole pin, device, nonzero identities and valid
stamps matching all nine actual nodes. No pre-consumption read_release_source,
fabricated Release_Source, exported decoder for stage records or duplicated
private layout in imagenative. Share the validated field comparison with
release_source_same_continuity. Reject empty or inconsistent values.

In the production binding of [Source_Read_Owner](../../odin/desktopimage/native/source_read_darwin.odin)
borrow the immutable confirmed baseline through close. Require baseline_matches
on every successful source_read_locked result **before** installing or using
it, including Build_Argv, Source_Recheck and source_read_final in Private_Copy.
A self-comparison in source_read_matches_stage cannot pay this check. Preserve
the consumed lease, actual file comparisons, exact second pointer, copy gate,
first-tool check and all later preservation checks. No optional missing
baseline on the production path.

## Calls and authority

These are proposed private Darwin signatures at the already specified
[exchange cuts](desktop-image-approval-protocol.md#ordered-exchange).
Host types below are required inputs to the adapter, never proof by
construction. Live is a borrow of the authenticated owner session including
its actual instance, direction, clock epoch, lease and cancellation barrier.
Peer is the independently verified launch and endpoint observation.
Registration is the owner's complete immutable Issue plus Bind record,
including profile, host, epoch, lease, launcher instance, fixed interpreter,
entry and imports, approved executable identities, principal, spawn generation,
both endpoint owners, channel and child IDs, actual argument vector and
digest, entire G, exact R and Policy and roots. Use the facility's full
identity values without conversion to PID, hash or local counter. Require
its own authenticated correlation to the single outstanding lookup. No
deserialization of Live or Peer from a claimant.

```text
Answer2 = (Registration, policy_pin: dd.Digest, stage: dd.Bundle,
           parent: Held_File_Stamp, prior: ProduceInputs | VerifyInputs | HandoffInputs)
ProduceInputs = (baseline: local.Release_Baseline)
VerifyInputs = (producer: Registration, produced: Approval_Produced, original: Production)
HandoffInputs = (VerifyInputs, verifier: Registration, verified: Approval_Verified,
                 verification: Verification, approval: Engine_Approval)
Snapshot = (origin: Engine_Boundary, evidence: Held_Set_Evidence)
Terminal2 = (call: Approval_Call, evidence: Incomplete | Production | Verification | Transfer)
Production = (parents: ParentChain, candidate: Snapshot, images: [3]Revision)
Verification = (parents: ParentChain)
Transfer = (parents: ParentChain, sealed: Snapshot, durable: Snapshot)
Revision = (effect: di.Effect, invocation: dd.ID, pin: Held_File_Pin)
child_answer2(^Live, ^Peer, []string, mem.Allocator) -> (^Answer2, Engine_Outcome)
destroy_answer2(^^Answer2) -> dd.Error
admit2(^Live, ^Answer2, ^Approval_Open, di.Image_Command, di.Image_Command_Decision)
    -> (Approval_Projection, dd.Error)
freeze_terminal2(^Operation, ^Engine_Result, u32) -> (Terminal2, dd.Error)
encode_terminal2([]u8, ^Terminal2) -> (int, dd.Error)
decode_terminal2([]u8) -> (Terminal2, dd.Error)
service_terminal2(^Live, ^Peer, ^Registration, ^Terminal2) -> (Approval_Reply, Engine_Outcome)
retain2(^Live, ^Registration, ^Closure) -> Engine_Outcome
view2(^Session, Engine_Boundary, Engine_Files_At) -> (Held_Set_Evidence, dd.Error)
```

Operation is the stable child session with engine callbacks, held owners,
originals and mutation observations. Session is the local child or launcher
view of that specific live registration. Closure contains the independently
observed exchange, stream, output, wait, cleanup and finality facts below.
Use distinct nonzero union arms, empty invalid, Incomplete carrying no
positive evidence. No method takes a caller-selected history key.

* At Issue construct the sole legal [argv](desktop-image-approval.md#entry-results-and-stop-rules)
  from retained pins, request hash and, for Verify and Handoff, retained
  manifest. Register before dispatch. Hash each actual word after argv[0]
  with its trailing NUL. Pin the executable separately. Use a fresh exclusive
  connected pair, approved mapping 0–2, 4=P, 5=approval, only Produce
  3=workspace and 6=store. Preserve CLOEXEC, spawn tracking, independent
  running code checks and named/held roots. Bind the exact endpoint and
  generation before accepting any evidence. No forwarded or ancillary FDs.
* Parse first, decide with actual dry presence. Only Read_Authority reaches
  childAsk. child_answer2 is the **one** childAnswer, selected by authenticated
  actual spawn and confirmed Bind. Require the complete value directly from
  that authority before accepting FD 5. Return only the corresponding arm.
  Supply the retained inspected stage for all three operations independently
  of Open, and the latest authorized P separately from any historic snapshot.
  Include the original P stat in Produce Issue. Check the complete chain
  from that stat through each applicable clean Retain to answer.parent,
  including Verify even when its set and all four stamps are unchanged.
  Require the installed pin and registered vector match actual raw arguments
  and digest. Only then take request_pin from parsed --request. Denial, loss,
  stale generation or missing value gives no Open right. Recheck before use.
* admit2 compares the sole Open, including every prior, zero and repeated
  field, against those independent values. Require registered digest =
  Open.argv, request_pin = G.request = SHA-256(exact R), and installed pin
  = G.policy = R.policy = SHA-256(exact Policy). Require exact bytes too.
  Call `approval_project(open, request_pin, answer.policy_pin, &answer.stage,
  command, decision)`. Keep its command and tool checks. Use the original
  stage in Engine_Input and approval_source_expected on the stable projection
  only for Produce. Verify and Handoff have nil source. No peer assertion,
  stdout, environment, path, self-consistent Open or same-user credential
  substitutes for confirmation.
* Dispatch engine_produce(input, effects), engine_verify(input, effects,
  produced.record) or engine_handoff(input, effects, verified.record, approval)
  once. Preserve validation Calls none, 2, or 2/3/4 respectively against
  separate clean owner entries before Consume at 1/40/48. Check full ancestry
  including producer, both independent dispatches and receipts, fresh verifier,
  separate live review at 47 and exact destination. Retain independent producer
  custody through Verify, review, Handoff and launcher use. Never rewrite
  the producer registration to the current caller. Use each fresh grant's
  own limits within unchanged R. No reuse of expired authority.

## Exact value representation

Use [approval notation](desktop-image-approval.md#version-1-private-records)
and existing validators. U/W/N/Q are big-endian u8/u16/u32/u64, J is
big-endian two's complement i64. I is 16 bytes, H 32, D two Q (device
zero-extended from u32, inode u64). TS is J seconds then J nanoseconds
in 0..999999999 for the latter. Preserve negative seconds and zero u32
generation. Check Darwin field widths at build and ranges both ways,
including mode bits, nlink_t, off_t and native int. Never reinterpret
struct memory. Fixed text arrays contain exact validated bytes and all
remaining bytes zero, including a zero tail when shorter than capacity.
No invented terminator at capacity. Compare every unused field before
encoding. No padding, optional suffix or defaulted malformed values.

The host supplies typed values under its own authenticated registration.
For copying the Noko fields across that boundary use the same canonical
records below. No new host request syntax. Compare registration references
by their entire independently resolved immutable entries within that answer,
never by bare ID. Bind the exact answer to its recipient, lookup, profile
and current session including all predecessor registration associations.
Require checked bounded host types and exact membership before deployment.
A generic bytes facility without those guarantees is insufficient.

* Stage is H build_digest, T(128) version, Q build_number, H tree_digest
  and exactly eight existing R member rows in BUNDLE_LAYOUT order
  (T(255) name, U kind, U role, W mode, Q length, H digest). Validate
  layout, neutral roles, directory zeros, file bounds, hashes and Darwin
  tree independently. Compare to the frozen bundle field for field.
* Baseline is four (D, 1024 path bytes), build and bundle Pin, exactly
  STAGE_METADATA_SIZE original bytes, nine (D, Stamp) decoded creation
  rows, then 17 Node values in build_box, stage_box, build_record,
  bundle_record, evidence, images by dd.Role, app root then eight layout
  members order. Node is Stat followed by Stamp. Compare the embedded
  delivery record in its original encoding via deliverylocal, including
  agreement with every separately serialized creation row. Never export
  a mutable witness or accept a synthetic snapshot as a successful read.
* The following grammar fixes field order. Stamp is U tag and H digest.
  M, S and G use the exact v1 field layouts. Use field-level storage for
  inactive rows, with all bytes zero, bypassing active validators only on
  those prescribed zero rows. `raw[k]` always occupies k bytes.

```text
Stat     = D id W mode N uid N gid J size Q links TS modified TS changed TS born
           N flags N generation
Binding  = I run I attempt H request D root D parent raw[255] slot U kind
Creation = Binding D id N generation TS born Stamp
FilePin  = D parent D id M content M ticket raw[255] leaf raw[127] ticket_name
           Stat Stamp provenance Binding U ticket_mode
Dir      = Stat Creation
File     = FilePin Creation
Material = U at I run I attempt H request N uid N version_len raw[128] version
           N destination_len raw[255] destination D parent S expected
Snapshot = G U effect Material Stat parent Dir root File image File checksum
           File manifest Dir casks File cask
Revision = U effect I invocation FilePin
Delta    = U effect U action Creation subject Stat before Stat after
Parents  = Stat initial U count count * Delta Stat final
```

Binding kind File=1, Directory=2. No_Ticket=1 with zero ticket and name.
Locations Candidate, Copy, Copy_With_Cask, Sealed, Durable are 1 through 5.
Effects use exact di.Effect IDs. ParentChain uses Parents with four fixed
local slots and zero unused tail. Actions 1 candidate create, 2 work create,
3 work remove, 4 copy create, 5 exclusive rename. The subject is the
original directory creation pin, identical across create/remove or
create/rename. Names are derived from the corresponding G and action,
including the approved destination. One operation uses one private work
directory for all its tools. On clean completion require respectively
candidate create for Produce, no set mutation in P for Verify, copy create
then rename for Handoff, plus exactly the actual ordered work pair if used.
Validate against the fixed tool plan and recorded effects, including exact
placement relative to reads and moves. No discretionary delta. Keep count
and order from actual mutations, never infer a work pair from changed
timestamps. Capture before any mutable local baseline is advanced.

### Profile 2 framing

On FD 5 retain the single N length and 1..1048576 payload cap. Open,
Calls 2–8 and all Replies including 137 remain exact v1. At the Call
position only, profile 2 requires the following for opcode 9.

```text
"NOKOIMT2" B(1048576) canonical_v1_Approval_Call evidence
Incomplete             empty
Candidate_Closed       Parents Snapshot(candidate) 3 * Revision
Observations_Complete  Parents
Handoff_Complete       Parents Snapshot(sealed) Snapshot(durable)
```

The inner blob is exactly the v1 payload without transport length. Decode
with approval_decode, require Terminal and select the sole arm from its
completion. Never dispatch the inner bytes to v1 service. Profile 2 rejects
bare opcode 9 even on failure. V1 rejects the new magic. Outer length
includes magic, count, inner bytes and evidence together. No second
sequence or reply. Even a six-row Snapshot fits below 16 KiB (G below
1 KiB, Material below 1 KiB, each Dir or File below 2 KiB), Parents below
4 KiB and three revisions below 4 KiB. The closed v1 Terminal is below
16 KiB by its three grants, three sets, approval, stamps and submission
slots. No need to reduce any prior bound. Check actual sizes before addition,
allocation, narrowing or slicing. Require exact consumption and canonical
re-encoding of both levels. Preserve nil measure, nonoverlap and immutable
borrow rules of approval_encode/decode. No partial output on error.

## Creator to consumer

The trusted operation records creation immediately at exclusive empty
creation with held_metadata_capture_create. Preserve the Candidate slot
from Source_Copy_Owner before removal of SOURCE or clearing that owner.
Keep the full [creation and revision rules](desktop-image-creation-evidence.md#local-evidence-before-use)
including before/after mutation observations, intended bytes, sync, close,
independent reopen and exact parent listings. The approved code under
authenticated exclusive custody is the observer of these otherwise
unrecoverable facts. An untrusted child allowed to manufacture internally
consistent pins would defeat this scheme. Require independent evidence of
that code and custody through capture and submission. The owner checks the
actual registered sender and its own retained facts, never certifies an
unobserved creation from structural validation alone.

* For P compare initial to the independent authorized stat, each before
  to its predecessor and final to the last after or initial. Check exact
  held and named P on both sides of each change, subject, actual listing
  difference, directory link delta, unchanged unrelated siblings and
  permitted size, mtime and ctime only. Rename preserves link count.
  Keep continuous exclusion and original P identity, no creation pin for P.
  At service and after wait compare final to independent launcher observations
  under its held P. Authenticate and retain each chain with its own operation.
  A new view uses the authorized chain prefix at its cut. No read may
  refresh a stat. Include cleanup after durable reopen before Terminal.
* At 39 freeze the four original rows and P as read at Candidate_Close.
  Snapshot.origin identifies the freezing boundary, never a substitute
  creator. Bind creation to the enclosing authenticated registration and
  fixed role map (candidate root Private_Copy, sidecars Checksum and
  Manifest, copy root and its three files Copy_Records, both cask nodes
  Cask). Bind each image revision to its exact tool operand and issuance.
  Preserve Create_Dmg, Sign_Dmg, Dmg_Staple revisions in that order with
  actual distinct invocation bindings, full measured pins and implicit
  immediate predecessor. Check allowed replacement or in-place mutation,
  distinct digests, signed input against DMG dispatch/Accepted and stapled
  pin against final. Only this tool-created candidate image has zero Creation,
  mandatory Absence_Only and proven tag 1. All other active rows including
  the copied image require Creation_Pin even for absence. Tag 1 requires
  zero digest, tag 2 nonzero. Validate each revision against the original
  execution, held measurements and postflight before freezing it.
* Use [held-set](desktop-image-held-set.md) material independently derived
  from registration, uid, exact boundary and retained issuance. Validate
  all scopes, immediate parents, original slots, kinds, identity, generation,
  birth, full stat except atime, leaf and content. Enforce private modes,
  volume, flags, ACL, metadata, links, pairwise distinct IDs, role bounds,
  versioned asset, checksum, image.record and exact optional Casks/noko-app.rb.
  No extra members or aliases. Candidate and Copy have zero Casks and cask.
  Require exact S and stamps in root, image, checksum, manifest, then Casks,
  cask order wherever carried. Both held passes and all semantic checks
  remain required. view2 returns a copy for the actual authorized boundary,
  never new authority or an owner selected by submitted fields.
* Verify uses that same Candidate at 41 and 46 with current P from its own
  chain. Return no new candidate pins. Associate Verified with the immutable
  Produce entry and separate Verify parent chain. Handoff receives the same
  producer evidence through that link, rechecks Candidate at 49 before
  creation, then uses fresh distinct Copy, Copy_With_Cask and Sealed evidence.
  Preserve independent mounted checks and detach. At 56 freeze Sealed.
  At 57 preserve exact old and new edges, exclusive rename, original
  copy slot and root pin. Permit only root ctime to differ at rename.
  Freeze post-move root and P there. Check sync 58 and independent Durable
  reopen 59 against them. Require identical descendants and exact new
  destination. No ctime exception at any read.
* freeze_terminal2 uses the actual engine result and
  approval_result_from_engine, projecting producer stamps from the original
  four rows even in Verify and Handoff, moved stamps from the six new rows.
  Preserve both sets independently. Require clean local completion and
  cleanup for a positive proposal. Freeze values before clearing any
  callback or scratch storage. Keep evidence alive through the exchange.
  For Incomplete use zero issuance and stamp arguments and retain failure
  facts separately. No fabricated success on admission or close failure.
* Send the one Terminal while the registered process, session and endpoint
  remain authenticated. At service the launcher validates actual peer,
  pending sequence, direction, effect, full entry, nested prior values,
  parent chain and projections independently. Relay the exact observed
  bytes with that authenticated origin in the existing Terminal proposal.
  The external owner compares against its own Issue, Bind, Burn, submissions,
  predecessor and review rows and stores the complete value atomically
  **with** the provisional Terminal before positive acknowledgement. No
  detached attachment, later upload or reconstructing provenance after
  teardown. Preserve commit, owner confirmation and actual matching Reply
  delivery as distinct cuts. Check every echo including G and time.
* retain2 uses only that confirmed immutable proposal after orderly half-close,
  exact EOF both ways, bounded exact output, empty diagnostics, checked
  closes, zero exit, independently matched wait, reap, descendants gone,
  unchanged inputs, live custody and all cleanup. Require confirmed durable
  Retain before successor Issue or finish. Preserve external originals
  and launcher-owned copies separately from active views. For 60–62 call
  engine_finish with the original Handoff input and retained Moved.record.
  Require validate_moved, actual waited child and nonce, fresh launcher
  Durable view under its own P including the final authorized parent delta,
  engine_reinspect_records and independent four-file equality. Keep sole
  irrevocable reservation, final current, Complete/Received, cleanup,
  confirmed decision and single private exposure. No child receipt.

## Loss and ownership

Preserve one pending exchange, sequence 1..65536 without wrap, all clock
brackets, strict deadlines, network bits, actual-start barrier, polls and
budgets. Recheck binding and current rights at each use. A foreign contender
cannot alter the winner. Wrong or late traffic on the winning stream fences
it. Distinguish known denial, known failure and Unknown for possible effects,
ambiguous store, delivery or cleanup. Preserve first primary and cleanup,
actual writes, dispatches, hints, unresolved mounts and possible move even
if no complete Terminal arrived. A torn frame never promotes a prefix.
After stop no renewal, forward IO, replacement grant, replay or disclosure.
Allow only approved negative reporting, evidence preservation and bounded
owned containment. Quarantine uncertain destinations. Loss of confirmation
after exposure still spends the right. Retain abandonment, burns, exclusions
and reservations permanently outside mutable trees. Restart, a new invocation,
reused local storage or successful cleanup cannot restore rights. Compare
delayed operations against protected history even after local close.

Use stable explicitly allocated owners per journey and operation. Clone
escaping strings, argv, exact frames, stage version and callback borrows,
including write_record before return. Pin projection addresses before
forming vector slices. The child owns Answer2 through all borrows and
destroys it by pointer with its saved allocator. Decode borrows only live
immutable buffers. Deep-copy to protected and launcher custody before
acknowledging storage. No pointer, descriptor, padding, temporary allocator
or callback crosses processes. Keep originals through finish. Check every
allocation and reserve before moving, clear sources, publish once on success,
return empty on error. Stop, drain and join before freeing callback data.
Set foreign context and check ABI lengths. Destroy partial and cleared
owners safely, release source and held observations exactly once, workspace
before store, never unlock inherited descriptions. Check all closes and
syncs before success. Keep Python supervision and Odin decisions separate,
existing import direction and private bridge only.

## Review and acceptance

This proposes a data refinement under the [reviewed product and exact
factor](desktop-image-approval-protocol.md#exact-composition-and-scope-of-the-proof).
It has no existing protocol verdict. Before coding require independent
review of the profile, host contract, exact field dictionary and link L.

1. Extend the **exact residual inventory** at Issue/Bind, childAsk/childAnswer,
   Open, each actual physical observation, Terminal send/service/commit/
   confirm/deliver, Retain, validation and inspection. Keep raw operands,
   originals, active revisions, copies, errors and outputs on both sides.
   Map absent, foreign, malformed and unequal fields to the applicable
   existing admission, evidence, framing, observation or live mismatch
   at their actual consumer. Preserve simultaneous faults and actual old/new
   writes and delivery. Never erase a difference by projecting to v1 first.
2. Show step membership both ways for the proposed classes. From empty
   history, Issue adds independent constants, Bind selects their sole
   recipient, childAnswer copies only that entry, physical cuts establish
   originals, Terminal writes them in the same cell, Retain promotes that
   same value and later uses compare against it. Other steps preserve them.
   Prove by prefix induction that forgetting extra values after comparison
   leaves an ordinary labelled edge with identical demand, delta, rights,
   disposition and stop. Supply inverse constructors for each applicable
   alternative, including unchanged v1 bytes with differing full evidence,
   both contenders and clean full journeys. A residual cannot add a guard
   outcome, hidden write, pending delivery or state. If a row has no such
   witness leave the link open. Never claim an unmatched native row passed.
3. Keep every E and Q obligation, bound, seed, directed run, exhaustive
   invariant, guard-removal refutation and separate current replay in the
   [coordinator plan](desktop-image-approval-protocol.md#coordinator-acceptance-and-subsequent-replay).
   Require those gates before stateful implementation as specified there.
   No additional machine or exact algorithm proposed. If a separate delivery,
   retry, persistence cut or independent authorization proves necessary,
   stop for reviewed Quint design, simulation, exhaustive safety, negative
   witnesses and subsequent production replay. A new exact algorithm needs
   a reviewed Lean theorem and completed proof before code.
4. Require independent byte vectors, unchanged v1 positives and negatives,
   cross-profile rejection, truncation at every byte, limits and overflow,
   signed time extremes, nanosecond bounds, zero generation, all tails,
   missing/duplicate/reordered rows and one-field mutants on each side.
   Exercise actual approved launcher calls and paired native consumers with
   isolated fixtures and independent filesystem, metadata and wire readers.
   Pass observed outputs across process boundaries. Change the sealed file
   before first read, substitute a consistent Open, swap origins, alter only
   birth or generation, omit Verify work cleanup, drift P or root after
   rename, and change evidence after child exit. Require exact rejection
   cuts and zero subsequent rights. Cover both metadata populations, all
   [creation negatives](desktop-image-creation-evidence.md#evidence-required-before-acceptance),
   competing sessions, loss before/after each write, stale delivery after
   teardown, restart, cancellation, cleanup and allocation faults. Preserve
   importer, dependency, safety, sanitizer, source mode, offline, mutation,
   dry, journey and final integration checks.
5. Require independent deployment evidence for authenticated custody,
   nonrollback, serialization, barriers and complete retention. Recording
   owners cannot supply it. Keep exact revision, complete logs and final
   exit statuses for each future check. No verification ran for this
   design. Implementation, host evidence, the long-read obligation and
   all acceptance gates remain open.
