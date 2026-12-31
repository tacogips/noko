# Read-only observation of a held desktop image set

**Invariant.** Under uninterrupted exclusive custody, return one immutable view of exactly the independently pinned local revision at the requested name. Every byte, edge, identity and metadata observation must agree through final reinspection and successful release of temporary resources. Either failure field denies the entire result. No observation establishes custody, freshness of issuance, durability or permission.

This is only `independentNext[1]` of the incoming gap-product-parity66 report. Implement later in Darwin-only files in `odin/desktopimage/native`, package `imagenative`, with package-private declarations. Keep the existing import direction to desktopimage (di), desktopdelivery (dd) and the existing base/core facilities. No new package, engine change, command, selectable backend or external dependency. Follow [metadata](desktop-image-metadata.md), [copy](desktop-image-copy.md), [tool execution](desktop-image-tool-execution.md), [approval](desktop-image-approval.md) and [release](desktop-release-image.md).

## Proposed local API

All declarations below are private. The fixed arrays are local value storage. They have no wire representation. Use the existing private Held_File_Stamp for directory stats too.

```odin
Held_Set_Material :: struct {
    at: Engine_Files_At,
    run, attempt: dd.ID,
    request: dd.Digest,
    uid: posix.uid_t,
    version: [dd.MAX_VERSION_BYTES]u8,
    version_len: int,
    destination: [255]u8,
    destination_len: int,
    parent: dd.Root_ID,
    expected: Engine_Set,
}
Held_Set_Directory :: struct {
    stat: Held_File_Stamp,
    creation: Held_Metadata_Pin,
}
Held_Set_File :: struct {
    local_pin: Held_File_Pin,
    creation: Held_Metadata_Pin,
}
Held_Set_Evidence :: struct {
    material: Held_Set_Material,
    parent_stat: Held_File_Stamp,
    root, casks: Held_Set_Directory,
    image, checksum, manifest, cask: Held_Set_File,
}
Held_Set_Owner :: struct {
    set: Engine_Set,
    checksum, manifest, cask: Held_File_Observation,
}
Held_Set_Failure :: struct { primary, cleanup: dd.Error }

observe_held_set :: proc(
    parent_fd, root_fd: posix.FD,
    material: ^Held_Set_Material, evidence: ^Held_Set_Evidence,
    allocator: mem.Allocator,
) -> (Held_Set_Owner, Held_Set_Failure)
held_set_records :: proc(owner: ^Held_Set_Owner) -> (Engine_Records, dd.Error)
destroy_held_set :: proc(owner: ^Held_Set_Owner) -> dd.Error
```

The trusted caller supplies the intended operation material separately from the retained evidence for that exact operation. The evidence owner binds the revision to its original issuance and exact authorized read location before the call. Never relabel evidence in the reader. For example, Verify uses the unchanged Produce candidate pins. Handoff's candidate check also uses those pins. A copy has its own creator pins. The caller must have checked the grant, nonce, role, policy, deadlines, lease, ancestors above the parent and disjointness from all other held trees. It keeps both borrowed directories live, stable and exclusively controlled through return, without close, reuse, concurrent mutation or allocator reentry into the owner. No path lookup above the supplied parent. The caller remains responsible for the release parent's own named route and provenance under its original host policy. No invented creation slot for that anchor.

Snapshot both inputs by value before any fallible work after nil checks. Require exact agreement of the two material values, including all unused storage. Validate the frozen inputs and use only those values. Compare both originals field for field with their respective snapshots after any external allocation or helper that can call out, between passes and after final cleanup before publication. Include all pin fields, backing bytes and unused slots. Do not compare struct padding. A changed input denies even if both inputs now agree. No pointer into caller text, scratch or temporary storage survives. These checks assume synchronous custody and cannot make racing writes safe.

## Names, shape and bounds

Reject nil inputs, missing allocator procedure, negative or identical descriptors, unknown locations, zero run, attempt or request, wrong euid, invalid IDs and inconsistent pins. Check lengths before slicing, zero unused tails, forbid embedded NUL, and validate the exact version with dd.short_version. Derive asset A as `noko-app-{version}-darwin-arm64.dmg` within di.IMAGE_ASSET_MAX_BYTES. Use fixed checked buffers and NUL-terminated components of 1..255 bytes. Reject slash, dot and dot-dot as components. Use the original version spelling. T denotes the full lowercase hex attempt.

| Engine_Files_At | Exact current root leaf below parent | Root creation slot | Shape |
| --- | --- | --- | --- |
| Candidate | candidate-T | candidate-T | three |
| Copy | copy-T | copy-T | three |
| Copy_With_Cask | copy-T | copy-T | four |
| Sealed | copy-T | copy-T | four |
| Durable | independently approved destination leaf | copy-T | four |

Only Durable supplies destination bytes. Apply the Manifest_Destination leaf rules and require the same approved parent and disjoint destination, never a candidate, copy or work slot. For other rows require zero destination storage and length. Post-exit observation would use Durable with independently reopened handles. Neither Sealed nor Durable proves that an earlier action happened.

* Three means exactly regular A, A plus ENGINE_CHECKSUM_SUFFIX (`.sha256`), and ENGINE_MANIFEST_NAME (`image.record`). Both cask IDs, the entire cask file, all corresponding evidence and retained cask storage must be zero. Even an empty Casks directory fails.
* Four adds exactly directory `Casks` containing only regular `noko-app.rb`, together ENGINE_CASK_PATH. No flat path lookup, extra dotfiles, metadata records, SOURCE, work products, aliases or ignored entries. The release parent can have unrelated siblings. Check its exact root edge and uniqueness without imposing set membership on those siblings.
* Require engine_set_valid(expected, with_cask), expected.parent equal to material.parent and every active ID nonzero, pairwise distinct and on that device. Keep engine_file's positive signed length and nonzero digest. Cap DMG at min(u64(max(i64)), HELD_SHA256_MAX_BYTES), checksum at u64(size_of(di.Image_Checksum)), manifest at di.IMAGE_MANIFEST_MAX_BYTES and cask at dd.MAX_RECORD_BYTES. Preserve the held reader's additional retention and conversion limits. Never apply a retained executable limit to the streamed DMG. Check both expected and actual sizes before allocation or narrowing.
* Require exact private euid ownership, 0700 directories including parent and 0600 regular files, no special bits, zero flags and one link per file. These are the proposed private final set modes. A tool output outside this profile fails closed pending reviewed policy. Never chmod it here. Compare gid and directory link counts to the independent stable stats. Require directory type on all directory descriptors.

## Independent pins and observations

Bind scope run, attempt and request from frozen material. For the set root use release parent as both scope root and immediate parent, Directory and the creation slot above, preserving it through authorized rename. For all descendants use the set root ID as scope root, full case-sensitive relative slot and actual immediate parent ID. Only the nested cask uses casks_dir as parent. Casks is Directory and other descendants are File. The root's current edge is checked separately. A renamed root does not move a file relative to its own parent.

Require exact Held_Metadata_Pin binding, identity (device/inode, generation and birth timespec) and complete valid stamp for every witnessed node, even a witnessed absence. Match each to the independently supplied current stat or full local pin and the expected Engine_Set role. Never treat zero generation alone as a missing pin or fill a field from disk. Preserve creation identity and stamp across changes. Directory stats must describe the authorized current revision. Only the external owner can establish permitted parent/root deltas for child creation or rename under the existing rules. Never ignore ctime or accept a new baseline during a read.

The sole unwitnessed output here is the tool-created Candidate DMG under the tool design. Require zero creation field there, explicit Absence_Only with nil creation pointer and HELD_METADATA_ABSENT in its independently retained full revision pin and actual observation. Still require full binding, generation, birth, stat, leaf, length and digest. All other active nodes use Creation_Pin, including the copied DMG. Never select absence because a pin was missing. No ticket on any node. Use No_Ticket, No_Value and zero ancillary fields. Require held_metadata_reobserve and held_metadata_compare for directories with creation evidence and the existing held-file path for files. Preserve the ACL, dual xattr listing, compression, provenance and cleanup checks. Reject unknown metadata and inconsistent observations. Do not capture, refresh, strip or write metadata.

1. Compare parent and root fstat to frozen stats with held_file_stat. For root and every child require no-follow named stat, held stat and named stat again, exact directory entry bytes and inode, same device and matching immediate parent before and after. Compare every Held_File_Stamp field, excluding only atime as in held_file_stamp. Bracket directory metadata and enumeration with these checks. Keep the parent stable throughout.
2. Enumerate via an independently opened dot descriptor as in held_file_exact_entry. Never share the borrowed directory offset via dup. Check dirent lengths, termination, embedded NUL, exact spelling, inode, duplicate slots and EOF versus errno. Skip only actual dot and dot-dot. Use fixed seen bits and require all expected entries exactly once in any order. Check the parent for alternate names of the root inode too. Precheck types before open. Open only expected components relative to their held parent, read-only, NOFOLLOW, NONBLOCK, CLOEXEC and DIRECTORY for Casks. Reject links, devices, sockets, pipes, volume changes and named/held disagreement. Keep all owned child descriptors live through the final walk.
3. In image, checksum, manifest, optional cask order call observe_held_file with the actual parent and held child, exact leaf, trusted uid, mode, role limit, scope and policy above, moved false and expected **full Held_File_Pin**. No nil or content-only expectation. Require the complete returned pin equal to the original, including zero-padded leaf, parent, identity, stat, binding, provenance, ticket fields and content. Stream the DMG with retain false and require nil bytes. Retain only the exact bounded sidecar allocations. Preserve the existing 64 KiB positional SHA-256 loop, EINTR retry, progress on positive short reads, refusal of premature EOF and final one-byte EOF probe. No mmap or whole-image buffer.
4. Construct a fresh Engine_Set from observed IDs and measurements. Compare the whole value to expected. Build a borrowed Engine_Records view and require engine_records(view, with_cask) success, including hashes of retained bytes. Compare checksum bytes to di.image_checksum(version, A, observed image measurement) through its exact size including LF. The external manifest digest and cask digest must already be pinned. This reader establishes byte correspondence. Keep semantic manifest verification, independent submissions, fresh observations, cask derivation and engine_reinspect_records with their existing consumers. An independently pinned but semantically bad record can pass byte comparison and must still fail its semantic gate.
5. Repeat the entire inspection against the original frozen evidence on the held descriptors, including positional hashing with retain false for all files. Recheck every directory listing, metadata, named and held edge and stable stat after the last read, ending at the supplied parent. Recheck retained bytes against the frozen measurements and engine_records after temporary cleanup. No first-pass measurement becomes an expectation. This bounds storage independently of image length and catches drift in an earlier member while reading a later one. The lease remains necessary through use.

## Ownership and failures

Use one local zeroed owner. Register each successful acquisition before the next fallible operation. Move observations into their fixed slots and clear sources. Check every allocation. A successful fdopendir transfers ownership to closedir, otherwise close the listing fd. Close each owned descriptor once in reverse order, including on denial. Preserve borrowed descriptors and offsets. Check closes explicitly before return, never retry an ambiguous close or change a named result in defer.

Use dd.Error.None in both fields only on success and require a valid populated owner. Use Invalid for malformed calls, Bounds for size limits, Identity for edge, layout, type, alias or device failure, Pin for mismatched evidence or content, Metadata for forbidden metadata, Record for noncanonical checksum, Allocation and IO for resource and system errors. Preserve helper primary errors, following held_observer_error and the Held_File_Failure detail for Cleanup. Keep the first primary and first cleanup error separately, including cleanup-only IO. Continue all releases after a failure. On either error destroy all accumulated observations, merge release errors and return a zero owner. Never publish a partial set, stale view or success after failed cleanup.

Move once on success and clear the local source. held_set_records rejects nil, zero, destroyed or inconsistent owners and returns an empty view on error. Derive the view from the validated set and owned slices, checking engine_records again. The caller treats it as immutable and keeps the owner and original allocator alive through the last borrow, including the whole engine operation if later integrated. No copying owners or reusing buffers between observations. destroy_held_set accepts nil, partial and cleared owners, calls destroy_held_file for every slot with its original allocation, reports the first release error and clears the owner even on failure. A failed release precludes downstream completion.

## Integration remains blocked

The report's protocol finding is an unfilled dependency. Approval S and the stamp rows carry IDs, lengths, digests and tag/hash. They lack generation and birth and cannot recover full local pins. Verify and Handoff lack workspace 3 and metadata owner 6. approval_project also requires independent request and policy pins and a retained stage outside Open. No combinations of Open, adjacent files, stdout, current stat, a matching digest or child assertions fill these gaps.

Before any production acquisition or binding of Engine_Effects.read_set or Engine_Launcher.reinspect, separately review how the independently authenticated owner retains and supplies the original full pins from Produce to Verify and Handoff and separate destination evidence from creation through seal, rename, durable reopen and post-exit inspection. Require exact issuance, revision, slot, parent, object, original stage and policy, authenticated recipient and continuous current custody including cancellation and deadline checks inside long IO. Missing evidence, lost custody, substituted stage or changed generation/birth must stop forward work. Preserve engine_copy_distinct and engine_content_equal across revisions, exact Verified and Moved comparisons, independent child wait, reinspection, recovery and sole receipt gates. No new authority, protocol encoding, approval IO, stage access, creation, copy, signing, tool execution, sync, move, deletion, write or publication in this cut.

## Independent acceptance plan

Implement a separate test-only Darwin fixture owner and oracle under tests/desktop_image alongside the existing source readers. Keep a narrow same-package test entry for private Odin calls. No production test switch. Freeze expected names, role bytes, IDs, full creation observations and current revisions before the read. Have the oracle independently enumerate and lstat/fstat, inspect raw ACL and both xattr views, record generation and birth, stream SHA-256 with an unrelated library and compare exact bytes. Never derive answers from observer output, engine validators, production renderers or the parser under test. Preserve check.py and the existing source oracle unchanged.

* **Positive direction.** Build synthetic three- and four-file fixtures under isolated private paths with spaces. Use distinct candidate and copy nodes with identical original payloads. Exercise every table row including an independently prepared renamed destination, independent reopen and repeated reads. Vary creation order, offset sentinels, witnessed absence and real OS provenance where available. Require a multi-block DMG with a short final block, bounded allocations independent of DMG size, exact set, bytes and zero absent fields. Check stable earlier views after later reads, unchanged files and borrowed handles, and destruction twice. Use literal independent checksum, manifest and cask fixtures. Separately check canonical field order, final digest, distinct submission inputs and exact release URL and cask contents per the release design. That semantic oracle remains a separate acceptance obligation.
* **Negative direction.** Start from each passing fixture and mutate one input or live node while keeping the independent answer fixed. Include missing, extra, hidden, alternate case or normalization, wrong nesting, early or absent cask, swapped same-byte objects, hard and symbolic links, FIFO, foreign volume, replaced root, stale FD, wrong owner/mode/flags, ACL, compression, ticket and stale provenance. Change each binding, generation or birth alone with equal ID and digest. Try missing creation pins, forged absence, copied source evidence, changed material and evidence together during allocation, same-inode rewrite and first-member substitution during the last read. Use deterministic barriers. Require the specific denial, empty result and no later forward action. Separately mutate final digest, swap submissions, omit or append fields and change the cask URL with recomputed hashes to exercise semantic consumers.
* **Boundaries and faults.** Cover zero, exact cap and one beyond per role, arithmetic extremes by supplied values without huge allocations, exact checksum grammar separately from its storage cap, interrupted and positive short reads, truncated and growing files. Inject each allocation, stat, open, enumeration, metadata, read, close and release failure, alone and paired with an earlier denial. Compare both error fields, stable offsets, handle counts and allocation ledger. Require independent guard-removal controls to fail. Record unavailable filesystem cases as open.

Coordinator retains dependency inspection before and after, package and importer vet and tests, fatal bad memory, allocation faults, safety, sanitizers, check modes, mutation controls, dry and A/B journeys, child custody, independent consumers, exact-revision review and full default and release integration. Preserve all formal keys, bounds, negative controls, replay and complete logs with final exits. This synchronous composition uses existing comparisons, checked bounds and hashing. It introduces no state machine or new exact algorithm. A future stateful owner exchange requires the separate reviewed Quint obligations in the approval design before implementation. A genuinely new exact algorithm requires a reviewed Lean theorem and proof. No checks ran for this design. Implementation, oracle, protocol review, wiring and live acceptance remain open.
