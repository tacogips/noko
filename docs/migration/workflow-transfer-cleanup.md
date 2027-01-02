# Checked cleanup for direct workflow import and export

Design base `ffe3349f6c537acc4dbb33fcd1e68d33129b90bb`. P1 confirmed by
source inspection. No incoming report or execution evidence was supplied
with this step. No runtime reproduction, verification or acceptance claimed.

## Evidence and boundary

At Rust `a5e62e1a`, `src/commands/workflow/import.rs` 98–168 and
170–268 discover in argument and sorted directory order, materialize the
batch, perform one atomic import and record versions before printing IDs
or count and records. A version error can follow publication. Rust opens
the session before discovery. `export.rs` 156–174 and 460–558 read the
visible snapshot, check the directory or file write before printing its
path, or render to stdout. These actions rely on drop for handles. They
supply no checked Darwin close guarantee. Keep the stronger native preflight
and publication rules in [operator gaps](noko-operator-gaps.md) §§3–5,
especially invariants 1–8 and the two host orderings.

`odin/cmd/noko/workflow_cli_darwin.odin` 389–394 dispatches both verbs
before the sibling close checks at 456–466. In `workflow_transfer_darwin.odin`:

* `visit_source_entry` discards the child close even for a selected bundle.
  `discover` discards the argument directory and leaf parent closes. A good
  listing followed by any such failure can still reach a write.
* `workflow_import` and `workflow_export_run` defer unchecked root and
  owner closes and also call `catalog.close` on success. At
  `odin/catalog/owner_darwin.odin` 119–156 that wrapper hides
  Cleanup_Failed. The defer calls close again on an empty owner (currently
  rejected before a second OS close), or retries a retained owner and
  drops its folders even if still retained. Quarantine short-circuits
  the explicit call. Success can reach stdout before folder cleanup.
* `open_destination` ignores predecessor close after opening the next
  component. `place_export` ignores the final parent close even after a
  successful rename and sync. Both can produce a success path.

Change only that transfer file and `workflow_transfer_darwin_test.odin`
in the same package. Preserve imports, file privacy and the production
file limit of 1,000 lines. Keep mutation dispatch, grammar, formatting,
catalog APIs, locks, and shared staging untouched. This covers descriptors
owned by the transfer host. The separate unchecked top in
`workflow_cli_load` and internal releases in `catalog/input_darwin.odin`
remain open for shared-reader review. Do not duplicate the reader.
`private_stage_darwin.odin` 122–145 reports holder close trouble itself.
Its boolean means removal, so preserve the warning and retained-location
contract. It cannot tell this host that a holder close failed.

## Private contract and release order

Keep both run entries taking `workflowcli.Request` and `mem.Allocator`
and returning `int`. Use one package-private `Transfer_Host` value with
borrowed `data: rawptr`, `acquire: Import_Acquire` (rawptr to
Catalog_Access, catalog.Owner, int), `close` taking rawptr and
^catalog.Owner returning catalog.Close_State and catalog.Error, and
`release` taking i32 and rawptr returning bool. Nil selects the real
operation for that verb (.Write or .Read with the existing acquisition
message, catalog.close_checked, catalog_release_folder). Keep the hook
implementations in tests only. No environment switch, public verb or
production fault selector. Pass the host synchronously to private
`workflow_import` and `workflow_export` taking request, allocator and host
and returning a private Transfer_Result value with reply and diagnostic
strings, code int, parent_failed and catalog_failed bools for secondary
lines. Success requires code zero, nonempty reply and no failures.
Adapt the existing private test calls without
changing their assertions. Keep both array allocations in workflow_import
for its named failure probes. Use one private reporter taking Transfer_Result
and returning int. Acquisition and catalog_exit may already have
explained an empty primary. Never print an empty or duplicate line.

Use existing Walk_Release for directory descriptors and streams, separate
from catalog folders and File_Write. Use ordinary local results and
explicit closes before returning (safety guide §2). The command arena
owns input, detail bytes, paths and rendered output until reporting ends.
Keep literals borrowed, check every new allocation and C copy before use,
including destination components and leaf, and retain the nonempty OOM
fallback. No pointers into a returned stack frame or growing buffer.

1. **Discovery.** Keep open_leaf_parent and the bounded visitor. On
   fdopendir failure release the still-owned copy once and fail. On
   success only closedir owns it. Close each opened child after its
   inspection and any inner stream, including ignored directories. Record
   a failed child release as Uninspectable at its name via note_fault
   after recording any same-name primary fault. Continue the ordered
   reduction, preserving link, stray, read, ninth-source and earlier-name
   precedence. An otherwise successful scan must fail even for an ignored
   child. Split borrowed inspection from owning wrappers so every return
   closes the argument directory then parent, including direct files
   (parent only), allocation failures and refusals. Attempt both even on
   error. Keep the primary diagnosis, otherwise use cannot_inspect on the
   offending path. Restore the incoming source length on refusal, retaining
   earlier arguments and dropping only arena-backed additions. Never load
   a partial selection. Discover all arguments, then read and compile all
   before acquire. Keep one level, byte order, bounded selection plus one,
   8 items, 1 MiB each, 4 MiB total and all existing path restrictions.
2. **Catalog.** Failed acquisition transfers nothing. On every successful
   acquisition save the operation result and quarantine bit before exactly
   one checked owner close, even on rejection, error or quarantine.
   Follow copy_held and copy_complete in `workflow_copy_darwin.odin`
   380–411. Only Closed with .None and no quarantine is clean. Retained
   (including zero) keeps SQLite, fences and both folders until process
   exit. Never retry or release roots there. Closed and Cleanup_Failed
   consume the owner. After SQLite the catalog attempts candidate, writer,
   config lock in order. Use catalog_close_root_with once after consumption,
   store then distinct config even if store failed, once for an alias
   (`catalog_darwin.odin` 313–318). Never close an attempted fd again,
   including on EINTR. No copied owner or remaining release defer.
3. **Import.** Call import_batch exactly once under the existing authority.
   Close owner then eligible folders before formatting or emitting a reply.
   Keep the original refusal, catalog_exit status and line, or exact
   UNKNOWN_COMMIT first. Append one `catalog did not close cleanly` line
   on concurrent cleanup failure. Unknown stays unknown even if quarantined.
   Confirmed commit plus unclean release gives only
   `the import was committed but catalog cleanup failed; run noko workflow list`.
   Keep NOT_PRINTED for postcommit formatting failure. Never roll back,
   resubmit or suggest a blind retry.
4. **Export.** Keep registry_detail with complete-file requirement, scope,
   caller, visibility and decide_show rules. Close owner before cwd,
   rendering or placement. An unclean owner blocks all three. Keep both
   verified folders open through the last placement check, including
   comparison of both device/inode pairs. Close eligible roots even on
   missing, refused, cwd, rendering and placement failures and stdout-only
   success, before any success bytes. Keep workflow_export_reply's existing
   request, allocator, File_Write default and pair of strings. A clean
   nonempty path reply with has_file or has_dir proves publication if a
   subsequent root close fails. Never infer publication from flags alone.
5. **Placement.** Open the successor under the held parent, release the
   predecessor, then advance only on success. If release fails, release
   any acquired successor once and return invalid export destination.
   Preserve NOFOLLOW, DIRECTORY, CLOEXEC, private creation, fstat and
   catalog exclusions. Close any rejected fd. Build the full response
   before placement. Factor the held-parent work into a private helper
   borrowing parent i32, directory, leaf name and text strings, bundle
   bool, allocator and File_Write, returning published bool and diagnostic
   string. Preserve private directory checks, exclusive creation or
   regular replacement with mode preserved, staged write/sync/close,
   still_at and rename flags. Only rename success consumes the stage.
   Never inspect or remove its old name afterwards. Keep identity-guarded
   cleanup on failure, holder reporting while parent is live, then parent
   fsync after publication, then one checked parent release on every path.
   No deletion of created ancestors, rivals or published content.

Every new cleanup-only failure returns 1 with empty stdout. Before rename
keep the existing placement refusal. After rename keep the existing
parent-sync failure verbatim, otherwise a failed parent close gives
`the complete export was published, but its parent close failed`.
A root failure after clean placement gives
`the complete export was published, but catalog cleanup failed`.
For stdout-only or blocked export use `catalog did not close cleanly`
when cleanup alone failed. Preserve any earlier primary with its original
status. For a concurrent parent close failure add `export parent close failed`
after the primary (pass a borrowed optional ^bool through placement and
reply for this secondary flag). Then report concurrent catalog cleanup
once. Keep each line separately bounded by workflow_cli_say, even if
the primary fills 512 bytes. Set secondary flags only for failures
not already explained by the primary. Keep existing staging
warnings independent. Preserve successful text and sorted JSON byte for
byte, input order, digest and sequence, compact/pretty layout, path
spelling, one response LF and no file LF. Preserve usage status 2 and
write failure handling. A partial stdout write cannot be recalled.

## Required evidence on the implementation

Extend helpers called by the already selected
`workflow_export_refuses_before_placement` in tests/workflow_cli/check.py.
Keep every existing selection, count, allocation site, rival and capture
control. Also run `walk_and_listing_release_errors_refuse_the_import`
explicitly. The operator-gaps unit list alone does not run these host tests.

* Use one isolated child per row with checked private paths and fresh
  synthetic config, store, cwd, HOME and temp directories under the
  prescribed private run root. Resolve the build root before changing
  HOME. No ambient catalog fallback, credentials, providers, desktop,
  network or real home. Capture both streams and terminal status, check
  setup and capture failures, reap every child and remove only owned
  scratch. Reset thread-local hooks before their borrowed context ends.
  Observe the actual reporter and assert ordering before the first success
  write. Include clean production defaults in isolated CLI controls.
* Record ordered calls by role and acquisition generation, with independent
  attempted, actually released and injected counts. Fail only **after**
  real close succeeds, or after close_checked returns Closed and .None
  (substitute Cleanup_Failed and .Write_Failed). Never count a genuine
  failure as injection. Require exact hit counts, no unplanned call,
  immediate EBADF before reuse and descriptor balance. For Retained
  deliberately keep the live owner and roots, prove the fence with a
  second open and checked probe releases as in probe_refused, then exit
  the child. Do not fake retention after consuming the owner. Reopen in a
  fresh process after exit. Exercise alias and distinct folders, each
  failure and both together, owner plus folders and quarantine.
* Inject at each walk position including direct parent, outer directory,
  selected and ignored child, inner stream, predecessor with open successor
  and final parent. Combine with earlier malformed input, refusal, ninth
  source, read and allocation faults. Assert exact diagnostic, zero acquire
  and unchanged database for discovery failures. Check no stage or changed
  target before rename, also for owner failure. Check stdout, file and
  directory exports, missing source, private mode, catalog identity,
  symlinks, rival inode survival, stage remnants and unchanged catalog.
  After late failure reopen and compare the entire new bytes and mode.
* Check create and mixed overwrite after each late error by reopening
  and comparing exact heads, history, activation and bytes, one advance
  per committed ID. Compare refusal to the unchanged baseline. Pair
  Unknown with cleanup failure using a test-only call to the production
  result classifier with a real acquired owner and supplied outcome.
  Exercise both unchanged and already committed fixtures, labeling this
  as classification evidence only. Likewise pair parent sync error with
  close failure using the real placement result classifier. Keep actual
  interruption and durability probes separate. Require controls that
  detect swallowed errors, early output, skipped second release, retry
  and removal after publication.

## Gates and pins

No new state machine, persistence transition or exact algorithm. This
is synchronous handling of existing results. Preserve
`odin/workflowcli/transfer.qnt` safe (only admitted changes, exact
increments and protected rows) and `proofs/WorkflowTransfer.lean` under
that package, all five public theorems. Neither proves descriptor cleanup.
Keep tests/operator_gaps/check.py's seed 12345, 1,000 samples, 12 steps,
six named witnesses, production replay, four source mutants, five crash
cuts and all negative controls. New transitions or exact algorithms would
require separate prior design and model or theorem review.

Keep Raven `9fb5bc05a5e8e5299daec843e15e59b1f72c0258`, bootstrap,
toolchain, formal inputs and all locks unchanged. The browser launch
manifest lists this production path and its direct imports for the CLI
graphs. Expect no structural change. Recompute affected build receipts
and binary evidence. Compare base and sealed raw ledger input hashes,
sibling sets, witness spans and group deltas per registry-ledger-review.md.
Separate prior drift from this diff. Never refresh pins, validation tools
or expectations here. Preserve prior evidence, including the descriptor
bitmap control in noko-p3-commands.md. Reuse only intact successful logs
for identical covered inputs including options, transitive imports, tools
and Raven revision. Keep current consumer replay separate.

Coordinator owns foreground verification on the sealed commit. Require
diff review, Odin check of main and tests with project vet flags and
-o:none, leak-failing native tests, focused controls above, test:catalog,
verify:operator-gaps, verify:legacy-workflowcli, verify:workflow-copy,
verify:workflow-convert, verify:catalog-durable, verify:cli-matrix,
verify:browser-launch, verify:packages, verify:safety, verify:check-modes
and verify:migration-ledger. Retain the remaining operator-gaps §11
integration gates, all importer checks, full suite at final integration
and separate release modes. Record commit, command, mode, final exit and
complete log path for each. Missing, stale, incomplete or timed-out
evidence leaves the gate open. All implementation and verification remain
pending.
