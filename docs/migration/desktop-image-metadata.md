# Darwin release image metadata custody

Design amendment to [desktop release image](desktop-release-image.md). Apply
the [installer creation rule](desktopdelivery-metadata.md) to the Darwin
release observers. Keep the original stage, installation and source evidence
untouched.

**Invariant.** For each admitted node, verify the exact original data fork
against its independent expectation for this operation, the named and held
identity, and all metadata. A local OS provenance value is admissible only
when it matches this node's trusted creation evidence. Verified absence
also stays fixed. The only payload attribute possible is the independently
selected final app ticket. Metadata can refuse an observation. It supplies
no content pin, signature, approval or authority.

## Why the two proposals fail

The supplied private runs under `.riela/incoming/` are failure evidence.
In `imfile1.log` (caf4e063b), seven of 15 tests failed. In
`imwalk1.log` (eaa8aef60), five of 11 failed. In the copied proposals,
`held_file_xattrs_exact` and `held_tree_metadata` require zero names or
the ticket alone. `imfilediag1.log` shows an 11-byte `com.apple.provenance`
on the run directory, fixture directory and ordinary three-byte file.
That alone suffices to reject such fixtures, masking even mismatch,
allocation and extra-resource controls. It establishes neither a universal
length nor the origin of any candidate value. Re-exercise every assertion
after the repair.

## One Darwin helper, two independent callers

Keep a single package-private implementation in
`odin/desktopimage/native/held_metadata_darwin.odin`. Replace both
proposals' duplicated ACL and xattr bindings and readers. Keep the file
reader independent of the walker and the walker usable with its synchronous
file callback. Neither needs the other's types. Preserve the existing
imports of the pure contracts and deliverylocal as `local`. Its private
`metadata_darwin.odin` defines the stamp convention, but its singleton
reader cannot check a ticket pair or the compression-visible list. Leave
that reader, stage evidence, installer, manifest and engine interfaces intact.

Use three distinct operations with fixed-size value results.

* **Capture** belongs only inside the trusted creator. Create exclusively
  under a pinned private parent with sole writer custody and a current
  lease. Use descriptor-relative single components, no-follow, CLOEXEC,
  nonblocking and the appropriate directory or exclusive-create flags.
  Require a 0600 empty single-link regular file or 0700 empty directory,
  euid, expected device, zero flags, exact spelling and named/held agreement.
  After mkdirat immediately check name, opened directory and name again.
  Before chmod, data, children, ticket or callback, observe with no ticket.
  Bind the stamp to run, request, attempt, containing root and parent,
  exact relative slot, kind and local device/inode under that owner.
  Never adopt after collision, interrupted creation, late open or lost
  custody. No public capture-from-fd or caller-supplied freshness switch.
* **Reobserve** borrows the live descriptor and validated ticket selection
  for one synchronous call. Return only an untrusted measurement of
  provenance and the separate ticket tuple. No cache, pin insertion or
  refresh. Zero is invalid. The caller brackets every read as below.
* **Compare** requires a valid expectation from the independent owner,
  checks its binding, identity and entire stamp, and checks ticket presence,
  host, name and, once pinned, length and digest. Missing, malformed,
  stale or mismatched evidence fails without updating it. An explicit
  absence-only policy for an input without creation custody can accept
  only proven absence, never replace a required pin. No implicit fallback.

Carry the creation expectation separately from `Held_File_Request.expected`.
Keep content-only comparisons and full `Held_File_Pin` rechecks, adding
the stamp to the latter. A nil content expectation can measure bytes,
including a changed file in a diagnostic, but cannot establish original
contents or admit a release input. For the tree use a bounded table by
exact slot including the enclosing directory and app root. Pass the
applicable expectation to the production file callback. Independently
compare metadata on the walker's own held nodes before use and on the
final rewalk. Never populate expectations from callback results.

## Exact descriptor observation

Keep all existing ancestry, owner, mode, type, link, volume, exact listing,
alias and size checks. Reject nonzero flags. Bracket metadata and content
with parent, no-follow named and held stats. Require stable device, inode,
generation, birth time, mtime, ctime, uid, gid, mode, links, flags and size
through each read. Repeat after hashing, enumeration and callbacks, including
rechecking every edge and listing before returning a tree. Across authorized
chmod, writes, child creation or rename allow only the corresponding stat
deltas as in deliverylocal. Keep the stamp and identity fixed through sync,
readback, close/reopen and movement of that object.

1. Require the existing Darwin extended ACL absence result on every node.
   Accept nil from acl_get_fd_np only with ENOENT. For a returned ACL require
   first entry status -1, EINVAL, nil entry and successful acl_free. Capture
   errno immediately and free once even on denial.
2. Size and read the full flistxattr span with XATTR_SHOWCOMPRESSION,
   retaining visibility of hidden compression metadata. Also require the
   ordinary flags-zero view to agree as a set. Use real bounded storage
   even for zero, at most the exact provenance name plus NUL and 127 ticket
   bytes plus NUL. Require identical queried and returned counts per view.
   Consume every byte as distinct nonempty NUL-terminated names. Allow
   either order. Reject duplicates, aliases, padding, truncation and extras
   including quarantine, Finder info, resource forks and compression.
3. The exact allowed set is the union of the expected provenance name
   when present and the required ticket name when selected. At creation
   the only choices are empty or the singleton provenance name. Probe
   `com.apple.provenance` even when unlisted. Require -1 and Darwin
   ENOATTR (93) for absence. Likewise check absence of a known forbidden
   ticket at its designated host before stapling. For listed values use
   descriptor fgetxattr at position zero, flags zero, size, exact full read
   and size confirmation. Preserve the file proposal's compression-visible
   ticket check too and require agreement. Provenance is 1–4096 opaque
   bytes. Ticket is 1–`dd.MAX_RECORD_BYTES` bytes.
4. Repeat the complete observation within the bracket. Require identical
   sets, presence, lengths and raw bytes per name. Check signed counts
   before conversion. Fail closed on disagreement, unsupported access,
   interruption of metadata inspection, range errors or ambiguous results.
   Never retry to obtain a match. Use bounded scratch, no raw values in
   logs or returned pins.
5. Match deliverylocal exactly. Tag 1 with 32 zero bytes proves absence.
   Tag 2 requires nonzero SHA-256 over ASCII `NOKO-PROVENANCE`, one NUL,
   u32 little-endian length and exact bytes. Reject all other used stamps.
   Ticket uses plain SHA-256 of its own bytes. Only its path, name, length
   and digest enter `Inventory_Attribute`. Local stamps never enter a
   portable subject, checksum, manifest, cask or receipt.

## Where the expectations come from

**Stage and fresh copy.** Keep `local.read_release_source` and its locked
revalidation, including the independently bound workspace, metadata owner,
Build_Pin, Bundle_Pin, inspected Darwin tree and exact sidecars. Require
all nine sealed creation pins even on an empty-attribute filesystem.
Never invoke the installer's missing-evidence compatibility path. Retain
the original five files and description, check each against its independent
member length and digest and preserve all build, plist, icon and Mach-O
checks. Copy only those data bytes into separately captured nodes. Reopen
and compare every original byte, role, mode and member pin before signing.
A fresh object's stamp may differ from the source's. Never copy, set,
remove, strip or normalize OS attributes.

**Tools and ticket.** Fence each invocation with the existing lease,
operand pins and unaffected member checks. Only the declared output may
change. Measure permitted new bytes independently from held descriptors,
bind them to that invocation and require the existing independent validation
before use. Retain each revision for rechecks, including main after outer
signing, ZIP submission, signed DMG submission and final stapled DMG.
Never substitute a post-write measurement for a required prior pin.
A tool-created or replaced inode lacks a creation witness merely because
its name was absent before invocation. Require proven absence there unless
equivalent trusted creation evidence exists. A stamped opaque tool output
without that evidence blocks release. Never precreate a required absent
output or infer origin from tool success.

Preserve the 11 signed rows before ticket and zero ticket attributes.
Require the reviewed `Inventory_Layout` before inspection. Separate-file
layout adds only regular 0644 `Contents/CodeResources`, distinct from the
mandatory seal. Attribute layout adds only the exact approved token on
one specified existing member, including a directory when selected.
Reject reserved OS metadata names as tickets, especially provenance, even
if syntactically valid. Neither representation permits the other. Require
unchanged signed rows and root through stapling, validated ticket, strict
signature, loader, resource and assessment checks and exact frozen subject.
No app ticket exception for ZIP, DMG or sidecars.

**Mounted image.** Bind the read-only attachment to the independently
measured image, invocation, device, volume and mountpoint. Distinguish the
underlying mountpoint from the mounted root. Require only Noko.app at
top level, the existing root/euid ownership rule and one volume throughout.
Mounted nodes have no local creation witness. Require provenance absent
on mounted root and descendants, with only the selected ticket allowed.
Do not transfer source stamps or learn mounted provenance. Compare full
portable rows, ticket and subject to the independently frozen app. Pin
local IDs afresh per attachment and require those same IDs and metadata
through both walks and intervening tools. Never require source inode
equality across volumes. Keep all three mount checks and confirmed detach.

**Candidate and handoff.** Keep immutable creation pins outside the set
under launcher custody, associated with the exact issuance and set IDs
across children. Revalidate on every read including independent verify,
copy, seal, exclusive move, durable reopen and post-exit reinspection.
Capture destination nodes separately. Compare original content across
distinct copies and retain local identity through rename. Require exact
three- and four-file membership, canonical checksum bytes for the final
DMG, manifest against external pin and submissions, and rederived cask.
No metadata sidecar in the set, recovery from candidate bytes or receipt
after lost custody.

Keep bounded positional reads, exact EOF, streaming limits and retained
byte ownership. Clone callback borrows before reuse. Check every allocation,
sync, descriptor and directory close and release before publishing success.
Close owned handles once, leave borrowed handles and offsets intact, clear
partial owners and return empty on failure. Preserve primary and cleanup
errors separately at the adapter boundary, including file cleanup and tree
recovery failures. Stop forward work, contain uncertain mounts or moves,
withhold receipt and retain existing unknown-outcome handling.

## Independent acceptance still required

* Preserve both proposals' real private controls, exact errors, counts and
  allocation failures. Capture inside fixture creation before writes.
  Independently inspect raw names, values, ACLs, identities and original
  bytes without the helper on genuinely empty and OS-stamped Darwin
  filesystems. Require both runs. Missing coverage stays open.
* Exercise files, parents, directories, app root, nested members and
  independent copies with different stamps. Reject missing or swapped
  creation evidence, late capture, same-byte replacement, same-inode
  rewrite, wrong original pin even with matching stamp, callback substitution
  and drift across reopen, tool, child and rename boundaries.
* Exercise both ticket layouts, file and directory hosts, both name orders,
  with and without provenance. Reject pre-ticket, missing, duplicate, mixed,
  wrong-host, reserved-name and changed tickets. Use disposable fixture
  attributes and real ACL negatives. Use controlled reads for presence
  flips, same-size provenance drift, malformed lists, hidden extras,
  list/get races, errors, ACL release failure and each bound and one beyond.
  Never alter OS provenance to construct a test.
* Require actual read-only mount positives with different local IDs and
  unchanged frozen subject. Reject writable mounts before callbacks,
  stamped unknown nodes, changed subjects, attachment substitution and
  detach failure. Reject extra AppleDouble files, missing or replaced
  stage evidence, checksum drift, stale manifest and cask substitution
  even after child exit. Inject short IO, sync, closedir, file and directory
  close failures alone and with primary failures. Assert empty results,
  exact effect prefix, no leaks, unchanged sources and no receipt.
* Kill independent mutants that trust names, refresh stamps, skip second
  reads, omit content comparison or accept cleanup failure. Preserve all
  existing review, safety, importer, mutation, replay and integration gates.

This refines existing creation, custody, observation and failure decisions
in `specs/desktopimage.qnt` and the reviewed engine. No new transition,
wire field, exact algorithm or theorem is needed. The concrete creation
witnesses, cross-child retention and native controls above are new adapter
obligations. Accepting unwitnessed stamped outputs or mounted metadata
would require separate trust design and review. All execution and verdicts
remain with the coordinator.
