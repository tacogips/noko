# Checkout and create from an exact catalog inventory

Design for 2da7e5e14dca645ed06a1b279eb1167cc5458a89. The prerequisite
catalog-bundle-inventory is present in this tree. No previous design or
review findings were present in .raven/completion. Keep vendor/raven at
2d5278b971d9545c1e4438f0f0d148f55b69f032. No dependency change.

## Observed failure

On the clean design base, with ODIN_CHECK_RELEASE unset, ran

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/baseline.json build:noko-check
```

Runner and build exited 0. Complete log .raven/checks.id1en2qw/builds.log.
This built the executable only. No acceptance tasks ran. The first Python
probe imported a script that calls main unconditionally and exited 1 before
setup (complete .raven/completion/probe-import.log). Loading its definitions
up to the final main call fixed the probe. The focused offline consumer
(mise exec -- python -B -) exited 1, complete .raven/completion/roundtrip-probe.log.

To reproduce, use tests/workflow_copy/check.py Fixture with .raven/check/noko,
private job, home, cwd and descriptor roots, one fresh process per call.
Initialize the catalog. In project/tree use definition('one','first') with
the inline kind and text replaced by "nodeFile":".noko-exported-payloads-1/one.json".
That file contains {"id":"one","kind":"literal","promptTemplateFile":"prompt"}.
Include prompt containing first, nodes/one.json containing occupied,
empty/ and executable bin/program containing bytes 00 78. Use 0700 for
directories and executable, 0600 otherwise. Run workflow catalog import
one tree --request 11111111111111111111111111111111 --reason fixture.
Delete tree. Import and subsequent catalog show one exited 0, active at
sequence 1, revision 6683f577cac538576f77e54a66098ed152625f5b7173035b2be7a0d0c4fb7804.
Both workflow checkout copy --source one --destination checked and
workflow create other --source one --destination created exited 1 with
empty stdout and Unsupported LF. No output or stage existed. Explicit
single.json from definition('single','first') imported and checked out
with exit 0 and identical bytes. These are product failures of both
verbs, independent of the existing suite. Later barriers below follow
from code inspection and are masked by the first failure.

A separate private Fixture probe (mise exec -- python -B -) wrote
definition('one','first') in work/workflow.json and invoked the same
binary as noko run workflow.json. Child and probe exited 0 with first LF
and empty stderr, complete .raven/completion/literal-probe.log. This
establishes the offline execution control only.

## Contract and proof boundary

capabilities.tsv 206–207 and noko-workflow-new-and-checkout.md 41–45
require the complete selected export. At a5e62e1a src/commands/workflow/copy.rs
95–147 the exporter receives the selected snapshot and a replacement ID
only on differing create. Keep the stronger existing Odin ownership and
exchange contract. Update the obsolete inventory, activation, history,
flat-tree and verification notes in docs/migration/noko-workflow-new-and-checkout.md
(lines 9–14, 30–45, 50 and acceptance section) with these rules.

Let E be (authority, source ID, sequence, commit, revision, instance).
For the current active user head under the catalog writer lock let T(E)
be the complete verified inventory in strict byte order. Export X(E,D)
preserves every path, kind, owner execute bit, length and byte except for
the one root ID token when create changes the ID to D. Recompute derived
lengths and hashes for that edit. No other transformation is allowed.
Publish only when E still matches, the stage equals X and the leaf is
absent or explicitly overwritable and equal to X(H,D) for one verified
revision H of that authority and source. A union of revisions cannot
prove ownership. Restore to identical bytes still changes E.

Use odin/workflowcopy/proofs/WorkflowCopy.lean 35–76,93–101,121–139,
159–164 (sameEvidence_iff, permission_iff, sameEntries_iff, extra_entry_rejected,
rename prefix/suffix, refusal and recovery lemmas). Each directory is an
entry, including empty ones. Explicit parents and unique ordered paths
give one representation, so list equality implies tree equality. The
existing Quint transitions still consume whole old/new trees and gate
booleans. Leave both models, proofs, witnesses and mutants intact. Native
tests must establish faithful enumeration, ownership, IO and durability.

## Source and history repair

Change odin/cmd/noko/workflow_copy_darwin.odin within the existing host.
Keep policy.odin:39–109 and identity.odin:161–250 decisions intact, correct
the single-file comment in policy.odin. No new package edge or public
catalog API.

1. Lines 68,103,345 ask for source through Detail. catalog/detail_darwin.odin:63–68
   correctly refuses partial tag 2 export. Lines 362 and 414 assume a
   launch selection. catalog/selection_darwin.odin:86–108 deliberately
   refuses tag 2 before pin acquisition. Keep both refusals, including
   catalog/durable_darwin.odin:49. Use metadata-only detail_inputs for
   current, callback and historical reads. Require the live requested
   user head, current and active, exact ID, positive sequence and commit,
   nonzero authority. Preserve missing, inactive, scope and authorization
   diagnostics. Pass the exact Snapshot and both digests from that Detail
   to catalog.inventory_inputs with the same local read/source principal,
   owner, empty inputs and allocator. Compare all six returned fields
   with E using same_evidence and checked ID lengths. No latest-key retry.
2. Validate the inventory before rendering. catalog/inventory_darwin.odin:25–72
   loads, verifies both identities and returns either parsed entries or
   a synthetic legacy root. Check lengths, file SHA-256, directory zero
   fields, path grammar below and exactly one regular workflow.json at
   any index. Distinguish the legacy singleton by its non-executable
   root and raw file digest equal to revision. For all others verify
   revision by streaming the exact canonical body in catalog/bundle.odin:111–180
   through core:crypto/sha2 in the host. Include magic, big-endian count,
   path length and bytes, kind 1/2, execute byte, length, and file hash
   and bytes. Reject any mismatch, even a dropped unreferenced asset.
   The catalog validates instance against bindings at snapshot_darwin.odin:119–140.
   Never infer the tag from entry count or turn an arbitrary Unsupported
   into success. Keep select_plan and exactly one finish on legacy data.
   For bundles the export fence is the uninterrupted open owner writer
   lock, exact inventory and active head rechecks. No runnable selection
   exists or needs finishing. Recheck metadata and E at acquisition and
   each copy_head call through gate_of. Failed reads return zero evidence.
   No write or callback can change the catalog through this owner.
3. Lines 375–401 currently render one file and recompile unresolved JSON.
   Build a checked slice of wc.Entry borrowing inventory paths and bytes.
   Map kinds explicitly. Replace only the root bytes with wc.render and
   require rename_is_confined. Keep the root mode. For a renamed legacy
   file keep compile_candidate with definition_caps. For a renamed bundle
   bound the new keyed frame (100 + output ID length + canonical body,
   including edited root) to catalog's 1 MiB item budget. Use the rendered
   tree as fp.Bundle_Asset inputs to fp.resolve_bundle and compile_candidate
   on the resolved bytes with ph.bundle_definition_caps, matching
   catalog/candidate.odin:48–63. Use only for validation. Wipe and release
   the projection and release the plan. Never write the projection.
   Preserve authored nodeFile names, prompt paths, command fields and
   blockers exactly. Rust export.rs:90–110,718–733 allocated names for
   detached payloads. This catalog already stores disambiguated paths.
   There is no separate unnamed payload table to split or rename.
4. Lines 93–143 compare against a fabricated singleton. Borrow the full
   current export in Copy_Source. Reject impossible root shapes without
   history, accept exact current equality without history, otherwise page
   Versions as today. Preserve the no-history cases at
   workflow_transfer_darwin_test.odin:1304–1334. In particular a legacy
   first revision or its immediate legacy Update cannot have a prior
   directory export (prepare_darwin.odin:97–105,115–123 carries a bundle
   through document updates). Reject non-singleton or executable targets
   there before paging. Do not generalize that shortcut across restores
   or possible mixed histories. For each earlier nondelete entry verify
   page ID, sequence, kind and commit against keyed metadata, then fetch
   that revision's exact inventory and apply the same rendering and full
   same_tree comparison. No current activation requirement on H. Only a
   proven mismatch continues. Unavailable evidence, corruption, read,
   allocation or rendering failure stops before staging. Keep Page,
   Detail and Render fault injection and distinguish Out_Of_Memory.
5. Keep inventory in Copy_Run through synchronous publication. Release
   each historical owner per iteration. Release rendered bytes and index
   before backing storage, clear moves, unwind partial locals exactly once,
   and release inventory even when selection fails. Preserve steps 208–258,
   411–435, retained owners, checked releases and reporting after close.
   No pointers into moving storage or returned stack data. Preserve the
   existing render allocation fault and all one-file release counts.

## Descriptor publication

Product defects in odin/workflowcopy/local/publish_darwin.odin:33,506–519,
565–566,718–728 reject or flatten nested paths. tree_darwin.odin:10–69,
183–229 records directories without descendants. retire_files at
publish_darwin.odin:392–417 can only unlink flat files. Fix all three
operations together. The nested publisher case below currently returns
Invalid_Bundle even with a valid head.

* Keep the public Request, Proof and status contracts. In tree_darwin.odin
  implement bounded validation and descriptor traversal shared by read,
  compare, fill and retire. Keep small flat storage for the existing fast
  path and its exact fault counts. Use checked heap storage for expanded
  indexes, never a full array of 4096-byte paths per recursion level.
  Bound to 512 entries, depth 32, paths 4096 bytes, components 1–255
  printable ASCII excluding slash and backslash, no empty, dot, dot-dot
  or NUL components. Allow app..data. Reject duplicate, unsorted, folded
  alias, implicit parent, file prefix, unknown kind and nonempty or
  executable directory records. Charge paths and contents before growth
  with checked subtraction. Enforce the catalog frame cap for bundles
  and keep the full 1 MiB legacy file allowance. Destination limits stay
  separate. Reject OS limits safely.
* Use stable row indices, parent indices, basename, full relative path,
  kind and device/inode for both old and new trees. Sort observed rows
  by full path with identities attached (a, a.txt, a/x defeats naive
  depth-first order). Readdir through fresh descriptors, only skip dot
  entries, distinguish EOF and error. Walk one component at a time.
  Check named no-follow metadata before open, opened descriptor and
  binding again after use. Require same device, unique directory identity,
  owned ACL-free 0700 directories, single-link owned ACL-free regular
  files exactly 0600 or 0700, no forbidden roots, links or special files.
  Keep NOFOLLOW, DIRECTORY for directories, CLOEXEC, NONBLOCK for files,
  exact spelling, checked closes, EINTR, short IO and EOF checks.
  Read old bytes once. Compare subsequent observations in place with
  bounded chunks and exact child sets and identities at every level.
* In publish_darwin.odin retain private parent checks, lock, remnant
  detection and exclusive 0700 stage. Create explicit directories before
  children using make_dir and files with write_file in verified parents.
  Record every acquired identity immediately, including partial writes.
  Sync files and directories bottom-up through stage. Reopen and verify
  the entire stage. Use the same complete comparison at lines 731–769
  and 804–838 for gate, both sides after EXCL/SWAP and restored output.
  Keep old bytes until both sides verify and sync. Recheck nested bindings
  after a Before_Commit intervention before declaring success.
* Roll back only under the existing guarded root identities. Verify the
  restored tree or original absence, sync both parents. Preserve foreign
  arrivals and retained backup on uncertainty. For drop_stage and committed
  retirement preflight the complete tracked set, then remove only matching
  entries deepest first via pinned parents, rechecking identity, kind and
  link safety immediately before unlinkat, REMOVEDIR only on empty matching
  directories. Stop on unexpected children, changed old content, unknown
  identities or failed releases. Distinguish partial owned staging from
  complete displaced content. Never traverse to delete by path alone.
  Keep Recovery_Required, Committed_Unclean, exact retained paths and
  restart refusal. Assume exclusive private namespace with cooperating
  writers as before. No guarantee against arbitrary hostile same-user
  writes between syscalls. Keep helper visibility and each file below
  1000 lines by placing tree operations in tree_darwin.odin.

## Required before and after evidence

The old checks are correct for their cases. tests/workflow_copy/check.py:85–97,
280–316,436–448 covers singleton success and unresolved refusal. Keep
those assertions and both gap cases. Add a separate bundles group to
the default run at 467–491 and expose --only bundles. Extend the existing
consumer in tests/workflow_copy/consumer/main.odin and consumer_check.py.
Keep the production source allowlist and exact unit and release counts in
odin/workflowcopy/check.py and mise.toml unchanged.

1. Repeat the observed CLI case, equal-ID create and the renamed create.
   Require exit 0, exact resolved path LF, empty stderr, unchanged history,
   no implicit registration and no remnant. Independently enumerate with
   lstat without following links against a fixture map made before import.
   Compare root mode, all paths, types, exact modes, lengths and bytes.
   Include empty directories, hidden and zero-length files, binary NULs,
   an executable, nested contexts, a, a.txt and a/x, more than 16 entries,
   noncanonical JSON, repeated ID literals and escaped prompts. Test
   nodes/worker.json, occupied nodes with .noko-exported-payloads/worker.json,
   then both roots blocked with .noko-exported-payloads-1/Worker.json and
   worker-1.json, matching decoded IDs and references. Include an admitted
   command context as data only. Preserve case-sensitive spelling. Verify
   the precise root token delta independently of the product renderer.
2. For each result give a fresh catalog descriptor authority over its
   containing project. Explicitly import the directory under its output
   ID. Compare show with independently encoded canonical SHA-256 as in
   tests/workflow_register/check.py:147–200, unchanged revision and
   instance for identical exports under identical inputs, independently
   computed renamed revision and matching repeat admission for rename.
   Remove the imported directory, reopen and check out again. Require
   the same full map. Compare real executions before original deletion
   and after that second checkout. Use an authorized synthetic literal-only
   fixture with a standalone valid root plus nested inert assets. Run the
   exact workflow.json through noko run in a private cwd per
   tests/direct_run/acceptance.py:330–337. Also test the referenced literal
   case by following the exact independently asserted nodeFile and
   promptTemplateFile in each verified tree in the test only, checking
   ID and literal shape and constructing a fresh ordinary literal input
   from those bytes for the same offline runner. Compare exit, exact
   sentinel output and empty stderr against an independent expected value.
   Change only prompt content on update and require the changed output.
   No command, provider, grant or arbitrary projected plan runs. This
   proves offline fixture behavior across reimport. Direct tag 2 catalog
   launch remains Unsupported with no effects as required by
   tests/workflow_register/check.py:197–203. General bundle execution,
   legacy workflowId, user scope and detached payload synthesis stay open.
3. Test current and prior exact overwrites after asset-only update,
   changed directory set, restore and mixed file/bundle history. Force
   must preserve extras, missing files, missing empty directories, link
   substitutions, mode changes, edited payloads and mixed versions with
   identical roots. Include a stale sequence after identical restoration,
   wrong digest pair, inactive and deleted head. In isolated damaged
   databases swap content rows across revisions, remove/add entries,
   alter digest, path, kind or execute and truncate a nested file. Use
   fresh processes and check refusal without publication or secret output.
   Separately fail import for missing references, links and case aliases.
   Check exact and over-limit counts, lengths, depth and rename growth.
4. In the independent publisher consumer use a nested request and a
   separate expected old tree. Test stale fence, invalid indexes, ancestor
   and nested swaps, same-byte inode substitution, hard links, symlinks,
   FIFO, unexpected stage child, short read, close failure, allocation
   exhaustion through first success, rollback, blocked recovery and
   interruption at every existing barrier. Assert actual complete visible
   and retained trees, restart behavior, untouched outside sentinel,
   balanced descriptors and allocator counts. Keep all existing flat
   fault call numbers including consumer_check.py:338–340,457–524.
5. Add a fifth control to tests/known_faults_tools/mutations.py:97–139.
   In its staged copy mutate the unique production host handoff of the
   validated export to Request.tree to omit the last sorted entry.
   Use a focused CLI group with a final unreferenced z/sub/asset.bin,
   so the remaining tree is valid and publishes successfully. Run the
   same independent map oracle as in (1). Require the unedited staged
   executable to pass first, exactly one edit, successful mutant build
   and publication, then failure naming exactly missing z/sub/asset.bin.
   A compilation failure, unrelated assertion or general refusal cannot
   kill it. Use the gate's linked CLI build inputs and check_modes.plain(),
   stage any required ignored links to the same local pins and keep
   binaries under private .raven scratch. Preserve M1–M4 and bounded
   scheduling. Keep the independent ancestor checks.

## Verification ownership

During development reuse the runner-built CLI for unchanged inputs.
For changed executable inputs use the baseline build command with a
distinct report path and the isolated consumer invocation below in the
same private scratch convention. Resolve the inherited Odin root before
changing HOME, use mktemp -d "$root/run.XXXXXXXX", TMPDIR, TMP and TEMP
there, private HOME and XDG directories, and remove only that run. Keep
logs outside disposable scratch. For type-only work use odin check with
the project vet flags and modes from scripts/check_modes.py. No release
setting, global changes, external services, credentials, GUI or real home.

```sh
mise exec -- python -B tests/workflow_copy/check.py --only bundles .raven/check/noko
```

The automatic verify node owns this single foreground batch on the sealed
implementation commit. No duplicate development batch. Integration owns
--all.

```sh
mise exec -- python -B scripts/migration/run_checks.py --jobs 1 --report .raven/completion/roundtrip-checks.json \
  test:catalog verify:workflow-copy verify:known-faults-tools \
  verify:workflow-register verify:catalog-admission verify:catalog-durable \
  verify:workflow-convert verify:workflow-library verify:direct-run \
  verify:cli-matrix verify:packages verify:safety verify:check-modes \
  verify:migration-ledger
```

Record commit, each terminal exit and complete log path, including
builds, focused probes, mutation witnesses and runner. Missing or
incomplete evidence stays open. For any ledger failure follow
registry-ledger-review.md. Preserve exact expected and observed digests,
first failing check, keyed records, witness spans and group deltas.
Reconstruct the base and sealed raw input maps including cmd/noko
siblings, compare full SHA-256 per path against the commit diff, separate
pre-existing drift and diagnose other failures independently. Leave
noko-p3-ledger-discrepancies.md for independent reconciliation. No
post-change result or ledger verdict is claimed in this design.
