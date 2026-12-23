# One workboard image

Designed against GraphQL baseline `a0aee8b1` and approved by design review.
This applies the three feature contracts together.

## Invariant and wire contract

Every representable board has one encoding. Decoding it under the required
authority recovers all durable fields in order and reconstructs the same
derived handover state. Re-encoding any accepted image returns identical
bytes. A successful edit preserves every unrelated field. A refusal leaves
the input and committed bytes intact. Uncertain publication is distinct.

Use eight ASCII magic bytes and little-endian integers. B is the unchanged
v1 body after magic, including version, counters, four counts and all rows.
H is the existing managed section with nonzero nonce[16], device and inode
(u64 each), u32 count and ordered length-prefixed canonical requests with
64-byte signatures. Only delegated requests carry a following nonzero u64
commit second. D means at least one such request.

| Magic | Exact body | Selection without external links |
| --- | --- | --- |
| NKWB0001 | B | Unbound |
| NKWB0002 | B H | Bound without D |
| NKWB0003 | B H | Bound with D |
| NKWB0005 | B H S | Sessions, either D value |
| NKWB0006 | B kind [H] [S] A | Attempts, including settled records |

Choose attempts first, then sessions, then the original v1–3 rule. The v6
u8 kind is 0 for B alone before A, 1 for H without D, 2 for H with D,
3 for H S without D and 4 for H S with D. Require exact agreement. In v5
derive D from the canonical requests. Never allow S without H.

* S is a nonzero u32 count through `MAX_SESSION`. Each entry is u32 length,
  canonical intent bytes, signature[64], nonzero u64 commit second and
  entry ID[32]. Parse and reserialize both signed record types exactly,
  enforce `MAX_REQUEST` and `MAX_HISTORY`, and recompute every session ID.
* A is a nonzero u32 count through `ta.MAX_ATTEMPTS` followed by complete
  `ta.wire_record` records in insertion order. Preserve every source, lease,
  verifier and receipt field. The attempt-only image stays B, zero kind,
  count and records after its new magic.
* For nonempty externals wrap the complete selected image exactly once.
  `NKWB0004` permits only tag 1, 2 or 3 for the corresponding v1–3 magic.
  `NKWB0007` permits only tag 5 or 6 for v5 or v6. Both bodies are u8 tag,
  u32 inner byte length, inner image including magic, u32 count in
  1..`MAX_ROWS`, then (u64 task, u8 kind, u32 length, target bytes) rows.
  Require existing tasks, valid kinds, bounded valid text and strict
  (task, kind, target bytes) order via `externals_valid`.

The tag selects one non-wrapper parser. Match the inner magic before
dispatch. Require exact inner and outer EOF. No recursion, probing, repair
or fallback. Reject unknown tags, duplicate sections and empty extensions.
The unpublished session and attempt v4 claims are historical only. There
is no migration reader for those drafts. The disjoint magic and kind cases,
positive counts and unique wrapper choice give the inverse writer directly.

Reject inputs over `MAX_IMAGE` (64 MiB) before allocation. For a wrapper
require at least 17 bytes of framing and an inner length of at least 56
and at most total minus 17 before slicing. Budget the suffix separately.
At each cursor check remaining bytes before subtraction, conversion or
slice. Check counts against both domain limits and remaining bytes divided
by minimum row size before reserve. Check text, list, enum and fixed-array
lengths in both directions. Sum exact sizes against remaining budget,
including all headers, counts, signatures and variable tails before output
allocation. Bound scratch per record, pre-reserve checked capacity for
the append-based wire walker, reject bad or short writes and require final
offset equality. Never publish a partial encoding.

## Authority and ownership

Public encode/decode allow only v1 and v4 over v1. Reject private state
even for kind 0, and inconsistent unbound histories before writing.
Private load matches every attempt source and bound H independently to the
opened parent directory device and inode before attaching transient identity
to an unbound board. Refuse foreign copies and release the candidate.
Keep descriptor, name, ACL and replacement checks. Preserve legacy graph
anomaly reads, same-topic parent and placement checks and refusal of edits
on corrupt graphs.

Replay H and S through `handover_validate` before `attempts_validate` so
managed membership is authoritative. Validate candidates before publication
without mutating borrowed input. Reject overlapping managed and numeric
attempt tasks, duplicate task or consumed identities, invalid source digests,
phase/status, generation, fence, verifier or receipt inconsistencies.
Keep source content and revision checks at claim time. A later task revision
is distinct from its source revision. Preserve signed owner, topic, head,
version, attempt, run root and generation checks. Resolve one binding,
lock run then board, recheck pinned binding and run facts under both.
Session requests remain pending intent for ordinary active assignments.
Delegation elsewhere on the board is valid.

Keep `Add_External` and the existing grant and duplicate rules. Guard
retitle, move, locate, unlocate and status on running attempts even with
no managed rows. Keep managed guards. Prevent edits invalidating settled
receipts. A changed edit advances version once. A duplicate or authenticated
receipt replay publishes nothing. Check exact retry before fresh version
checks, including original versus receipt revision, old fence, binding,
credential, payload and strict expiry. Preserve one settlement, Done,
cleared live verifier and the original receipt across unrelated writes.
Keep numeric board and text packet authorities separate.

Keep pure state and decisions in `workboard`, record semantics in
`taskattempt` and private bytes and IO in `workboard/store`. State owns
externals, attempts and handover including sessions. Deep-copy all retained
strings, copy inline records by value and preserve derived tables and pins.
Check every reserve and append, including base rows. In `ids.odin` use
checked cloning of both signed arrays with the existing entry constructors
because `handover_clone` ignores reserve failures. Free unattached entries
on failure. Transfer a complete validated candidate once, clear the moved
owner and release all partial state, scratch and replies with their owning
allocators. Include ordered external triples, signed history identities and
times, bound identity and complete attempt wire data in the state digest.
Keep signed content and source digest domains unchanged.

All writers reload under lock and use one codec and publication protocol.
Preserve the seven cuts, sync and rename, and full locked readback after
external edits. Pre-rename failure leaves old bytes. Uncertainty after rename
requires `Indeterminate` and fresh snapshot before retry. Lost output or
receipt allocation after commit cannot roll back publication.

## Implementation notes

The writer refuses what the private loader would refuse: an attempt on a
managed task returns `Managed_Task`, an unbound board with signed history is
`Corrupt`, and attempt and external tables are validated before any byte is
written. A signed assignment of a task that holds an attempt therefore fails
without publication. The codec also rejects a repeated source attempt or
source session across loaded records.

## Acceptance plan

Limit production edits under `odin/workboard` to `types.odin`, `apply.odin`,
`ids.odin`, `store/codec.odin` and `store/store_darwin.odin`. Annotate the
historical format claims in the external links, session handover request
and task claim and settlement designs with this final mapping. Change only
the expected magic literal to `NKWB0006` in `tests/task_attempts/process.py`.
Freeze every other existing test, fixture, assertion, route, proof and gate.

Add `odin/workboard/store/joint_state_test.odin` with `#+build darwin` and
`#+test` before `package store`. Use compact helpers and two `@(test)` cases.

* `joint_board_image_roundtrip` compares independent byte fixtures and real
  codecs for v1–3, all v4 tags, both v5 delegation cases and all five v6
  kinds, each new base with and without links. Check public privileges,
  byte equality, digest sensitivity and clone independence after releasing
  originals. On distinct tasks combine signed sessions, delegation, links
  and an unmanaged attempt. Alternate writers, reopen, heartbeat, settle,
  edit unrelated metadata and retry exactly once without another write.
* `joint_board_image_reject` exercises every proper prefix, trailing bytes,
  draft v4 bodies, swapped magic, tags and kinds, nested wrappers, empty,
  duplicate, unordered and dangling rows, boundary and overflowing sizes,
  damaged signatures, IDs, fences, receipts, foreign parents and managed
  overlap. Deny stale edits and changed retries. Inject allocation failures
  through clone, decode and encode. Compare prior bytes, version and state,
  check cleanup and prove restored success.

Riela verification owns foreground receipt and manifest checks, pinned
preflight, both memory-tracked modes (`none`, `speed`, exactly two named
tests each) and all 17 original serial targets. Require terminal status and
complete log path for each. Missing evidence leaves acceptance open.
Use isolated offline fixtures only. Independent Neon final review covers
the joint invariant, board/work links and filters, mesh, session reports,
events and delivery, claims and settlement, GraphQL endpoint, handover,
release and native CLI journeys, including hardcoded answers and readability.

Existing Lean decisions and bounded Quint replays do not prove the combined
codec, allocator behavior or crash durability. Native evidence is required.
Older readers cannot open new formats. No delegated session binding,
cross-store atomic commit, sink delivery or remote execution is added.
The packet model, historical snapshot and fault-injection gaps recorded in
the settlement design remain open. No verification result is claimed here.
