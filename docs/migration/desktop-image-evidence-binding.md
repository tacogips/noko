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
at the existing childAnswer and discriminate every FD 5 payload from the
first Open. Only Terminal adds evidence on that stream. Use the existing
authenticated owner session at the launcher and the existing FD 5
request/reply. No extra evidence message, lookup, acknowledgement,
descriptor, helper, writer, monitoring process or durable transaction.
Charge every required Current separately within the original limits.
This requires explicit approval of new profile magic, Terminal encoding
on FD 5 and a richer host answer. It is outside the earlier no-new-bytes design. If either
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

### Long reads remain blocked

The separate bounded-read proposal failed independent design review. There
is no accepted polling design or formal verdict to import. The signatures
above describe inventory values only. If Read_Progress is separately
approved, both inspect_build_baseline and inspect_release_baseline must
take the same mandatory borrowed launcher progress context as the checked
staged inspection for that journey. Thread it through lock acquisition,
listings, each nested record and sealed-file read, tree walk, revalidation,
retries and final comparison. Before Issue charge actual work and elapsed
time to the original finite launcher bootstrap budget under live custody.
No G, Burn, child token or opcode 6 exists there. Never refill on a nested
call or restart a deadline. Veto stops forward reads and publication.
Keep checked unwind, first primary and first cleanup separately and carry
uncertainty through local and native errors. A missing context denies live use.

After Issue require separate launcher and exact per-effect child authority,
including consumed source reads. Never install one checkpoint across an
engine run or infer consumption at entry or launcher finish. Preserve actual
partial write counts and mandatory containment stat observations even after
veto. No new forward work from cleanup. Require a separately reviewed
worst-case accounting for each operation, all polls, retries, nested walks,
transfer, Terminal and deadlines on one aligned clock. For example 2 GiB
at 64 KiB gives 32768 chunks. Two Calls each already spend all 65536 before
other mandatory traffic. Neither silently coalesce required checks nor
shrink legal inputs. Budgets, progress, reacquisition and partial-write
recovery need their own refinement or proof. This design authorizes no
checked production IO wiring.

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
Epoch = distinct [16]u8
Clock = (epoch: Epoch, high: u64)
Bracket = (prior: Clock, before: Clock, owner: Clock, after: Clock)
Answer2 = (Registration, epoch: Epoch, now: u64, policy_pin: dd.Digest, stage: dd.Bundle,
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
child_answer2(^Live, ^Peer, []string, Clock, mem.Allocator)
    -> (^Answer2, Bracket, Engine_Outcome)
destroy_answer2(^^Answer2) -> dd.Error
admit2(^Live, ^Answer2, Bracket, Clock, ^Approval_Open, di.Image_Command, di.Image_Command_Decision)
    -> (Approval_Projection, Clock, dd.Error)
freeze_terminal2(^Operation, ^Engine_Result, u32) -> (Terminal2, dd.Error)
encode_terminal2([]u8, ^Terminal2) -> (int, dd.Error)
decode_terminal2([]u8) -> (Terminal2, dd.Error)
service_terminal2(^Live, ^Peer, ^Registration, ^Terminal2, Clock)
    -> (Approval_Reply, Bracket, Engine_Outcome)
retain2(^Live, ^Registration, ^Closure, Clock) -> (Bracket, Engine_Outcome)
view2(^Session, Engine_Boundary, Engine_Files_At) -> (Held_Set_Evidence, dd.Error)
```

Operation is the stable child session with engine callbacks, held owners,
originals and mutation observations. Session is the local child or launcher
view of that specific live registration. Closure contains the independently
observed exchange, stream, output, wait, cleanup and finality facts below.
Use distinct nonzero union arms, empty invalid, Incomplete carrying no
positive evidence. No method takes a caller-selected history key.

### Clock transfer

Epoch is exactly one nonzero I in host canonical byte order (opaque bytes,
no UUID conversion), independently authenticated for this host and raw clock
lifetime. Require exact equality of installed live epoch, Issue, Bind,
all registrations, Answer2 and every bracket component on both ends.
Recheck at each sample and use. A reboot, reset, missing binding or changed
epoch fences even with increasing numbers. No translation across epochs.

Clock inputs come from actor-owned session state only. Initialize each
local history with a positive same-host CLOCK_MONOTONIC_RAW nanosecond
reading before first use. Carry the owner and launcher histories across
grants. For each exchange take prior from that history, read before locally
immediately before request, obtain a fresh authenticated owner sample in
the corresponding answer or confirmation, then read after locally on
receipt before acceptance. Require checked u64 conversion and

```text
0 < prior.high <= before.high <= owner.high <= after.high
  < G.deadline <= R.overall_deadline
```

Also test after < R independently. Owner checks its own monotone history,
scope and both limits at decision, write and confirmation. Keep every
intervening local reading nondecreasing. Save after as the new high water
and advance on each later read. Never rewind on error. Failed brackets
yield no usable permission. Preserve actual samples, writes and delivery
even on loss. Apply current G only, comparing historical G unchanged.

* child_answer2 spans childAsk to childAnswer. Require owner =
  (Answer2.epoch, Answer2.now) sampled for that lookup after Bind.
  Freeze the checked bracket before Open. admit2 requires that exact
  unspent result and current local high at least its after, checks fresh
  local reads before and after Open processing, same epoch, live scope and
  strict limits, and transfers the resulting high into the child session.
  Open carries no new time. First Call and every later Call bracket their
  own matching Reply from before send through receipt.
* service_terminal2 takes launcher high, brackets the owner transaction
  through confirmation and returns the checked bracket with Reply.now =
  bracket.owner.high. Use a fresh owner response for every Reply including
  negative status. Independently check the child's enclosing bracket on
  delivery using its own history and authenticated epoch. Never substitute
  launcher time. retain2 takes launcher high advanced through closure,
  brackets the separate Retain proposal through confirmation and passes
  after to the next launcher operation. Recheck at every intervening cut.
  Missing confirmation or a late sample cannot roll back an actual commit
  or enable success. Keep negative reporting and containment rules on loss.

### Admission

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
directory for all its tools, including the held cwd before the first tool.
Only these complete ordered (effect, action) lists can accompany success.

| Operation | Required pairs | Placement |
| --- | --- | --- |
| Produce | (8,1) (9,2) (35,3) | Private_Copy before SOURCE, Sign_Storage before tool preparation, Detach_Production after confirmed detach and tool teardown, before Measure_Final |
| Verify | (42,2) (45,3) | After Candidate_Records 41, before first Candidate_Image tool, after confirmed Detach_Candidate before Candidate_Reopen 46 |
| Handoff | (49,4) (50,2) (53,3) (57,5) | After Candidate read and current at 49 before Copy read, before first Copy_Image tool, after confirmed Detach_Copy before Copy_Reopen 54, then Move after Seal_Set 56 before sync 58 |

For each row require the next exact pair and subject, live same boundary,
fresh pre-current and one authorized start under the cancellation barrier.
Observe the real mutation separately, validate its before/after delta,
sync and recheck current before advancing the authorized prefix. Never
spend a tool start on mkdir or a detach acknowledgement on removal.
Drain tool users, verify unmounted identity and remove only inventoried
scratch before work removal. Capture actual outcomes before any fallible
advance. Failure stops the effect, preserving the prefix, in-flight facts
and bounded containment separately. No positive chain from cleanup.
No discretionary delta or inference from timestamps.

### Profile 2 framing and exact byte accounting

All numbers count encoded bytes. Use the existing v1 field validators
including narrower semantic constraints. Let d be destination leaf byte
length (zero for Produce and Verify, 1..255 for Handoff) and a the asset
length (at most 9+128+17=154). From the v1 records,

```text
G = 2+5*16+3*32+4*16+4+d+1+8 = 255+d
M = 40, S = 3*16+4*(16+40) = 272
Dispatch = 57, Accepted = 57+16+1 = 74
Produced = 255+272+2*74+4*33 = 807
Verified = 255+807+272 = 1334
Approval = 80+4+a+40+16+4+d+48 = 192+a+d <= 601
Moved = 255+d+1334+Approval+272+198 <= 2915
Stat = 16+2+8+8+8+48+8 = 98
Binding = 64+32+255+1 = 352
Creation = 352+16+4+16+33 = 421
FilePin = 32+80+382+98+33+352+1 = 978
Dir = 519, File = 1399, Revision = 17+978 = 995
Material = 1+64+8+128+4+255+16+272 = 748
Snapshot = 255+d+1+748+98+2*519+4*1399 = 7736+d
Delta = 2+421+196 = 619
Parents = 197+619*count = 2054 / 1435 / 2673 in operation order
```

FD 5 retains one N length and 1..1048576 payload bytes. Before spawn
require matching installed profile, host code requirements and Issue.
Before Open require matching Bind, authenticated child confirmation
and pinned endpoint on both sides. Reject absent, mixed or stale profiles
before sending or accepting Open. The selected decoder is fixed before
reading bytes. Profile 2 Open, Calls 2–8 and Replies 130–137 replace
exactly the initial eight bytes NOKOIMA1 with NOKOIMA2. Check that magic
before any private v1 body validation. Preserve every remaining byte and
direction. A v1 Open fails at a profile 2 child and the converse fails at
a v1 child before any Call, Burn, submission or Move. Test both pairings,
wrong host profile with matching stream magic, and switches in flight.
Never retry with a different decoder. Only the Terminal Call uses

```text
"NOKOIMT2" N inner_length raw[inner_length] evidence
```

The inner bytes are one canonical v1 Approval_Call payload including
NOKOIMA1 without a transport length. Require 105..3020 bytes before
slicing, bounded also by remaining payload. Require approval_decode,
opcode 9, exact completion-selected size and exactly the evidence below.
Never dispatch embedded bytes to v1 service. Reject bare Terminal even on
failure. One sequence and one Reply. The Call header is 8+1+48+4+1=62,
Result prefix 7, each slot 1+16+1=18 plus 57 if dispatched and 74 if
accepted. Both slots are full for Produce success and empty for Verify
and Handoff success. Incomplete preserves actual legal flags.

| Completion | Inner maximum | Exact evidence | Maximum payload including 8+4 |
| --- | --- | --- | --- |
| Incomplete | 62+7+2*149=367 | empty | 379 |
| Candidate_Closed | 367+807=1174 | Parents + candidate Snapshot + three Revisions = 2054+7736+2985=12775 | 13961 |
| Observations_Complete | 105+1334=1439 | Parents = 1435 | 2886 |
| Handoff_Complete | 105+2915=3020 | Parents + sealed and durable Snapshots = 2673+2*(7736+d) <= 18655 | 21687 |

### Authenticated host value layout

Use a distinct bounded host value, no FD 5 upload. Grammar below uses
B(k) for one N followed by that many bytes, 1..k. A single Shared
prefix belongs to every Registration in the answer. Expand by position
only. Compare the full shared values to **each** independent original
before packing and after expansion at its consumer. No hash interning,
index lookup, optional duplicate, or replacement of a prior pin by R.

```text
Shared = B(524288) R B(262144) Policy H installed_policy_pin Stage
Registration = U(2) I epoch I channel I child I spawn_generation_id
               H argv_digest G Stat issue_parent B(65536) HostFields
HostFields = host lease launcher interpreter entry imports approved_code
             principal spawn_generation launcher_endpoint child_endpoint roots
             U argc argc * B(65536) argument
Answer2 = "NOKOIMH2" U operation I epoch Q now Shared Stat parent
          Registration(producer) continuation
Produce continuation = Baseline
Verify continuation = Registration(verifier) Produced Production
Handoff continuation = Registration(verifier) Produced Production
                       Registration(handoff) Verified Verification Approval
```

Each of the twelve named HostFields before argc is one B(65536) of
the complete canonical facility value in the independently installed
type for that position. Require injective encodings, exact decode and
re-encode, including ordered imports, all code identities and held/named
roots. Pin the facility schema independently before Issue. The nonzero
generation ID is an additional registered correlation value, never a
replacement for the full generation. Include argv[0] and all actual raw
words without NUL, argc 8/6/6 respectively. Require the exact command
and digest. The **whole** HostFields body including all counts must fit
65536. Reject unsupported facilities before launch, never truncate,
compress identities to fit or limit any existing Noko input. Authentication,
recipient and outstanding lookup correlation are supplied independently
by Live. Require authenticated bounded transport before allocating.
The last Registration is current. Each issue_parent equals the preceding
retained final P or the original Produce Issue stat. Answer parent equals
current issue_parent. Preserve separate original observations even when
equal. Validate operation order, common epoch, grants, full repeated
Produced inside Verified and every prior association.

```text
Stage <= 32+132+8+32+8*(259+1+1+2+8+32) = 2628
STAGE_METADATA_SIZE = 21+16+48+9*49+32 = 558
Baseline = 4*1040+2*48+558+9*49+17*(98+33) = 7482
Shared <= 4+524288+4+262144+32+2628 = 789100
Registration <= 1+4*16+32+255+d+98+4+65536 = 65990+d
Answer prefix <= 8+1+16+8+789100+98 = 789231
Produce <= 789231+65990+7482 = 862703
Verify <= 789231+2*65990+807+12775 = 934793
Handoff <= 934793+66245+1334+1435+601 = 1004408
```

Enforce those structural ceilings per arm and 1004408 total for Answer2.
These are allocation bounds even if inner validators admit fewer bytes.
Check actual sizes before addition,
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
  refresh a stat. Require candidate.parent at 39 and durable.parent at 59
  equal their own Parents.final. At 46 compare the current Verify view's
  parent to Verify.final without editing the Produce snapshot. Sealed.parent
  equals the prefix through 53 and Move.before, Move.after equals final.
  Forbid any further P mutation by that operation after 39, 46 or 59,
  including across freeze, service, Retain and finish. Only the next
  authorized operation may resume the table. No late work cleanup.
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
  predecessor and review rows. At service_terminal2 for Candidate_Closed it requires
  exactly effects 24, 25, 28 in revision slots 0..2. Compare all ten
  pairs of the three nonzero invocation IDs and its independently stored
  Dispatch IDs at 18 and 27 for inequality. Require exact Dispatch and
  Accepted matches to the slots and Produced, including both input lengths
  and digests, kinds and distinct submission IDs. Require Revision[1].pin.content
  equal the signed DMG input and Revision[2].pin equal the complete
  candidate.image.local_pin, including all stat, binding, ticket, zero tail
  and provenance fields. Check all three distinct digests and original
  operand associations under authenticated execution custody. Repeat
  against retained originals on downstream uses. Never infer execution
  from distinct IDs. Validate the exact table and snapshots for each
  positive arm. Require the launcher's fresh named and held P observations
  to match final before positive storage. The owner stores the complete
  value atomically
  **with** the provisional Terminal before positive acknowledgement. No
  detached attachment, later upload or reconstructing provenance after
  teardown. Preserve commit, owner confirmation and actual matching Reply
  delivery as distinct cuts. Check every echo including G and time.
  Incomplete permits no positive promotion. Compare only present failure
  facts with the corresponding history, preserving missing observations
  as missing and recording contradictions without erasing prior effects.
* Closure carries the original service observation plus a separate launcher
  observation after matched wait, reap and descendant finality. Each holds
  its actual registration and cut, held fstat(P) and independent no-follow
  named Stat, listing, route, custody and errors. Compare both full stats
  and exact expected listing at each cut against the authorized final
  revision under the original descriptor. At retain2 require the fresh
  post-wait pair, unchanged through commit, equal to the service pair and
  the owner's provisional final P. Missing, stale, failed or child-supplied
  observations veto promotion even after a positive Reply.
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

## Proposed residual partition for link L

Keep Q's 32 Defects bits (zero-based in published order), 20 payload
columns, separate presented/reference Frame and Fact, Time and all 75
controls. This is a proposed comparison dictionary, **not** a verdict.
Apply recursively to each occurrence on each side, including comparisons
to retained state. Keep raw values, provenance, position, multiplicity,
first differing cut and every failed primitive outside the projection.
A column compares the entire indicated typed tuple. Classify equal, absent
when required, or other. Multiple applicable differences set all their
bits. Never collapse unequal valid profile 2 operands because v1 agrees.

| Consumer and residual | Defects and payload column or independent sample |
| --- | --- |
| Issue, Bind, ask, answer, Open and every stream header | Wrong magic 0, direction 1, offset 2, profile/version 3, size/count/truncation 4, suffix 5. A switched magic also fails profile. Compare actual endpoint before claims. |
| Registration and echoed fields at every use | argv 6 (argv), interpreter/entry/imports/code 7 (launcher), principal 8 (principal), host/launcher 9 (launcher), spawn 10 (child), endpoint/channel 11 (child and Frame channel), roots 12 (roots), policy bytes and independent pin 13 (policy), R and hash 14 (request), operation 15 (issuance), Release 16 (grant issuer), forbidden nonzero fields/tails 17 (enclosing column), network 18 and deadline 19 (grant issuer). Preserve Frame grant, attempt, nonce and peer relations too. |
| Lease, epoch and fresh samples from Issue through finish | Compare lease binding in launcher, actual lease and epoch in live mask, epoch equality and each clock inequality in Time, changed deadline also 19. A stale or wrong lookup is a correlation failure even with equal ranks. |
| Stage and Baseline at inventory, answer, admission and locked comparisons | Root paths/IDs 12 (roots), pins, bundle rows, build and all Node stats 21 (stage), sealed bytes, creation rows and metadata 22 (stamps), including nested 21 for disagreement with actual stage. Before Issue failure prevents proposal, no synthetic Q step. |
| Parents at each mutation, service, answer, validation, closure and reinspection | P identity/route 12 (roots), all initial/before/after/final stats, subject, listing and chain adjacency 23 (set), creation stamp 22 (stamps), effect/action/order 25 (kind) plus effect relation where consumed, destination 28 (destination). A changed delta timestamp alone is 23. |
| Snapshot and views at freeze, service, retained use and physical reads | Origin G as above, boundary and location 25 (kind), origin registration (issuance), manifest 20 (manifest), version 21 (stage), asset spelling 23 (asset), provenance 22 (stamps), S, Material, full FilePin, Creation, directory and node state 23 (set), image digest 26 and length 27 (set), destination 28 (destination). A changed image stat generation alone is 23. |
| Revision slots, tool observation, Terminal and later ancestry | Each full pin as for Snapshot, invocation substitution or any five-way collision 24 (invocation), effect, slot or operand kind 25 (kind), predecessor or final-pin inequality 23 (set), input/output measurement 26/27 (set). Preserve independent held and returned measurements, execution and owner-record facts. |
| Handoff review, retention and launcher use | Keep reviewer 29, decision 30, verification 31 in like-named columns, nested fields as above. Preserve closure Evidence bits separately, including waited child, nonce, descendants, both EOFs and Received. |

At first read buffer structural differences as other bytes, wrong sequence
or both through service. OR correlation differences componentwise with
the fresh independent comparison. Retain registration fresh/retired and
B7/B8 ID correlations until their specified consumers. Scope failures
use denial, including clock veto. Use isolated site samples only for an
actual matching single primitive at its published site. Preserve known
failure, cleanup uncertain, unavailable, lost, partial, physical old/new,
occupied, unknown old/new and ambiguous store old/new at their actual
cuts. Keep actual effects and delivery suffixes, uncertainty, first errors,
hints and reason copies independent of priority. A missing predecessor
comes from Audit. A foreign contender leaves winner unchanged. Winning
stream mismatch fences. No pending success promotes before confirmation
and matching delivery, and no successor before confirmed clean Retain.

For each row require both directions of L for ordinary **and each single
guard deletion**, including simultaneous differences within one bit,
identical v1 projections, and inverse witnesses from real prefixes. If
a consumer does not read the proposed group, a deletion distinguishes
two grouped values, or an independent new action is required, that row
is open. Do not add a bit, treat a veto as a stutter or claim an existing
control proves a new guard.

### Separate open obligation for physical actions

In particular the work pair inside tool effects cannot be assumed to be
the tool start or an invisible state change. Require a separate small
Quint obligation for any such unmatched cut before implementation. Index
by operation and the fixed table prefix (0 through its row count), with
one pending pair, current right, actual old/new/occupied image, observation
and stopped flag. Bind to the actual enclosing E effect and Q flight.
Start empty at independent initial P. Only the next pair may consume a
fresh purpose-specific current once. A start leaves the prefix unchanged.
Physical completion records the actual image even on loss. Observation
checks that exact change, and only successful post-current advances once
and clears flight. Require new current for any next start. Reuse Q's
Move cuts exactly once. Failure, cancellation, restart or uncertain
observation clears rights, retains physical facts and forbids promotion.
No forward advance past an outstanding pair, no final success without
the full prefix, no mutation after the last cut. Containment cannot
complete a prefix. Prove composition at every interruptible cut including
tool failure after mkdir and loss after removal. Require reachable clean
paths, directed loss on both sides, simulation, exhaustive safety, isolated
guard removals for order, current, single spend, physical correlation,
post-check, freeze and stop, and separate native replay. Keep the same
bounds. Leave any other unmatched action for separately reviewed proof.
No change to E, Q, their trace lengths or published verdicts is implied.

## Review and acceptance

This proposes a data refinement under the [reviewed product and exact
factor](desktop-image-approval-protocol.md#exact-composition-and-scope-of-the-proof).
It has no existing protocol verdict. Before coding require independent
review of the profile, host contract, exact field dictionary and link L.
Q authoring approval supplies no Q safety result. Stateful exchange,
live operation tracking, host binding, engine adapters and production
wiring stay closed pending verified Q, reviewed L, discharge of unmatched
actions, external authentication, clock, storage and barrier evidence,
and the independent IO gate. Passive codecs confer no authority.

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
   The physical obligation above remains open. If a separate delivery,
   retry, persistence cut or independent authorization proves necessary,
   stop for reviewed Quint design, simulation, exhaustive safety, negative
   witnesses and subsequent production replay. A new exact algorithm needs
   a reviewed Lean theorem and completed proof before code.
4. Require independent byte vectors, unchanged v1 positives and negatives,
   cross-profile rejection, truncation at every byte, limits and overflow,
   each arm at its structural limit and one beyond, wrong epoch with
   increasing time, stale Answer, rollback before Open and first Reply,
   deadline equality at confirmation and delivery, each invocation collision,
   final-pin drift with equal content, post-wait-only P drift, every
   missing, extra or mistimed mutation, signed time extremes,
   nanosecond bounds, zero generation, all tails,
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
