# Desktop image creation evidence across processes

Design against `0acf7c8a63e0f8b52801da027b14349c774ccfab` for the
`desktop-release` finding in gap-product-parity66.json. This is an open
integration prerequisite. No host capability or release verdict is claimed.

**Invariant.** Every accepted local set observation uses the original
owner's immutable evidence for exactly that creation and authorized revision,
under one continuous lease. The producer, fresh verifier, handoff child and
waiting launcher compare the same independent stage and policy. Only the
destination name can change at the exclusive move. Losing any link permanently
disqualifies this journey, even if all portable bytes still match.

[Approval records](../../odin/desktopimage/native/approval_records_darwin.odin)
project a set to device/inode, file measurements and ordered tag/digest pairs.
Two nodes differing only in generation or birth have the same projection.
[Metadata comparison](../../odin/desktopimage/native/held_metadata_darwin.odin)
distinguishes them. No decoder can invert that projection. Also
`approval_project` requires two independent hashes and a complete stage.
Keep [approval](desktop-image-approval.md), all v1 codecs, zero fields,
bounds, opcodes, sequencing, command checks, engine callbacks and receipt
formats unchanged. No new bytes on FD 5, ancillary handles, public switches,
set members or hidden sidecars. Preserve delivery, dry packaging, legacy
rendering, installer and downstream verification boundaries.

## Source of trust and custody

Use the [approval host's](desktop-image-approval.md) independently installed
mutually authenticated instance facility. Extend its **required external
contract** with a private synchronous evidence service. A concrete placement
is an operator-managed Darwin service with a pinned Mach service identity,
OS-supplied audit tokens checked against installed code requirements and
process generations in both directions, and a protected per-launch session.
The foreground launcher's pinned Odin bridge is the sole set creator for
Noko-owned slots. The service routes creation rendezvous only to that live
bridge and retains its results under the owner's exclusive lease. The child
requests the next permitted action, never supplies evidence to store.
Serialize the bridge's descriptor work with child effects. While servicing a
request the child is stopped at that synchronous boundary, the launcher
continues bounded supervision and drains, and the creator checks current
directly with the owner without reentering the child's outstanding FD 5 call.
No recursive lock acquisition or unsupervised worker. Deny if this arrangement
cannot preserve exclusive writer custody and cancellation.

The service selects the one outstanding registration by the authenticated
running instance and actual endpoint. Before accepting Open authenticate the
owner independently, match the pinned launcher including interpreter, entry,
imports and invocation, registered child code and spawn generation, both
endpoint owners, exact inherited socket and argv hash. Bind every delivery
to host/clock epoch, lease, principal, launcher, child ID and generation,
channel, operation, complete issued Engine_Grant including zero fields,
request and policy hashes, root identities and absolute names, and the
current ordered effect. Use the owner's own registration for selection and
compare claims only afterwards. Require fresh, single-use, ordered responses
bound to the particular outstanding call, with bounded authenticated framing,
no concurrent requests, forwarding, wrap, unsolicited data or extra fields.
No generic lookup by nonce, path or digest. A Mach name or audit token alone
cannot prove endpoint custody. Missing independent launch/endpoint binding,
ambiguous peer, unsupported host, stale response or uncertain delivery fences
the journey. No reliance on same uid, PID, socketpair credentials, environment,
cwd, inherited secret, child-provided handle, file, stdout or test principal.

Keep the original foreground OfflineRun lock and separate private release
parent lock from admission through review, launcher finish and containment.
Keep pinned absolute no-follow routes, held originals, exclusive host, roots,
export and toolchain custody throughout. Use only the approved descriptor
mapping, including 4 for the parent and 5 for approval. Only Produce inherits
3 and 6. Verify and Handoff keep both closed. The host facility is separate
from inherited descriptors and unavailable to tools. Require the same euid
and private root checks on both sides. Enforce current authorization at the
actual start with the owner's cancellation barrier, before and after IO,
through waits and long reads, before use and disclosure. Preserve bracketed
nondecreasing RAW samples, both strict deadlines, all budgets and revocation.
A fresh grant covers historical evidence after the old grant expires. It
cannot extend the overall deadline or restore custody.

## Freeze before issue

* Follow the approved build, stage and inspect sequence including separate
  export and artwork approval. With metadata owner bound, the launcher calls
  [local.inspect_staged](../../odin/desktopdelivery/local/stage_darwin.odin)
  on the returned Bundle_Pin. Require clean Allow and agreement with actual
  build and inspect results. Retain build and bundle generations and raw
  digests separately from the Darwin tree. Freeze the actual dd.Bundle
  including build_digest, version bytes, build_number, tree_digest and all
  eight ordered names, kinds, roles, modes, lengths and digests. The command
  summary omits rows. Never reconstruct them from Open or build.record.
* Retain the original named 0400 stage-metadata generation file identity and
  exact bytes, workspace/store, boxes, records, images and nine node identities
  and sealed stamps from trusted staging. Require the existing exact layout,
  magic, checksum, workspace, full pin, device and valid nonempty creation
  checks. Compare held and named originals through every boundary, including
  before first consumption, across child exits and review and before finish.
  Keep private decoding inside deliverylocal. The optional evidence path of
  inspect alone is insufficient. The opaque continuity witness in
  [image copy](desktop-image-copy.md) and an independent launcher baseline
  spanning staging to the first locked read are still required. HEAD does
  not export that witness. Refuse a rewritten store even with equal rows.
* The owner freezes canonical R from those facts and independently reviewed
  export, paths, vectors, components, revisions, snapshots, artwork, floor,
  number, target, signing intent, asset, permissions and deadline. Retain its
  exact bytes and SHA-256. Retain exact Policy bytes and the separately
  installed policy digest. Check the digest against both Policy and R.policy.
  Recheck installation, tool identities, timeouts, keychain custody, signer,
  team, identifiers, entitlements, ticket layout and inert reference mapping
  at use. A rotated policy requires a different journey.
* Deliver the original independent stage value and both pins directly from
  this immutable owner entry to each registered instance, including the
  launcher. Compare exact owner R and Policy bytes with Open, canonical
  decoding and full registration before calling
  `approval_project(open, owner.request, owner.policy, &owner.stage, command, decision)`.
  Require full stage equality, command authority and tool policy validation.
  Use the retained stage for Engine_Input. Only Produce uses
  `approval_source_expected` and the two consumed, locked
  `local.read_release_source` calls at Build_Argv and Source_Recheck with
  original witness and full byte comparisons. Never nest work_lock during
  current. Keep the approved [copy](desktop-image-copy.md) checks before
  any scratch creation. Other operations have nil source. Recheck the same
  owner baseline before any forward effect. No stage access via invented FDs.

## Private typed boundary

Proposed Darwin-only, package-private declarations in `imagenative`. These
describe the internal validated view, never native struct serialization.
Keep the existing imports of desktopimage, desktopdelivery and deliverylocal
as local. No reverse import, public pin constructor, test backend or change
to the portable contract. Compose only in the closed command and launcher
bridge. Owner_Session is an opaque, noncopyable live host binding established
by the independent facility. No caller-set authenticated bit.

```odin
Set_Slot :: enum u8 { Invalid, Root, Image, Checksum, Manifest, Casks, Cask }
Set_Origin :: enum u8 { Invalid, Candidate, Destination }
Creation_Row :: struct {
    policy: Held_Metadata_Policy,
    creation: Held_Metadata_Pin,
    directory: Held_File_Stamp,
    tool_origin: Held_Metadata_Identity,
    revision: Held_File_Pin,
}
Creation_Set :: struct {
    origin: Set_Origin,
    issuer: Engine_Grant,
    channel, child: dd.ID,
    set: Engine_Set,
    rows: [Set_Slot]Creation_Row,
}
Owner_View :: struct {
    request, policy, argv: dd.Digest,
    request_bytes, policy_bytes: []u8,
    stage: dd.Bundle,
    channel, child: dd.ID,
    grant: Engine_Grant,
    produced: Approval_Produced,
    verified: Approval_Verified,
    approval: Engine_Approval,
    candidate: Creation_Set,
}
evidence_bind :: proc(s: ^Owner_Session, a: mem.Allocator) -> (^Owner_View, Engine_Outcome)
evidence_create :: proc(s: ^Owner_Session, b: Engine_Boundary, slot: Set_Slot) -> (Held_Metadata_Pin, Engine_Outcome)
evidence_image :: proc(s: ^Owner_Session, b: Engine_Boundary) -> (Held_Metadata_Identity, Engine_Outcome)
evidence_revision :: proc(s: ^Owner_Session, b: Engine_Boundary, slot: Set_Slot) -> (Creation_Row, Engine_Outcome)
evidence_set :: proc(s: ^Owner_Session, b: Engine_Boundary, at: Engine_Files_At) -> (^Creation_Set, Engine_Outcome)
evidence_finish :: proc(s: ^Owner_Session, moved: ^Engine_Moved) -> (^Creation_Set, Engine_Outcome)
evidence_close :: proc(s: ^Owner_Session) -> Engine_Outcome
```

Bind once per process operation. The launcher retains its own Handoff
binding through finish. Return immutable session borrows only on explicit
Complete with both errors None. Never accept a caller-built view. Every
operation rechecks the session registration and exact permitted boundary.
The owner indexes each immutable version by the full registration above,
originating grant, creator instance, child, channel, effect, origin, slot and
revision, keeping those associations outside the value view. Consumer and
originating grants differ. Compare both against the retained chain. A
projection without its authenticated association has no use.

Bind exposes only completed predecessors. Produce has none, Verify has
Produced and candidate, Handoff adds Verified and Approval. Launcher finish
also requires exact clean Moved and destination via a separate finish
lookup, never mutation of the original view. Zero all unused fields.
For current work the owner holds partial creations separately. Create returns
only the next original captured value. Set returns only an exact complete
snapshot for the read phase, including a distinct three-file copy snapshot
before Cask. Finish returns only the retained destination after independent
wait. No setter or arbitrary pin submission. The service must deliver bounded
lossless typed values, including signed seconds and nanoseconds at native
precision, checked widths, exact counts and canonical zero tails. Reject
unknown tags, duplicates, truncation, suffixes, out-of-range nanoseconds,
lossy conversions and missing fields. Reuse approval codecs for their
records. Service representation and transport remain external review work.

## Creation and revision rules

The launcher derives each path from its own registration. Let P be the held
release parent, T the captured set directory, A the exact approved versioned
DMG basename. Use the following order for projection. The proposed private
manifest leaf is `manifest.bin`, fixed before issue for all participants.
Require exact spelling, component limits and disjoint approved destination.

| Slot | Binding root | Immediate parent | Original relative slot | Kind |
| --- | --- | --- | --- | --- |
| Root | P | P | `candidate-<attempt>` or `copy-<attempt>` with lowercase hex ID | Directory |
| Image | T | T | A | File |
| Checksum | T | T | A followed by `.sha256` | File |
| Manifest | T | T | `manifest.bin` | File |
| Casks | T | T | `Casks` | Directory |
| Cask | T | Casks | `Casks/noko-app.rb` | File |

For each Noko creation the bridge itself calls
`held_metadata_capture_create(root_fd, parent_fd, scope, custody)` at the
existing authorized effect, with exact run, attempt, request, root, parent,
slot and kind. Capture candidate Root at the original source-copy creation,
never again at close. Capture checksum and manifest at their writes. Capture
copy Root and three fresh files in table order at Copy_Records, then Casks and Cask only at
Cask. Require exclusive creation, empty 0700 directories or empty single-link
0600 files before any write, chmod or child, original route, sibling, ACL,
flags, volume, owner and named/held checks. Store fd and complete pin before
further fallible work, commit once under the owner before returning, then
let the child open only that exact edge under 4 and compare before mutation.
The bridge retains custody, never passes fd numbers as evidence. Keep
scratch and SOURCE pins under their existing separate contracts. Only
Produce at Private_Copy can create candidate Root. Verify and launcher
finish have no create rights. Never dispatch evidence_create for the
candidate Image.

Store the entire zero-padded Held_Metadata_Binding, identity including
zero-extended device, inode, exact u32 st_gen and both st_birthtimespec
components, and packed stamp. Preserve observed zero generation exactly,
never as a wildcard. Require valid tag 1 with zero digest for proven absence
or tag 2 with original nonzero provenance digest. Keep independent stable
directory stats excluding atime and exact child tables with the owner.
Use the stable fields of Held_File_Stamp for directory only, including
identity, mode, ownership, size, links, times and flags. Compare fields
individually. For files independently compare expected bytes or streamed measurements
from the authorized write or invocation, then freeze the full Held_File_Pin
including binding, leaf, parent, content, stat, provenance and no ticket.
Directory revision fields and unused rows are zero. Keep each old version.
Allow only specified write, chmod, child and rename stat deltas at their
own boundaries. Never update a creation pin from a revision.

At the end of each permitted mutation, before yielding the writer,
evidence_revision lets the bridge measure the retained original handle
against the named route and the previously captured identity. Check the
mutation against the engine's write intent, independently derived checksum
and cask, canonical validated manifest or prior verified copy input as
applicable. Freeze only after sync and independent readback. Keep the
bridge's observation separate from the child's required reads and engine
comparisons. A later call at a read boundary returns only the frozen row.
No late first measurement, second commit or advancing from an observed
Engine_Set. Close writer handles before seal and move as required.

**Tool-created candidate image.** Preserve [tool execution](desktop-image-tool-execution.md).
hdiutil requires an absent sibling. Never precreate it, turn a tool result
into a creator assertion, or copy it over a new inode to evade continuity.
For this slot only require independent host observation of the actual create
and any authorized replacement during the bound tool invocation. One possible
source is an operator-provisioned trusted filesystem monitor recording kernel
object identity, generation, birth and exact parent/name at creation and
tracking the same object through close and any rename under exclusive
invocation custody. Require lossless coverage including temporary origins,
actual writer and invocation linkage, no dropped events and an owner barrier
before accepting output. A pathname event followed by stat is insufficient.
Only evidence_image at Produce Create_Dmg, Sign_Dmg or Dmg_Staple can
obtain that invocation's original identity from the owner. Retain it in
tool_origin, zero elsewhere. Require continuous observation from the
creation event to acquisition of the bridge's independent handle, including
identity equality before the first revision read. This facility is
**unprovided**. No claim that ordinary Darwin notifications
supply it. Deny if it cannot establish the binding.

Keep the tool exception strictly Absence_Only with nil creation pointer,
zero creation field and independent full identity from that owner event
compared separately to the retained revision stat and each live stat.
Require proven absence at first authorized output observation and every
subsequent check. Project only that proven absence to stamp 1. It is never
a synthetic Held_Metadata_Pin. Reject stamped opaque output. Preserve each
invocation's original identity and measurements through create, sign,
submission, staple and final checks. In-place mutation keeps identity.
An authorized replacement requires its own original event before use.
No absence fallback for a missing creator pin anywhere else, including
the copied DMG. If full creation evidence beyond this reviewed absence
exception is required by the host, refuse until supplied.

## Read and promotion boundaries

1. Before consume compare all required prior records, full tables, owner
   inputs and exact projections. Require Engine_Set identities, limits,
   distinctness and volumes, each file length and hash, the four candidate
   or six destination stamps in table order, nested grants, both dispatches
   and Accepted receipts, and exact review binding. Candidate Casks and Cask
   are zero. Explicitly compare retained approval records with Open and
   Terminal where applicable. Keep validate_produced, validate_verified and
   validate_approval in engine order and the original one-use consume.
2. At Candidate_Close read Candidate after scratch removal and sync. Retain
   Produced only after terminal agreement, clean EOF, streams, close, zero
   exit, exact wait, reap and no descendants. Fresh Verify uses the original
   Produce table at Candidate_Records and Candidate_Reopen, verifies the
   actual mounted subject and detach and promotes Verified only on the same
   clean conditions. No new pins. Require the separate live reviewer.
3. Handoff reads Candidate first at Copy_Records before any creation, then
   Copy there and at Copy_Reopen. Require distinct nodes, equal content,
   fresh destination pins, independent mounted verification and detach.
   Read Copy_With_Cask at Cask and Sealed at Seal_Set. Freeze all six before
   Move. Keep exclusive same-volume rename to the approved absent leaf,
   parent sync and Durable at Durable_Reopen. Only Root changes its named
   edge under P. Compare that new edge separately to the approved move and
   original Root identity and binding. Descendant slots and parents stay
   identical, file `moved` stays false. Never rebind to the destination name.
4. After clean Handoff exit the launcher alone uses original input and
   retained Moved in engine_finish. Its validate_moved and waited require
   the exact issuance, child and nonce. Its reinspect independently opens
   under its own P with evidence_finish, repeats all six comparisons and
   returns fresh Engine_Records. Preserve engine_reinspect_records, current,
   irrevocable single reservation and final private release checks. No child
   receipt, publication, restart adoption or implicit installation.

At every read and before reuse bracket exact listings, no-follow named and
held stats, ancestry and metadata. Compare directories with
held_metadata_reobserve and held_metadata_compare under original scope.
Use observe_held_file with independent full revision expectation, original
creation pointer for Creation_Pin, exact policy, euid, approved mode and
role limit, No_Ticket and No_Value. Stream image with retain false. Preserve
checked offsets, exact EOF, rereads, flags, ACL, aliases, xattrs, link and
sibling rules. Rederive checksum, manifest and cask from independent inputs.
Keep engine_records and engine_compare. Never return cached readings.
Refuse any other operation, phase, caller, slot, namespace or missing input
before dependent work. Read-only comparison cannot authorize any effect.

## Ownership and failure

One stable session per operation owns its allocations with the explicit
allocator, including deep copies of escaping strings, exact frame buffers,
stage version, responses, projections and callback records. Keep the
projection address stable for approval_source_expected. Clone write_record
borrows before callback return. Keep every returned record buffer immutable
through engine return, launcher input through finish, and original owner
history beyond session close. No borrowed descriptor, temporary allocator,
wire pointer or callback context crosses process or owner lifetime. Check
allocation, reserve, length and offset before use. Move owners once and
clear sources. Destroy partial and complete sources, observations and trees
with their original destroy operations. Stop, drain and join before freeing
callback data. Close owned handles once, workspace before metadata owner,
never unlock inherited descriptions. Close tolerates partial or cleared
state. Check every sync, close and release before success, including final
session teardown. Preserve first primary and first cleanup separately.

Return empty on failure. Preserve Authority, Pin, Identity, Metadata,
Membership, Bounds, Stale, cancellation and timeout distinctions and the
[copy error mapping](desktop-image-copy.md). Retain Failed for known IO or
allocation failure and Unknown for possible effects, lost acknowledgement,
uncertain cleanup or move. Preserve engine_stop and recovery even after
containment. Track owned subsets before any complete set exists. On
entry_may_exist without a pin fence the entry. Remove only proven owned
scratch in reverse order under intact custody with exact rechecks and sync.
Never delete an occupant or uncertain tree. Preserve owned child containment,
device-specific detach and reconciliation. Keep protected evidence,
abandonment and non-reuse tombstones across restart. No live permission
survives loss, expiry, restart or teardown. No retry or second reservation.

## Evidence required before acceptance

The pending exchange proposal is context only. Preserve its independent
review requirement and every existing approval and desktopimage obligation,
bound, negative control and production replay. The new stateful part is
the creator rendezvous and promotion across processes. Before implementing
it require a reviewed Quint refinement composed with the exchange, or a
separate machine with checked correspondence at each shared edge.

* Model two competing instances and attempts, candidate and destination,
  one distinguished slot versus its siblings with explicit completeness,
  original versus substituted stage, policy, identity and revision, and
  independent live lease and uncertain history. Cover authorize, exclusive
  create or tool event, retain, acknowledge, first use, revision freeze,
  clean-exit promotion, read, move, durable reopen, wait, reinspect,
  reservation, disclosure and containment. Split possible creation from
  durable retention and reply. Race cancellation, expiry, peer loss,
  duplicate delivery and restart on both sides of each cut.
* Check separately that use implies a unique prior matching committed
  origin under current authority, no partial or unclean promotion, immutable
  stage and policy, no cross-slot or cross-issuance substitution, no move
  rebinding, no receipt without clean post-exit equality and no recovery
  to forward work after uncertainty. Require reachable complete success,
  directed failures, simulation, exhaustive safety, a reachable violating
  trace for removing each guard and separate replay through production
  boundaries. Justify any slot reduction against all concrete rows and
  preserve existing exchange controls. Host authentication, truthful events,
  serialization and durable nonrollback remain independent assumptions.
  Direct field comparisons and existing hashes introduce no new exact
  algorithm or Lean obligation.
* Use an independent test consumer with its own raw stat, metadata, listing,
  bytes and projection oracle. Start from a passing isolated fixture per
  boundary. Change only generation, birth seconds or birth nanoseconds for
  each slot while keeping all v1 bytes identical. Independently change
  retained and observed sides. Swap root, parent, kind, spelling, issuance,
  channel, principal, epoch, attempt, nonce, policy pin, stage row, raw pin
  versus tree, metadata generation and store. Include a self-consistent
  substituted Open, missing originals, same-byte replacement, in-place
  rewrite, stale response, tool event loss, stamped tool output and an
  absent-stamp downgrade. Exercise Verify, Handoff before copy, sealed and
  durable reads and launcher-only after-exit substitution independently.
* Assert exact rejection boundary and errors, zero subsequent forward calls,
  no reservation or receipt on failed reinspection, unchanged sentinels and
  no leaks. Kill each comparison mutant independently. Exercise lost replies,
  partial creates, occupied move, surviving child, close and sync faults and
  each allocation failure. Preserve both real Darwin metadata populations,
  independent offline readers, source mode refusals, relocation journeys,
  package/importer, dependency, safety, sanitizer, formal, replay, mutation
  and final integration gates. Require complete logs, exit statuses and
  independent review of the checked commit. Fixtures cannot confer authority.

Still external are the authenticated host and endpoints, protected store,
actual creation observation capability, cancellation barriers, approved
export, artwork, toolchain, policy, operator and reviewer decisions and live
Apple evidence. The launcher, service, command, native effects and proof
integration remain open. No implementation, model execution, build or test
was performed for this design.
