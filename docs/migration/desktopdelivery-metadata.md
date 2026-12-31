# Darwin installer metadata custody

Proposed amendment to [private delivery](desktopdelivery.md) and the
[installer integration](desktopdelivery-install.md). Independent review is
pending. The incoming diagnostic reports OS-created `com.apple.provenance`
on fresh private files and directories on both test volumes. The zero-length
list tests in `verify_install_node` and `copy_from_stage` therefore reject even
an otherwise valid first run, starting with `.delivery-control`. Replace both
tests together. The fixture must run in that ordinary launcher context.

## Invariant and trust boundary

Every admitted object has its required identity, contents and permissions,
no ACL and exactly its original metadata observation. Only an empty attribute
set or a single OS provenance value witnessed under trusted creation custody
can enter that observation. No other payload travels with the data fork.
Metadata can veto an effect. It cannot authorize one.

Keep this check private to the Darwin filesystem adapter. Preserve the pure
`desktopdelivery.decide` contract, bundle bytes and pins, reviews, one-use
grants, lifecycle custody, root lock, journal order and every existing bound.
Never use a path, environment switch, name prefix, matching file digest or
caller claim to establish OS origin. Never copy, synthesize, strip, set or
remove provenance, relax OS protections or retry in a different context.

* For a fresh node use the first observation under exclusive creation in
  the pinned private parent, before writing data or changing mode. Require
  an empty file or empty directory, exact initial mode and trusted exclusive
  writer custody from creation through observation. For mkdirat, immediately
  compare the no-follow named stat, opened directory and name again. A
  collision, adoption after a failed create, or gap in custody cannot qualify.
* For preexisting staged nodes require the trusted producer's per-node
  creation observations for any provenance, bound to the independently
  pinned generation, relative member, device and inode. Carry them through
  launcher-owned immutable storage separate from the supplied tree. Capture
  at creation in the staging adapter and native fixture, including the app
  directory itself. Check the same observations after staging and at source
  handoff. Never learn a trusted value by sampling an input during install.
  An older source without evidence can enter only with empty metadata.
* For previously installed nodes use the durable observations below.
  Wherever an observation exists compare even absence. A different clean
  node, or disappearance of an expected stamp, fails. Do not assume that
  stamps agree across objects, processes, disks or time. The descriptor
  APIs alone cannot authenticate an arbitrary preexisting value. If the
  filesystem cannot expose the full attribute set or private creation
  custody cannot exclude a competing writer, refuse ambiguous evidence.

## One bounded observation

Use the held descriptor throughout. Keep descriptor-relative single-component
opens, no-follow, CLOEXEC, nonblocking, directory and exclusive-create flags
as applicable. Bracket each observation with named no-follow and held stats.
Require `stable` across the entire read, including generation, times, size,
links, flags, mode, uid and gid. Retain device, effective owner, zero flags,
regular single-link file or required directory, exact mode, ACL absence and
all workspace ancestry, mount, alias, path and membership checks. Require
successful ACL inspection and release under the existing absence contract.

1. With flags zero, size then read `flistxattr` into fixed local storage
   for the exact ASCII name and one terminating NUL. Use a real buffer even
   for a zero size result. Require counts to agree. Compare the entire
   returned span, either zero bytes or exactly `com.apple.provenance\0`.
   Reject duplicates, missing or extra terminators, suffixes, case variants,
   alternate encodings, padding and every other name in any order. This
   excludes quarantine, resource forks, Finder information, user attributes
   and other Apple attributes even alongside legitimate provenance.
2. For an empty list require the exact-name `fgetxattr` probe to fail with
   Darwin ENOATTR. Only this paired result proves absence. For the singleton
   require successful size, full read and size confirmation at position
   zero with flags zero. Admit 1 through 4096 opaque bytes as a resource
   bound, with no interpretation of fields, version, text or magic length.
   Check signed results before conversion. Reject any short, changed,
   oversized or empty value. Never truncate or log the bytes.
3. Repeat the complete list and value observation within the stat bracket.
   Require byte equality including length and presence. Capture errno
   immediately. Deny unsupported operations, denial, range errors, list/get
   disagreement, interruptions and every unrecognized failure. Never retry
   a mismatch until it looks stable. Return an invalid zero result on error.
   Use bounded local buffers and retain only a value stamp in owned storage.

Represent a stamp by a tag and 32 bytes. Tag 0 with all zero bytes denotes
an unused slot only. Tag 1 with all zero bytes means verified absence. Tag 2
holds SHA-256 of ASCII `NOKO-PROVENANCE`, one NUL, the unsigned 32-bit
little-endian byte length and the exact value. Reject zero digests for tag 2,
unknown tags and all noncanonical combinations. Compare the whole stamp
alongside the object's ID. Neither a raw digest nor a successful classifier
alone suffices for revalidation.

## Custody across publication and restart

Extend the private state format with a distinct v3 magic. Retain the v2
payload in order, then append the pending file's own device and inode,
control and pending stamps, then for each of three inventories in wire
order its tree stamp and eight member stamps in layout order. The pending
file becomes state by rename. Its stamp covers only its attribute, so
encoding has no self-reference. Keep the length, full checksum and 4096
byte cap. The extension costs 16 + 29 × 33 bytes. Require exact consumption,
canonical round trip, valid self ID on the root device, both control and
self stamps present as observations, and a used stamp exactly when the
corresponding inventory ID exists, including unfinished members. Retain
stamps through retirement while IDs remain. Clear them with their IDs.
Reject malformed wire data as `.Record` even with a recomputed checksum.

Preserve exact v1 and v2 decoding, including refusal of legacy unreviewed
intent. Their former zero-list rule implies verified absence for every
existing ID, control and state. Enforce it on disk. Never infer permission
for a stamp from a missing field. Bind the legacy state ID on stable load.
Write v3 only at the next authorized save. No read-side conversion, sidecar
or downgrade fallback. A checksum protects consistency within the existing
trusted private root. It cannot authenticate a forged replacement of the
entire custody store by a writer outside that trust model.

* On load, pin control and state before reading, recheck after decoding,
  compare durable evidence and retain the exact state bytes or their digest
  and stable stat. Keep the exact control listing and fence stray pending
  files. Replace ID-only positive checks in `install_record_current` and
  `save_next` with descriptor revalidation including state content. Check
  expected missing names explicitly. Only named ENOENT proves a missing node.
* On first control creation pin its stamp before sync. In `save_next`
  validate the proposed logical record first, exclusively create 0600
  pending, capture its own ID and stamp, then encode. Verify through write,
  sync, exact readback and close. Immediately before rename recheck control,
  old state or its absence, and pending by reopening against the saved pins.
  Keep exclusive first publication and pinned atomic replacement. Reopen
  state after rename, confirm pending absent and compare the new ID, stamp
  and bytes through parent sync before advancing in-memory custody.
* Check staged root and every descendant before and after use, including
  the final workspace-relative rewalk. Independently capture candidate and
  nested directories at 0700 and files at 0600. Compare through chmod to
  the required final mode, parent sync, recording each ID with its stamp
  before data writes, copy, readback, sync and marking ready. Compare full
  stats within each stable interval. Across intended changes allow only
  their necessary stat deltas, keeping identity and stamp fixed.
* Revalidate after callbacks and immediately before effects, publication
  and success reporting. Walk both affected trees before and after moves,
  exchanges and inverse operations. Follow inventory by identity across
  slot names. Check partial inventories on restart and the exact remaining
  nodes before cleanup, again after journaling removal immediately before
  unlink or rmdir, then verify absence and the surviving parent. Keep all
  existing byte, digest, inspection and empty-directory checks.

Metadata refusal or substitution yields `.Identity` with recovery required.
Keep primary and cleanup failures distinct, including failed sync and close.
Stop at the first uncertainty, retain transaction, evidence and uncertain
slots, and never retry, delete an unconfirmed node or report a clean commit.
Checks detect substitutions visible at boundaries. They require the existing
exclusive custody between a final check and a name operation.

## Required independent evidence

Keep the counted native installer scenario and all existing assertions.
Use independent raw descriptor observations on real private Darwin fixtures.
Record the exact baseline for each fresh node, including control, pending,
published state, staged and candidate roots, subdirectories and files.
Require exact list and value equality across each transition on the same
object. Exercise both ordinary stamped creation and genuinely empty metadata
without altering OS attributes. Missing native coverage remains open.

* First cancellation must still reach `.Cancelled`, `.Recovery_Required`,
  the granted transaction, cleanup `.None`, consumed nonce 1, released lease,
  retained empty candidate, absent current and absent candidate Contents.
  Reopen, recover twice and retain the original replay refusal, install,
  upgrade, rollback, retirement and uninstall assertions.
* In `native_refuse_staged_xattr` replace only the zero-list precondition
  with exact independent creation-baseline equality. Keep exclusive creation
  of the fixture's own one-byte `local.noko.fixture`, prove the precise
  extra entry and value, remove only that fixture entry and confirm baseline
  restoration. Require `.Identity`, `.Recovery_Required`, grant transaction,
  unchanged empty state, nonce 17 consumed, candidate reported uncertain,
  both destination names absent and source inode unchanged. Reopen with
  nonce 18 and require `.None`, empty state, `.Unchanged`, no candidate.
* Add native negative cases on fresh control, pending, candidate directory
  and member file at deterministic creation boundaries, then existing state
  and installed members. Inject only the fixture-owned extra attribute in
  disposable tests. Require `.Identity`, recovery required, unchanged prior
  sequence and mapping, exact attempted transaction and retained paths,
  no subsequent write, rename or unlink, and no leaked lease or descriptor.
  For failures before grant consumption require zero consumption and no
  mutation. Assert the actual pre-effect disk snapshot independently.
* Exercise same-size value changes, presence flips, substituted names and
  inodes, ACLs, quarantine, forks, malformed lists, syscall failures and
  size races through controlled observations without modifying OS features.
  Cover both bounds and one beyond, v1/v2 clean reopen, v3 restart at each
  publication and removal boundary, malformed tags and trailing bytes.
  Mutants accepting by name alone, skipping a second read, trusting an ID
  alone or refreshing a stamp on mismatch must fail their specific assertion.

All implementation, independent approval, native and formal evidence,
safety, importer and final integration gates remain with the coordinator.
