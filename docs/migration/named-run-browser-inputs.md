# Named run inputs to the browser launch gate

## Decision and evidence boundary

Keep the accepted test selection correction. Base the proposed bounded
Slice A lock change on the integrated single-exit tree. Retain independent
review between selection and lock admission. The
invariant is equality of the independently admitted source map, the
gate's source selection and the compiler's checkout inputs for each
build on each architecture, with exact direct byte identity and unchanged
browser dispatch. Follow [CLI selection](cli-test-selection.md),
[graph review](cli-browser-graph-review.md) and the
[launch contract](browser-launch-gate.md). This is source inspection
only. The amendment adds no runtime obligation. Lock implementation,
independent review of the actual lock and final gate verdicts remain open.

Freeze B = `b5df3bf862390c9a473caa84331c5072e5693787` and
H = `3cee27ee01f097afaf4a1402b1674fd50dd66cb9` before this document.
Both have the same tracked `tests/browser_account/launch.json` blob
`1f196d56567851f38e7c11206b814b3087376380` and `gate.py` blob
`a1e90a4ea1c1ed39e56f080d8254939681c84bba`. Keep v1 and the original
raw manifest SHA-256
`ca29ac9a71de137bfab8b80b190579caafc4690427009028c6e06e97d45cf278`
as the comparison base. B's digest-only precedent grants no authority
to change task definitions.

The supplied read-only `.riela/incoming/ngraph158.log` and
`ngraph158.json` (reported JSON SHA-256
`f045ab6442ae7bb4c97ae30068998ba8453acce1ee682ff5f0b98576c594b38d`)
describe H against B's lock. The probe catches the inventory refusal
`reviewed source bytes: inventory or identity changed` and compares
graphs separately. It has no recorded terminal status here, no B source
walk and no compiler verdict. It cannot establish the checks after the
first refusal. Preserve it unchanged.

### Integrated baseline

* T = `c1dba91ad64f7688076c6d56d66d528b645a1bba` is the accepted tag
  change. Step 1 below records its historical contract. Keep the tag.
* C = `f54a1f964fb9d44817884caa18b26074d0752964` is the single-exit
  change in the [dispatch design](named-run-dispatch-ledger.md).
  Its ledger baseline A is `d04e7a5cc` and its intermediate B is our H.
  Keep the original browser B distinct.
* CT = `0c333b6996bb0934d964c5a8f606ef50e7c1d331` integrates both.
  Against T only the dispatch design and main.odin differ. Against C
  only this design and the tagged test differ. CT retains both B lock
  blobs. L denotes CT's product and test inputs with only the proposed
  manifest and matching pin edits below. Record the actual parent and
  recheck input identity across intervening documentation commits.

The supplied `.riela/incoming/ngraphT159.json` (SHA-256
`eeb6fb02367fcb39f738e6f0bb631ac37f132cd5fc4c0da3809205bb1a0f5205`)
and `ngraphCT161.json` (SHA-256
`8f431c01fc2bf2da4cf390dc90eec9d24505bc9dc92b3ff3672befdacfad07be`)
differ only in revision and the observed main length and digest. This
accounts for the comparison difference in `ngraphCT161.log`. Both
record B's inventory refusal. Their separate graph observations agree
on every delta below, including ordered edge fields. The CT log supplies
no terminal status, linked compiler export or successful gate traversal.
The H and T observations in `ngtestH159b.log` and `ngtestT159.log`
report compile and execution status 0, 4,255 checkout test inputs and
five successes each. Keep those and the historical dependency and tag
observations scoped to their own trees and recipes.

### Comparison matrix

Use each row independently on Darwin amd64 and arm64. Counts are expectations
for selected checkout files, never substitutes for path and edge equality.

| Build ID | B | H | T | CT | Proposed L |
| --- | ---: | ---: | ---: | ---: | ---: |
| odin/localweb:test | 16 | 16 | 16 | 16 | 16 |
| odin/webauth/local:test | 22 | 22 | 22 | 22 | 22 |
| odin/webhost:test | 720 | 720 | 720 | 720 | 720 |
| odin/webcli:test | 1028 | 1028 | 1028 | 1028 | 1028 |
| tests/browser_account/replay:test | 19 | 19 | 19 | 19 | 19 |
| tests/browser_account/replay | 14 | 14 | 14 | 14 | 14 |
| odin/cmd/noko | 3017 | 3023 | 3022 | 3022 | 3022 |

Before editing, freeze B's sorted unique arrays, exact seven build
configs per target and exact union of edge keys (3,310 rows). Require
B's own direct inventory and all 14 graphs to match its lock on a
complete canonical tree. Reconcile H independently against that same
base using the literal deltas below. Require zero removals B to H or
B to T, CT or L. Require identical selected paths and edges from T
through CT to L. All twelve non-CLI comparisons have zero differences throughout.
Keep the ordinary replay separate from its test build. There is no
locked CLI test build. Missing sparse paths, unprepared dependencies,
unresolved imports or unexpected baseline drift block admission. Never
infer a deletion from a sparse view or fold a baseline repair into L.

## Step 1 — isolate one pure test file (accepted T)

In `odin/cmd/noko/named_reply_darwin_test.odin` (H blob
`5f0b6f7fb7d0a3ab7e269389c73fcd01c8e84c15`, introduced in
`2ea088655`) prepend exactly `#+test\n` before `#+build darwin`.
Removing those seven bytes must recover H byte for byte, mode 100644.
Change nothing else. The suffix lets `selected_file` inspect the Darwin
constraint but does not set test mode. Selection becomes previous
selection AND test mode. On both ordinary CLI graphs H minus T is
exactly that path. Its H edge is package main, imports in order
`../../flowplan`, `../../flowrun`, `../../planhost`, `../../runhost`,
`core:mem`, `core:strings`, `core:sys/posix`, `core:testing`, empty loads
and links. The local packages retain ordinary importers. No transitive
checkout loss is authorized. The new runhost confirmation and entry
tests already carry the tag. Leave all existing test edges in place.

The file contains exactly five `@(test)` procedures of type
`proc(t: ^testing.T)` and four file-private declarations. Preserve
`Named_Reply_Test_Write`, `NAMED_REPLY_OBJECT_FIXTURE`,
`NAMED_REPLY_OBJECT_LINE` and `named_reply_test_transfer :: proc(ctx: rawptr,
fd: posix.FD, data: []u8) -> (int, posix.Errno)`. Their only consumers
are in this file. The test owns the fixed sink and borrows it to the
synchronous transfer, which copies bytes before return. The plan test
releases each opened plan. No production declaration depends on these
fixtures. Keep the following exact selection.

* `main.named_reply_preflight_checks_admitted_object_seed`
* `main.named_reply_delivers_exact_terminal_envelopes`
* `main.named_reply_delivers_bounded_worst_case_text`
* `main.named_reply_refuses_invalid_projection_without_stdout`
* `main.named_reply_checks_transfer_progress_and_errno`

Require the unchanged global tag scan and strict production object
query to expose the H file, then the scan including its controls to be
clean on T. Keep `--require odin/voice --forbid-tests-under odin`,
runhost inclusion and Raven exclusion. Check the actual linked CLI too.
Do not filter suffixes, tag a worker, weaken a query or change staging.

Freeze the ordered source and qualified test roster by package, target,
guard and fixture configuration before the edit. Direct CLI directory
line counts for standalone `@(test)` markers are 741 at B and 746 at H,
including conditional declarations. Require B's entire applicable roster
plus exactly the five above at H and T, with H and T test exports equal
in paths and only the prefix differing in source bytes. Reconcile every
guard and any other annotation independently. Counts alone cannot prove
execution. Preserve original suites including the prior 189 declarations
across packages and all specialized selections under their own flags.
Use one test binary per tree and flag set with fatal bad memory, one
test thread and state logging. Require the five explicitly through
`tests/native_tests.py` and the full original selections in their owning
harnesses. Record one clean summary per run, exact qualified successes
once each and zero exit. Reject substitutions at equal count, missing,
unknown, repeated, skipped or failed tests and empty fixture journeys.

Preserve all worker APIs and call sites byte for byte. In particular
`events_reply_worker_darwin.odin` retains `Ees_Reply_Test_Transport`
(store, one grant, setup), `ees_reply_test_transport_open :: proc(f:
^Ees_Reply_Test_Transport) -> bool` and `ees_reply_test_transport_close ::
proc(f: ^Ees_Reply_Test_Transport)` under `EES_REPLY_TEST_CUTS` even in
ordinary builds. Compare ordinary and test builds with cuts off and on.
Keep credential checks, nil setup by default, private CA and loopback
grant with cuts, setup borrowed through exchange and client closed
before roots. Only the cuts test adds `main.events_reply_process_fixture`.
Keep the separate staged worker and CLI, serve/preview, both refusals
and all six exit-86 cuts with recovery in `tests/event_reply_worker/check.py`.
A missing production API or altered test journey stops step 1.

## Step 2 — admit the product delta and bind the lock

Freeze these five new `odinEdges` rows from source before comparing
discovery. Paths are relative to `odin/`. Each has `loads = []` and
`links = []`. Insert each full path exactly once in sorted position in
each ordinary CLI array only, and each edge once globally (3,315 total).
The table gives the complete imports in the gate's sorted unique order.
Check source order and aliases separately. For example, in the existing
edge below, source alias ph precedes pkglocal while the lock sorts
pkgstore/local before planhost.

| Path | Package | Imports |
| --- | --- | --- |
| cmd/noko/named_reply_darwin.odin | main | `../../flowplan`, `../../flowrun`, `../../noderun`, `../../runhome`, `../../runhost`, `core:mem`, `core:sys/posix` |
| noderun/reply.odin | noderun | `../flowcore/result`, `core:mem` |
| runhost/named_confirmation_darwin.odin | runhost | `../flowplan`, `../flowrun`, `../runstate`, `../runstore`, `../stepgrant`, `base:runtime`, `core:mem`, `core:sys/posix` |
| runhost/named_entry_darwin.odin | runhost | `../flowrun`, `core:mem` |
| runhost/named_sink.odin | runhost | `../flowplan`, `../flowrun` |

Change one existing edge, `odin/cmd/noko/package_named_run_darwin.odin`
in package main. Insert `../../directrun` after `../../catalog` and before
`../../pkgstore/local`, retaining `../../planhost`, `../../runhost` and
empty loads and links. B already reaches directrun from direct_run,
runhost from main and noderun through noderun/host. Selecting a package
includes its eligible siblings. The five files add no further checkout
paths. No test edge enters the lock. No production source gets a tag.

### Why each input belongs

* `a229f10ae` added the directrun import for `named_combined_start ::
  proc(st: ^Named_Run_State, req: ^runhost.Request, completed: ^bool = nil,
  reply: directrun.Run_Reply = .Default) -> int`. Default still uses
  catalog_main and prints the number. Named_JSON selects the confirmed
  host writer. Preserve release and retained-owner cleanup on both paths.
* `2ea088655`, `7ba01f5b9` and `a229f10ae` supply the CLI preflight,
  diagnostics and writer. User and installed-package paths in default_run
  call `named_reply_preflight :: proc(plan: ^fp.Plan, a: mem.Allocator)
  -> bool` before reservation. Keep missing and surplus grant rejection,
  pin checks and zero child or number on preflight denial.
  `a60a49cc8` supplies runhost's `named_preflight :: proc(p: ^fpl.Plan)
  -> (object_seed: string, ok: bool)` and `named_sink :: proc(p: ^fpl.Plan,
  i: fpl.Step_Index) -> (Named_Value, bool)`. A seed borrows the plan
  through validation only. Workers cannot publish an ordinary finish.
* `0ed083ef0` and `b6aae8bd3` supply `runhost.named_json_main ::
  proc(req: Request, host: ^Catalog_Host, write: Named_Write, ctx: rawptr,
  completed: ^bool) -> int`. Request storage, host, context and completion
  are borrowed through return. Only the initiating acknowledged capture
  may reach `named_confirm :: proc(req: Request, report: ^Report, capture:
  ^Named_Commit, a: mem.Allocator, out: ^Named_Confirmed) -> bool`
  (`a327a9e97`, `8c06fea20`). Keep two matching replays, binding and
  descriptor checks, checked release and close before publication.
  `Named_Write` is `proc(ctx: rawptr, id: u64, status: Named_Status,
  kind: Named_Value, value: []u8) -> bool`. The CLI's named_json_write
  borrows confirmed bytes only during that call. The host wipes them.
* `e4f978eab` supplies `noderun.encode_reply_value :: proc(kind: Reply_Value,
  src, dst: []u8, a: mem.Allocator) -> (int, Failure)` for preflight and
  delivery. Preserve disjoint borrowed buffers, zero length and wiped
  destination on failure, caller wipe on success. Keep `named_reply_deliver
  :: proc(id: u64, status: Named_Reply_Status, kind: runhost.Named_Value,
  value: []u8, a: mem.Allocator, transfer: Named_Reply_Transfer, ctx:
  rawptr) -> bool` and its synchronous transfer type matching the test
  callback. Preserve the line bound `2 * (6 * fr.MAX_TEXT_BYTES + 2) + 256`,
  invalid zero tags, short writes, EINTR, error diagnostics and wiping.

### Direct bytes and dispatch

Of 78 sorted unique `sources` rows, change only length and SHA-256 of
`odin/cmd/noko/main.odin`. Independently hash raw blobs and canonical
files including final newlines before accepting either side.

| Tree | Length | SHA-256 |
| --- | ---: | --- |
| B | 34571 | `85588e8e772081aebb17377e26ef25094bcd17ba95db3d666f9e9c3685ff2123` |
| H, T | 34648 | `a807cb3103dc2f8e0b04b1eae54d52f406a41e1206d0d337b4b424d48bb66a35` |
| C, CT, proposed L | 34573 | `b4464b320b6ef80ef0e55476a8af8da262b3ec5f9b6b50c49f455d7f4c5b3f93` |

At H and T, `a229f10ae` had separate claimed and standalone exits.
Bind L to CT blob `64892cbce43896cb55e8888c7d0980a937487262` (100644).
C moves the comment to 577–578 and combines those exits. Preserve
media, durable verbs, child, rerun, model, snapshot scan and ordinary
store, review-run and HTTP priority. Only the residual tail reaches
CT 611–614, with the ledger witness ending at 613.

```odin
	if len(args) >= 3 && args[1] == "workflow" && args[2] == "run" {
		os.exit(run_retention_exit(direct_named_alias_main(args[3:], &completed) or_else
			phcli.run_main(args[3:], &completed), &completed))
	}
```

Keep these Darwin interfaces and their actual callers.

```odin
direct_named_alias_main :: proc(args: []string, completed: ^bool) -> (int, bool)
directrun.parse_named_alias :: proc(args: []string) -> (Run_Options, Refusal, bool)
phcli.run_main :: proc(tail: []string, completed: ^bool = nil) -> int
run_retention_exit :: proc(code: int, completed: ^bool) -> int
direct_run_main :: proc(args: []string, completed: ^bool = nil) -> int
direct_named_run :: proc(options: ^directrun.Run_Options, completed: ^bool) -> int
named_run_main :: proc(o: ^directrun.Run_Options, tail: []string, completed: ^bool = nil) -> int
```

Evaluate the alias once. Output seen at a scanned option boundary
claims even a refusal (direct diagnostic, 2). Only a valid .Named
with .Named_JSON executes. Keep any claimed code, including zero.
Only (0, false) evaluates the standalone arm once on untouched argv,
through darwin_host and execute_run_windows. Main owns the initially
false completion bit. Both paths borrow argv and the bit synchronously.
After delivery, trace close, completion publication and releases,
run_retention_exit consumes the bit once, clearing true before signal,
arm and arena checks. Preserve the code and at most one automatic finish.
Keep fresh terminal and joined standalone rules even on delivery failure.
Help, refusal and reopened terminals confer no completion.

At 769–774 top-level run still passes args[2:] to direct_run_main
under retention. parse_run preserves submit priority. Only a selected
named route with Output consults the alias there, with decline refused.
Ordinary named and successful explicit selections share direct_named_run,
which owns the MAX_DELEGATED array through named_run_main. Keep
workflow-call separate. In default_run_darwin.odin the user named_check
callback and installed plan check precede reserve at 376. Line 405
passes o.reply and completed to named_combined_start. The explicit arm
passes named_json_write and nil context to named_json_main. Its
named_json_run captures through execute_catalog and named_json_deliver
confirms before calling the writer, which uses named_reply_write and
named_reply_deliver with named_reply_fd_write. Preserve the ownership
and failure rules above.

Exact top-level serve still exits through `webcli.process_main(args[2:])`
at 413–416 (exit 37). Review guards, arguments and ordering directly
because main is outside the 23 lexical procedure rows. Keep client
before --account-console, both quota exclusions and cursor refusals.
On the account route process_main calls account_main with tail[1:].
It calls parse_account, handles help and refusals, checks grants and HOME,
then calls webhost.serve with the default profile and enabled account
mount. Preserve conflict checks and serve_account → account_start →
account_elect_and_serve → account_serve_loop. Keep dispatch.entry verbatim,
including parse_account before account_main in that list despite the
caller direction. Compare all 23 ordered call lists including
repeats, nativeObservations against replay.FIELDS, health and numeric_document
only, and zero lifecycle, account, ordinary_resource, graphql, worker or
session_database_creation dispatch. Preserve historical witnesses.

### Relationship to the ledger

The supplied `nlproj160.log`, `nlsel160.log` and
`review-single-exit-keyed-audit.json` support a separate manual
reconciliation in `noko-p3-ledger-discrepancies.md`. Relative to ledger
A, preserve 152 exits and nine retained exits. H/T's 153 exits collapse
back to 152 at CT. Only slot 105 changes against A (os at 612, lines
611–613, SHA-256 prefix `1311375c4f62965b`). Keep its predicate and
prefix and the union of both former routes' roots and immediate callees.
Keep validation 106/107, S3 serve and S3 127/128, service 141 and
direct run 147, including the earlier direct_run_main callee changes.
The selector observation reports 569 commands and 235 matches with no
lost witnesses. Preserve the full keyed and inverse checks.

That explains exactly three proposed ledger digest cells. The exit
changes **dispatch**, its reference changes **capabilities** at
`cli:workflow run` (line 186), and the audit's own source reads change
**inputs** (16 paths against A). Keep findings and every other cell.
The dossier is outside the launch inputs. Its review and the unchanged
ledger audit pair remain independent of browser admission. Neither
projection authorizes generating or refreshing the other.

The tracked B to H diff intersects no other direct row. T's tag excludes
only the test. C changes no build guard, import, load, link or package
in main and touches none of the six edge sites or browser procedures.
Thus the five insertions per CLI array, five new edges and one import
edit stand exactly as proposed. Only the proposed direct main identity
changes from T, so derive the outer pin anew after manual review.
Recompute all 77 unchanged rows, Python roots and resolved edges with every endpoint
bound, recursive Quint and Lean inventories, packed browser.html (14,840
bytes, SHA-256 `d04e3c5e4fba59ba41cfc94a913c278bfd0c0b21f8057cf8c1f6da4f8a7dc047`,
cap 15,360), asset receipt, trace names, witness membership, operands,
mutation anchors and native selections. Require unchanged gitlinks,
Raven revision, tools, prepared inputs, miseBaseline and exact miseTask
with mandatory dependency once. Compare every remaining field verbatim.
Separately account for changed common-file bytes in compiler receipts,
including catalog, workflow, directrun, flowplan and runhost bodies.
Unchanged edges do not certify unchanged implementations. Desktop moves
outside the closure confer no authority to prune it.

After independent admission commit only the listed edits in
`tests/browser_account/launch.json` and the single matching
`MANIFEST_SHA256` literal in `tests/browser_account/gate.py` together.
Preserve formatting and final newline. Independently digest the final
raw bytes and review the exact diff before pinning. No generated refresh,
new direct rows, validator, scheduler, task, model or other pin edits.

## Coordinator acceptance and refusal evidence

1. Compare each tree using its own root, complete pinned dependencies,
   prepared Hako SQLite and HTTP TLS, matching SDK, compiler, collections,
   attributes, defines and modes. Require strict decoding, sorted unique
   arrays and exact edge union before map conversion. For every cell
   compare `odin_graph(root: Path, entry: str, target: str, test: bool)
   -> dict[str, Edge]` to the independently frozen map. Edge is package
   string plus imports, loads and links as ordered string lists. Record
   both path differences and all common field differences. Review literal
   sites, aliases, repeated imports and guards separately. Require L's
   load_manifest, check_inventory, closed_context and check_graphs on
   both targets. The normal invocation covers only the host architecture.
2. Preserve B-lock rejection of H, T and CT at direct bytes. Separately
   compare the old graph on T and CT to expose precisely five additions and one
   changed edge on each target. Require L's proposed map to reject H's
   extra test. In isolated controls require stale raw pin failure, stale
   main (including H/T bytes against CT) with a matching outer pin to
   fail source identity even with equal T and CT graphs, omission of
   each product row or the directrun import to fail graph equality,
   and rejection of duplicate, reordered, substituted, one-target-only
   and orphan rows by the exact comparison. Keep a dispatch change with
   matching byte identity in the control inventory detectable by call
   comparison. Require each intended failure with clean neighbors.
   An earlier failure cannot witness a later check.
3. Retain actual compiler JSON exports for every cell and applicable
   mode, using the gate's exact ordinary and test recipes, replay
   collection and `-export-dependencies:json` with a private report file.
   Use build_inputs and dependency_report against the reviewed map.
   Require exact checkout source_files including vendor, only approved
   load_files with the numeric document mandatory where listed, and
   bound compiler library, archive, system link and SDK stub bytes.
   Reject duplicate paths, aliases, escapes, missing loads and unexplained
   changes. Only the existing isolated mutant copy remap is permitted.
   Compare before and after hashes. A directory listing, lexical walk,
   object query or CLI test export cannot replace linked build evidence.
4. Keep CLI vet, package, safety, check-mode, importer, worker,
   run-defaults and direct-run gates including ordinary and driver
   journeys and negative controls. Preserve `verify:browser-launch` on
   both Darwin hosts with none and release-added speed under existing
   mode selection. Keep eight gate and six replay controls, native
   6/7/4/3/4, AccountPort audit, exhaustive safety, 37 nominal, five
   disabled, 1,000 simulations, ten refutations, 1,047 replay traces,
   exact witnesses and ten compiled first cuts. Preserve installed
   executable identity and all six ordered groups (usage, unsafe_roots,
   public_routes, occupied, loss, ordinary), busy refusal, absorbing
   authority loss and ordered cleanup. Use only isolated offline fixtures.
5. This selection and lock correction introduces no state machine or
   exact algorithm. No additional model, theorem or unrelated proof run
   follows. A future new state machine requires a reviewed Quint invariant,
   simulation, model check and production replay. A new exact algorithm
   requires its reviewed Lean theorem and proof. Reuse intact matching
   formal evidence under existing freshness
   rules. Keep required gate execution, current consumer correspondence
   and installed production evidence distinct. Record reviewed commits,
   inputs, modes, commands, hashes, reports, terminal exit statuses,
   complete persistent log paths and cleanup for successes and failures.
   Missing evidence, unrelated failure or unavailable independent review
   leaves the affected gate open. The coordinator owns verification and
   the full suite at final integration.

Retain the dispatch design's existing acceptance scope. The supplied
CT logs are observations only. `nctall160.log` reports 16 cases and
`ncworkrun160.log` reports worker recovery. Preserve the failure lines
in `nctaccept160.log` alongside its debug acceptance summary.
`nchook161b.log` records one finish for both named placements, closed
output and file, none for help or refusal, then a harness TypeError.
`nchook161c.log` separately reports no finish on terminal resume.
Keep the interrupted run distinct. These excerpts and PASS markers
cannot establish complete gate exits or replace current compiler,
retention, worker or installed browser evidence.
