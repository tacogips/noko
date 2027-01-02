# Complete catalog inventory at an exact workflow revision

Design for fe4e418cf8e47c1ed20891db08c3be36bdbdc1b0. Revision after
design review 1 at 98355b39. Only this document changed from the baseline.
Both P1 findings concern the proposed product changes. Keep vendor/raven
2b50b167e45c360f27a203ec8fd33de72ce8ee74. No dependency change.

## Baseline and verdict

The obligation comes from capabilities.tsv rows 206–207 and 571,
noko-workflow-new-and-checkout.md lines 41–45, parity-runtime.md RT-02
and a5e62e1a design-docs/specs/design-config-db-workflows.md lines 369–389.
The historical design separates capture, validation and launch. This slice
delivers capture, validation and an importing consumer of durable evidence.
Full checkout publication and execution staging remain separate work.

A private offline observation using the runner-built .raven/check/noko,
tests/workflow_register/check.py Fixture and document, exited 1. Complete
stdout and stderr are in .raven/completion/bundle-probe.log. Reproduce
with catalog init and a project directory tree containing workflow.json
(document demo, first), empty/ and executable nodes/s.json containing the
same literal node. In fresh processes run workflow register tree and
workflow catalog import demo tree --request 11111111111111111111111111111111
--reason probe. Both returned 1 Invalid_Input_File. Register the explicit
file with --output=json, append a space to the node, repeat with
--overwrite. Both returned 0, sequences 1 and 2, identical digest
a542e54c4324a3555a4658663de175c5d2567d4888cbd0d56980fc4ff33965bd.
Both content rows equal the 161 source bytes. Change the ID to linked and
replace the node with {"id":"s","nodeFile":"nodes/s.json"}. Directory
registration still returned 1 and file registration returned 1 Invalid_Input.
These are observations, not a failed existing acceptance suite.

* Product gap in odin/cmd/noko/workflow_register_darwin.odin:74–90,139–185
  and catalog_darwin.odin:119–143. Both choose read_input_file, whose
  odin/catalog/input_darwin.odin:87 correctly requires a regular file.
  Add a distinct explicit-directory route. Keep the file, stdin and
  missing-payload denials. The single-file control above must stay identical.
* Product gap in odin/flowplan/schema.odin:138–161 and
  odin/catalog/candidate.odin:17–37. A reference is neither a typed inline
  node nor a source of bytes. Resolve it before ordinary compilation only
  with explicit bundle authority. Keep tests/workflow_copy/check.py:436–448
  and the closed schema for standalone inputs.
* Product gap in odin/catalog/types.odin:56, change.odin:86–94,
  prepare_darwin.odin:70–100, apply_darwin.odin:53–60 and
  snapshot_darwin.odin:49–106,145–174. Request, restore, publication and
  verification carry one document. flowplan/bindings.odin:125–140 hashes
  that input and effective bindings. No asset bytes enter either identity.
  An asset-only update must change both digests on the directory route.
* Product gap in odin/catalog/detail_darwin.odin:7–35,50–84. There is no
  independently owned tree or required digest pair. A latest-head read
  followed by a filesystem walk could mix revisions. The external inventory
  test below cannot compile on this base. Corruption, interruption and
  allocation cases below are required new controls, not observed failures.

## Invariant and public boundary

Extend odin/catalog/design.md lines 15–29 and 175–183 conceptually.
For each nondelete key K = (authority, id, positive sequence), exactly one
immutable content value determines a complete sorted tree T. A successful
inventory for K, R, I returns exactly T where R commits to T and I commits
to R and the admitted effective bindings. Equal trees can recur at different
keys. The key must still match. Denial returns no partial tree. A receipt,
head, content and history become visible together. Catalog admission and
execution authority remain distinct. The existing decision, pin and commit
proofs apply to opaque content and unchanged transitions. They do not prove
filesystem capture, encoding, SQLite atomicity or native memory safety.

Start in odin/catalog/consumer/consumer_test.odin with a separate importing
caller, then expose only the operations it uses. Keep catalog → planhost →
flowplan, no reverse edge, foreign handles in private Darwin files.

* Add inventory_inputs(owner, caller, exact Snapshot, required Digest_Pair,
  host.Inputs, allocator) returning (Inventory, Error), plus
  release_inventory(^Inventory). No current-head shorthand. Require valid
  principal, read and source before lookup. Reject empty, foreign or
  malformed key. In a single read transaction check layout and authority,
  load_snapshot for that key, reject tombstones, revalidate caller inputs
  and compare both digests. Missing stays Missing, stale pair Conflict,
  damaged bytes Damaged_Snapshot. No fallback to head. Historical reads
  need no current activation. Finish statements and successfully roll back
  the read transaction before publication. Quarantine on ambiguous cleanup.
* Inventory owns copied ID, authority, sequence, commit, revision, instance,
  allocator, exact entry array and backing bytes. Entries borrow from that
  owner through release and give path, file/directory kind, owner-execute
  flag, length, file SHA-256 and exact binary contents. A directory has
  no digest or content. Include workflow.json exactly once. Synthesize
  that single regular non-executable entry for validated legacy content.
  Closing the owner, releasing Detail, changing inputs and removing the
  source cannot invalidate the result. No paths or content in metadata,
  diagnostics or read-only projections.
* Publish local owners once, clear moved values, release partial states
  and wipe source buffers with the original allocator and allocation size.
  Keep offsets through growth, reserve before transfer, check all fallible
  operations and integer conversions. Release twice is harmless. Never
  leave slices into SQLite, stack arrays, argv, temp storage or a plan.

## Explicit capture and validation

Add odin/catalog/bundle_input_darwin.odin beside input_darwin.odin.
In both CLI callers above retain the borrowed project descriptor selected
by default_catalog_darwin.odin:186–191 and existing caller authorization.
Use a common owned source reader for author-authorized import/update and
register. Never broaden the regular-file helper used by unrelated routes.
Select the input kind on the opened descriptor. A file or stdin grants
no sibling access. A named directory grants only its complete subtree.
No implicit parent scan. Keep the register ID renderer confined to the
root token, then rebuild and revalidate the tree before hashing. Preserve
expected head, ownership, claims, overwrite and batch decisions.

Walk each component via openat, NOFOLLOW, CLOEXEC, NONBLOCK and DIRECTORY
for directories. Reject absolute, empty, dot, dot-dot, backslash, control
and NUL components. Allow app..data. For this bounded Darwin version
require printable ASCII names and reject case-fold collisions per parent.
Use descriptor-relative no-follow stat before opening children, match
device/inode/type by fstat, require local same-device effective-user-owned
bundle objects without group/other write, single-link regular files,
distinct directory identities and no symlinks or special files. Do not
apply the regular link count rule to directories. Enumerate via a fresh
directory descriptor, skip only . and .., check end versus error. Include
hidden files and empty directories. Reject duplicate names before sorting.
Verify size, mode, identity, modification/change times and parent entries
again after reads and enumeration, including the selected root back to
the project descriptor. Refuse observed replacement or growth. This detects
drift, with no claim of an atomic OS snapshot against a malicious writer.
Use a common guard for cancellation/deadline, handle EINTR and short reads,
probe EOF, report close failures, never close the borrowed root.

Bound depth to 32, entries to 512 including workflow.json, components to
255 bytes and relative paths to 4096. Enforce existing types.odin:40–47
limits on the entire stored frame including overhead (1 MiB per item,
4 MiB per batch, eight items), and independently on expanded compiler
input. Charge before allocation or append, including repeated references.
These are deliberately smaller than the historical 16 MiB ceiling because
sqlite_darwin.odin:187–188 constrains history and content. Preserve the
entire existing single-file limit.

In odin/flowplan/bundle.odin reuse tape.odin and decoded field validation
for an in-memory resolver over borrowed sorted entries. No filesystem or
callbacks into catalog. For supported local formats accept a node stub with
exactly id and nodeFile, requiring an exact root-relative regular JSON
node with the same decoded ID and concrete supported kind. Substitute the
complete object in a temporary compilation document, preserving its fields.
Reject duplicate decoded keys, shadow fields, ID mismatch, nested references,
cycles, malformed payloads and unsupported semantics. Resolve file-backed
text for literal nodes (promptTemplateFile in place of text) to an escaped
UTF-8 JSON string, rejecting competing inline text. Keep original JSON,
prompt and node bytes untouched. Validate every recognized local asset
reference against the captured index, including executable (owner execute
required), scriptPath and containerfilePath as files, workingDirectory and
contextPath as directories. Capture whole contexts even when empty.
For a concrete command payload support these as bundle-only typed asset
members alongside the ordinary command object. Validate their paths and
kinds separately and project only the ordinary command for structural
inspection. Never erase a requirement to obtain a runnable plan. Keep
command.odin:94–154 absolute argv and ordinary grant checks intact.
Reject unsupported shapes, external nodeRef/extends resolution and missing
assets. No generic key stripping, environment lookup, path interpolation
or dummy executable. No legacy provider translation or YAML/TOML expansion
claimed. Compile the resolved document via candidate.odin with all existing
question, ID, projection, input and permission checks on write and reload.

### Review P1 concerning command admission

The ordinary candidate profile in odin/catalog/candidate.odin:17–45
uses odin/planhost/planhost.odin:35–37 with command false. Even valid
resolved command steps therefore hit Denied/Command at
odin/flowplan/plan.odin:246–250. The proposed path would yield Invalid_Input
at prepare_darwin.odin:94–98 and Unauthorized at snapshot_darwin.odin:96–102.
The existing denial is correct for ordinary candidates.

Add bundle_definition_caps() in odin/planhost/planhost.odin. Copy
definition_caps() by value and set only command to true. Update the profile
comment at lines 17–19. In catalog/candidate.odin add a private bundle
compilation helper that passes this profile to compile_candidate_inputs
only after canonical tree and reference validation. Use it for every tag 2
preparation and reload, including edits and restore. Keep candidate_caps()
for tag 1. Retain open_inputs dependency replacement and unused-permission
checks. Leave local_caps, runtime_caps and review_caps command-disabled
and run_caps controlled by its existing arguments. The bundle profile
authorizes structural inspection only. Release the plan after inspection
and retain both selection refusals below.

In odin/planhost/planhost_test.odin and odin/catalog/candidate_test.odin
use a valid noko-plan-2 command step with an absolute argv and no dependencies.
Require successful compilation and projection under the new profile,
Denied/Command and a zero plan under the ordinary definition, local,
runtime and review profiles. Verify the new profile differs in exactly
one bit. Exercise the actual bundle helper through register, catalog import,
update, reopen, inventory and restore with a referenced executable and
context. Missing assets and malformed argv must still fail. With the
correct pair both selection APIs must refuse before pins, slots or launches.

## Durable representation and publication

Add odin/catalog/bundle.odin and inventory_darwin.odin. Keep the current
schema. Tag 1 remains exact source with unchanged identity, including
tombstone rules. Use tag 2 only for explicit directories. Store one BLOB
with the following canonical encoding. All integers are unsigned big
endian, strings are raw bytes prefixed with u32 length.

1. Header with 16 authority bytes, ID string, u64 sequence, u64 commit,
   R and I (32 bytes each). Compare all fields with the selected history
   row and authority. Rebuild the header on restore.
2. Body B starts with ASCII noko-bundle-1, u32 count, then entries in
   strictly increasing raw path order. Each carries path string, u8 kind
   (1 file, 2 directory), u8 execute (0 or 1), u32 length, then for files
   32 digest bytes and exactly length bytes. Directories require zero
   length and execute. Require explicit directory parents, no prefix
   conflicts, exactly one root workflow.json file, no trailing bytes,
   valid paths, bounds and recomputed file digests. Recheck this grammar
   at publication and read. Unknown tags, mixed formats and tag 2 deletes
   fail closed. Keep history.size equal to actual stored length.
3. R = SHA-256(B). I = SHA-256(ASCII noko-bundle-instance-1 || R ||
   resolved ordinary plan instance). This binds even whitespace, empty
   files, modes, paths and directory membership independently of the
   compilation projection. In snapshot_darwin.odin verify framing and R
   in read_snapshot before binding, recompute I in load_snapshot. Keep
   resolved plan identity private. In detail_darwin.odin and
   admission_darwin.odin set both projected view digests to the verified
   catalog pair after projection. No public plan hash override. A trusted
   catalog plus an independently supplied pair detects substitution.
   This is no signature against wholesale database forgery.

Extend Change_Item in types.odin with an optional borrowed canonical body
and require its root bytes equal item.bytes. Only Import/Update may supply
it. Revalidate even for programmatic callers. In change.odin domain-separate
bundle requests and include the ordered body and item position, preserving
legacy fingerprints exactly. Feed R to register_request_id for directories.
Same key and identical submission replay exactly. Changing one asset with
the old request conflicts. Keep source-only routes incapable of smuggling
an envelope as a document.

In prepare_darwin.odin and snapshot_darwin.odin own exact root bytes and
body separately. Centralize validation, identity and cleanup. Pass the body
through apply_darwin.odin:53–60 to append_snapshot and bind a newly framed
value in the existing BEGIN IMMEDIATE transaction. No side store or second
commit. Restore moves the validated target body and root together, never
the current assets. Recheck aggregate bounds after restore or implicit
carry. Preserve fences, guard, crash hooks, receipt retry, rollback and
unknown-commit quarantine.

Audit all other writers under odin/catalog. For document-only edits to
a bundle carry the verified expected head's body, replacing only the root
bytes and recomputing every derived value. An explicit directory overwrite
replaces the entire tree. Apply the shared preparation to import_batch_darwin,
definition_publish_darwin, definition_cli_darwin:273–287 and
definition_darwin:291–314 (.odin). For undo, redo and retention_darwin.odin:535
move or borrow the selected member's complete content through publication.
Preserve all audit, ownership and expected-version checks. In consolidate_darwin.odin
lines 154–186 refuse bundle participants before any write until replacement
semantics cover them. No downgrade to a root-only snapshot. Keep registry
and comparison document fields restricted to the exact root and release
remaining snapshot storage, including on moves and errors.

### Review P1 concerning cursor consistency

In odin/catalog/definition_darwin.odin:287–291 plan_definition compares
only root bytes. Two individually valid snapshots with equal roots can
carry different assets or storage tags. Both edit_definition and
preview_definition reach this check at lines 467 and 521. Use one private
same_content helper in snapshot_darwin.odin at all three comparison sites,
definition_darwin.odin:291, definition_history_darwin.odin:222 and
retention_darwin.odin:319. After validating each snapshot independently,
require equal tags, byte-identical roots and, for tag 2, byte-identical
canonical bodies B. Exclude the per-publication header because restoring
identical content changes sequence and commit. Return Corrupt on mismatch
before preparing an edit, publishing a preview or accepting cursor state.

In odin/catalog/definition_darwin_test.odin construct a restored head and
its distinct cursor member with equal root bytes. Keep each key, frame and
digest internally valid. Vary only a non-root file, then separately pair
tag 1 with tag 2. With valid fences and fresh request IDs require Corrupt
from preview and edit, zero output and unchanged head, history, receipts
and audit events. The root-only comparison would accept both. Exercise
history and retention with the same mismatches. As a positive control
accept identical tag 2 bodies at different sequences and commits.

Keep the legacy one-file export surface closed for tag 2. Return Unsupported
on include_source in legacy Detail for bundles, including historical keys,
after authorization and validation. This prevents workflow_copy_darwin.odin
lines 99–114 and 345–362 claiming a partial tree. Obtain exact source via
inventory. Metadata-only Detail stays available. Refuse bundle selection
in selection_darwin.odin:97–103 and durable_darwin.odin:43–54 before pin,
slot, source transfer or launch, freeing the temporary plan. Preserve
prior stale, inactive and unauthorized refusals. No path from a bundle
enters a runner. This intentionally leaves multi-file launch and checkout
open until their consumers can hold and verify the whole tree. Existing
single-file runs, copies, history and exports must continue unchanged.

## Regression evidence required

* Extend tests/workflow_register/check.py and tests/catalog_admission/
  acceptance/flow.py. Repeat the probe as independent fresh directory
  successes for register and catalog import, plus update, safe --id rename,
  unchanged explicit-file and stdin controls. Include a matching nodeFile,
  prompt with escapes, empty file, binary NULs, nested executable, hidden
  file, app..data and empty directory. Validate a command context and
  owner-execute requirement without launching it. Delete the original
  tree and reopen. Verify metadata and zero launches on denied run.
* In the external consumer and new odin/catalog/bundle_darwin_test.odin
  compare independent expected paths, kinds, lengths, bits, hashes and
  every byte after reopen and owner close. Independently encode known
  vectors. Change only payload, only unused bytes, only execute, only path
  and only empty directory membership. Require distinct pairs, stable
  results across enumeration orders, exact old/new inventories and restore
  to the old pair under a new key. Test edits, undo/redo, retries, mixed
  batches and an invalid last member. Verify no silent loss on other
  publishers. Vary principal validity, read/source separately, authority,
  ID, sequence, tombstone, revision, instance, bindings and permissions.
  Require zero result and no fallback, even for equal-root siblings.
* In odin/flowplan/bundle_test.odin and the admission gate deny missing
  node or prompt, conflicting IDs, decoded duplicate keys, malformed
  payloads, escapes, absolute and ambiguous paths, wrong kinds, non-exec,
  symlink at every level, hard link, FIFO, races at deterministic barriers,
  count/depth/path/byte boundaries and expansion overflow. Never read a
  sentinel outside the root. In tests/catalog_lifecycle/check.py mutate
  stored frames independently (remove, add, duplicate, reorder, truncate,
  corrupt length/hash/flag/header, swap keys or bodies, change tag).
  Include malformed bodies with recomputed outer digest to exercise the
  parser. Check refusal before projection, restore and selection.
* Extend tests/catalog_durable/process_check.py using existing interruption
  points before commit, between items, after receipt and after commit
  before reply. Reopen to exactly old or complete new state, replay once,
  verify content, heads and receipts. In native tests fail every successive
  allocation through first success for capture, resolution, prepare, reload
  and inventory. Check zero outputs, exact frees, balanced descriptors and
  pins, no partial write and safe repeated release. Keep fatal bad-memory
  checks, proofs, replays, original assertions and mutation controls intact.

## Verification record and acceptance

Baseline command on clean HEAD, ODIN_CHECK_RELEASE unset, exited 0.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/baseline.json build:noko-check verify:migration-ledger
```

Complete logs .raven/checks.r4g34bgd/builds.log (0) and
.raven/checks.r4g34bgd/verify-migration-ledger.log (0, 26 tests).
.raven/ledger.6q4vbb9k/audit.json SHA-256
aecf8aa653c6588c21885b97b33605510dd0c08ed6bb4a269de5709ab3424496.
The separate fixture observation above used a private HOME and scratch
under the inherited Odin root. No implementation or post-change pass
is claimed.

Use focused --jobs 1 probes of the affected consumer during development.
Use the inherited internal roots, private HOME, offline fixtures, modes
from scripts/check_modes.py and no optimized build. Type-only probes use
odin check. On the sealed implementation commit run once in foreground.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/bundle-checks.json \
  test:catalog test:flowplan test:planhost verify:catalog-admission \
  verify:catalog-durable verify:catalog-lifecycle verify:workflow-register \
  verify:workflow-library verify:definition-history verify:definition-edits \
  verify:workflow-copy verify:workflow-activation verify:graphql-public-catalog \
  verify:graphql-catalog-roots verify:workflow-convert verify:direct-run \
  verify:run-identity verify:packages verify:safety verify:check-modes verify:migration-ledger
```

Record commit, runner and individual exits and complete log paths. No
missing or incomplete result passes. If ledger fails, follow registry-ledger-review.md
and compare baseline and sealed input maps by path and full SHA-256,
including cmd/noko siblings, keyed records, witness spans and group hashes.
Preserve both expected and observed values and prove each changed input
from the commit diff. Diagnose every other gate independently. Leave
noko-p3-ledger-discrepancies.md unchanged and any failed gate open for
independent reconciliation. Only integration runs --all.

### Implementation boundary

The source reader applies the existing relative-name grammar to explicit
regular files and applies the printable ASCII bundle grammar after selecting
a directory. Bundle import charges the actual keyed frame size and the
remaining batch budget. Register learns the final workflow ID after the root
token is read and checks the rebuilt frame against that ID before submission.

Prompt edits can replace a literal text token in the bundle root even when
other nodes are file-backed. A request to edit the contents of a referenced
node or prompt file requires a replacement directory. Root-only registry
reads remain available to authorized document readers. Event and routine
source admission and the legacy workflow export additionally require the
snapshot to be a complete single file, using the same registry read
transaction. These consumers also need the full-tree staging work before
they can accept bundles.
