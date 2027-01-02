# Refuse a named run before creating its ordinal pin

Design against `b6aae8bd3`. This amends the user preflight in
[named JSON](named-run-explicit-json.md), [grant preflight](named-run-grant-preflight.md)
and [run defaults §6.1](noko-run-defaults.md). Both local spellings share
`named_run_main`. No parser, storage format, policy or execution change.

## Invariant and witness

For a freshly registered user head, every input, missing authority, provisional
request, grant or reply refusal leaves the entire private tree identical.
No prompt, stdin read, provider contact, automatic cleanup, number, start
notice, journal, child or reply. A request reaching reservation must already
have passed ordinary pinned preflight and checked release. Only a new durable
selection can supply execution.

The reported njdiag151a delta is `catalog/store/0001`. In
`tests/run_defaults/cli_check.py`, M registers badpass0 and rejects its
malformed object. N registers ask, first omits the grant on the alias, then
supplies one to an unsupported agent sink. In
`odin/cmd/noko/default_run_darwin.odin:209–257` all three can reach
`select_head_plan_inputs` before the deciding refusal. In
`odin/catalog/selection_darwin.odin`, successful load goes straight to
`acquire_pin`. In `pin_darwin.odin` the four decimal digits encode the
head ordinal, independent of version and run number. The first shared open
can create the 0600 file exclusively. Finish releases the slot, plan and fd.
The directory entry remains by design. Removing or replacing it can split
one fence across two inodes. Never do that, even on failure. Never precreate
pins at registration, warm up by selecting, filter the tree or ask for consent.

## One scoped catalog operation

In `selection_darwin.odin` factor the private prefix of `select_internal`
through the tag check and its existing pin/register suffix. Keep every
existing select signature and unconditional pinned semantics. Use these
Darwin types and functions (signatures only).

```odin
@(private)
Head_Load :: struct { plan: fp.Plan, ordinal: i64, revision, instance: Digest }
@(private)
load_head :: proc(o: ^Owner, caller: Caller, expected: Snapshot,
                  revision, instance: Digest, compare: bool,
                  inputs: host.Inputs, a: mem.Allocator) -> (Head_Load, Error)
@(private)
pin_head :: proc(o: ^Owner, expected: Snapshot, load: ^Head_Load) -> (Selection, Error)

Head_Check :: #type proc(ctx: rawptr, plan: ^fp.Plan) -> bool
Head_Result :: enum u8 {Invalid, Inspected, Finished, Finish_Failed}
check_head_inputs :: proc(o: ^Owner, caller: Caller, expected: Snapshot,
                          inputs: host.Inputs, a: mem.Allocator,
                          check: Head_Check, ctx: rawptr) -> (Head_Result, Digest_Pair, Error)
```

* Load requires the live writer-held owner. Keep owner/db, quarantine, Read,
  authority, ID and sequence checks, query, launch_admission, missing,
  stale sequence then inactive in order. Use the identical
  `load_snapshot(o, expected, a, &plan, inputs)`, optional pair comparison
  then tag-2 exclusion. Preserve framing, source hash, definition admission,
  dependency bounds, instance, worker and diagnostic checks. Release the
  loaded snapshot once with its wipe. The compiled ordinary plan owns its
  backing independently. Publish only a complete local load, moving the
  plan and clearing the source. Return zero on error.
* The old selectors call load with their original arguments then pin on the
  same owner. Pin borrows the load and consumes its plan only on successful
  registration. Keep parent identity, shared ordinal lock, slot limit,
  serial exhaustion, mutex and finish semantics. On failure close any
  acquired descriptor once, check the result and release the still-local
  plan. Preserve the primary selection error and fail closed on cleanup
  failure. Never close a descriptor twice or release a registered plan
  outside finish. No public load, unpinned Selection, optional pin flag on
  a selector or alternate implementation of admission.
* The new operation rejects nil check/context. Load as select_head_plan_inputs
  (compare false). Only after success call check once synchronously. False
  ends inspection with plan release, no pin or slot, and returns
  `(.Inspected, pair, .None)`. True goes directly through pin_head and
  exactly one checked finish under the same writer. Only success returns
  `(.Finished, pair, .None)`. Return Finish_Failed with the actual finish
  error for the existing catalog-read diagnostic. Other errors return
  Invalid with the original error. All errors return zero pair. No
  cleanup error can become permission. Inspected alone never allows reserve.
* This is a trusted internal Odin borrow, like the existing inspection of
  selection.plan. The only production callback is the file-private function
  below. No plugin, external callback or general hook under the lock.
  Audit that it only reads, never copies, releases, mutates, retains,
  dispatches or exports the plan, never reenters catalog, opens grant paths,
  waits, emits output or starts a host. The type alone cannot enforce that
  lifetime. Keep catalog dependent on flowplan and planhost, independent
  of cmd, runhost, noderun, driver and provider packages. No new imports
  needed in catalog. The callback has no authority beyond the existing
  local Read boundary.

## CLI decision and ownership

In default_run_darwin.odin make all three declarations file-private.
Use the caller's unchanged context.allocator throughout this synchronous
call, including the reply codec.

```odin
Named_Check :: enum u8 {Invalid, Missing_Grant, Bad_Request, Denied, Check_Grant,
                        Bad_Reply, Pin}
Named_Inspection :: struct {
    home, token: string,
    tail: []string,
    authorized, explicit, reply_ok: bool,
    decision: Named_Check,
}
named_check :: proc(ctx: rawptr, plan: ^fp.Plan) -> bool
```

1. Keep routing, both output forms, option order, duplicates and conflicts,
   bounded delegated tail, configured and typed model, all variable forms,
   dependencies, limits, deadlines and launch tuple. Preserve usage errors
   before IO, variable loading, HOME and trusted roots, bounded default busy
   wait versus explicit root, registry detail, Auto uniqueness before active
   filtering, tombstones, missing hints and deactivation. Keep the package
   branch including its provisional parser and grant check before local_caps,
   open_inputs, ID/revision comparison, instance and reply check. Never
   fall through to another origin, file, submit or standalone parser.
2. On the user branch spell the token from the exact expected head into
   the same caller-owned 256 bytes. A spelling failure leaves token empty,
   withhold its diagnostic until after load. Pass a zero-initialized stack
   context with HOME, token, tail, .Authorize_Launch presence and Named_JSON
   choice to check_head_inputs with the original caller and input_view.
   Keep the existing selection error switch including Invalid_Input → 2
   (variables), Conflict → 1 (stored value), other errors via catalog_exit.
   No shortcut based on registry metadata, apparent node kinds or argv.
3. In named_check require fp.summary and a spelled token, else leave Invalid.
   Compute reply_ok with named_reply_preflight(plan, context.allocator) for explicit
   mode, true for default. Preserve every Finish check, provenance, strict
   seed encoding and wipe. Record Missing_Grant if summary.agents > 0 and
   authorization absent. Otherwise use the same pure
   `named_request(home, "1", token, tail)`. Record Bad_Request on failure.
   A supplied single grant always gives Check_Grant, even with zero agents
   or a bad sink. Without one, catalog_grant_preflight is unconditionally
   true by its current definition. Record Bad_Reply on rejected projection,
   otherwise Pin. Return true **only** for Pin. No provisional request,
   plan view, summary string or seed escapes. Keep the no-grant host predicate
   on the parsed request as a guard against future drift, failing as denied
   if it ever returns false.
4. After the operation's internal finish where applicable, explicitly
   close_checked the owner before acting
   on the verdict. Centralize checked close on refusal exits too, including
   lookup, allocation, selection and package failures. Preserve earlier
   specific errors, never report two outcomes. Summary, spelling, finish
   or checked close failure prevents progress with the existing catalog
   read failure. Only Retained still owns SQLite and fences. Retry cleanup
   only for that state, keep roots alive until consumed, never retry a
   consumed fd. Use catalog_close_root_checked on release. Do not rely on
   deferred assignment to change an exit. Retain detail, input storage,
   root descriptors, arena and observed package data for their existing
   lifetimes. Document the synchronous stack borrow with a lifetime comment.
5. Require matching result and decision. Inspected with Missing_Grant gives
   the existing launch guidance (1), Bad_Request gives invalid arguments
   (2), Denied gives denied (1), Bad_Reply gives result unavailable (1).
   Invalid or inconsistent results fail closed. Only Finished with Pin can
   continue directly. For Inspected with Check_Grant reconstruct the same
   preview from unchanged caller storage outside the lock, require parse
   and has_grant, and run catalog_grant_preflight. Preserve invalid arguments
   then denied before reporting result unavailable. No path normalization,
   probe launch or new permission. In particular exe_reviewed_ok opens a
   caller path. Do not move that IO under the user writer.
6. Only a successful supplied grant with reply_ok needs a second user open.
   This narrowly revises the earlier single-load grant design. Reopen with
   visible_catalog_open on the held access, same wait rules, require the
   same authority, database identity and reservation identity saved by value
   before close, and current default root binding. Reject absence or change.
   Call existing **select_plan_inputs** with the original head, both
   inspected digests and same inputs. Its compare=true checks precede pin.
   Never follow latest. Require successful selection, checked finish once
   and checked owner close before the pause. A competing change can now
   cause an earlier busy or stale refusal. This extra load only for a
   supplied grant avoids retaining a plan across unlock, doing caller IO
   under the writer or creating a pin for a refused grant. No extra open,
   compile or selection on ordinary successful runs without a grant.

The two successful paths thus each exercise one real finite pin and slot
before reservation. On stable input the same head and bindings produce the
same summary, token and decision. An unsupported projection cannot mask
missing or invalid authority. Bad bindings still win over either. Pin errors
are observable on otherwise eligible requests before reserve. A policy
refusal does not probe an ordinal to manufacture a higher-priority pin error.

## Filesystem and execution boundaries

Keep acquire_pin intact. No path existence shortcut or trial lock. Validate
the private parent and ordinal, open relative with NOFOLLOW and CLOEXEC,
create only exclusively, validate matching single-link owned regular 0600
leaf and descriptor before and after nonblocking shared flock. A symlink
(including dangling), identity swap, wrong mode/type, contention, open,
create, validation, registration, finish or close failure cannot advance to
reserve. Never follow a link or repair it. Respect the existing cooperative
writer protocol and repeat validation at real selection. No claim of
protection against arbitrary replacement after the last descriptor check.

For M and N the initialized catalog already has its two writer locks and
clean database. The only new refusal work is bounded memory inspection.
Keep the **whole** tree assertion on every refusal fixture, including
existing fences. Distinguish two storage limitations explicitly.

* Ordinary visible_catalog_open can create missing writer locks and SQLite
  can recover a hot journal. These are not properties of the inspection.
  Exercise missing lock, partial initialization and dirty journal separately.
  Do not certify unchanged-tree behavior on those inputs from M and N.
  If refusal can create or repair there, keep that case open for a reviewed
  existing-only open preserving busy, layout and recovery contracts.
  Switching blindly to open_reader changes fencing and recovery.
* Once all policy checks pass, successful exclusive creation is permanent.
  A later flock, register, finish, close, reservation or crash failure may
  leave that leaf. Report the actual delta and preserve the failure. Strict
  rollback after such a fault is impossible with the existing pin protocol.
  No policy refusal may reach creation. Never exempt a leaf in tree(), hide
  a failing test or count a storage fault as a passing unchanged-tree case.

Retain CATALOG_RUN_NAMED_PREFLIGHT, reserve once, notices, real path and
number, fresh parse and inputs. Leave named_combined_start, storage separation,
catalog then package guards then runstore, current active head, Read plus
Source, select_durable with real shared pin, package absence and collision,
same_visible_workflow, root binding and immediate revalidation through
create unchanged. Preserve release before dispatch, execute_run grant
recheck, runtime admission, model/access and launcher checks, committed
replay and result confirmation. Neither pair nor verdict supplies runtime
bytes or authority. A late change can still spend a number and leave
not_recorded. Keep crash, resume and delivery semantics. Refusals leave
completed false so the single outer run_retention_exit cannot sweep.

## Evidence required from implementation

* Reproduce njdiag151a on the old binary and repeat M and N separately and
  in A–P on the candidate. Use fresh private offline Boxes, no preparatory
  selection. For each spelling and first refusal assert ordinal absence
  before and after, exact exit, stderr and empty stdout, unchanged
  tree(box.base), listing, runs root presence and metadata, zero starts
  and no interaction. Repeat on later ordinals and existing pins (also
  compare inode). Keep malformed, duplicate, depth, trailing, scalar,
  parameter, chain, missing grant and granted agent sink rows. Cross bad
  input and conflict with missing grant and bad sink. Cover partial,
  relative, absent and symlink executable grants, supplied grant on
  zero-agent plans and dependencies. Restore valid inputs without cleanup,
  check first number 1, normal pin, one journal, exact reply, model,
  launch count and reopen. Keep package controls. P's fixture name collision
  needs independent fixture work and a passing rerun. No product special case.
* Extend inputs_register_reopen_and_read and activation/pin coverage. Check
  callback count zero before admission, once afterward, no slot on false,
  full slots, allocation failure at each acquisition, corrupt snapshots,
  tag 2, wrong authority, quarantine and inactive head. Test checked cleanup
  and retained owner, no leaked fd, slot or lock. Use isolated existing
  bad leaves, dangling links, hardlinks, sentinel targets, exclusive holder,
  failed create and controlled name swaps. Verify no reserve or start.
  Use separate synchronized driver evidence for change between grant opens,
  replacement, deletion, activation and collision, and existing late grant
  removal after the pause (unrecorded 1, then 2), stale and crash rows.
  Keep all shipped-binary runs separate from probes.
* Preserve tests/run_defaults/check.py source_rules on default_run_darwin
  (no constructed private paths), unit counts 7/8/10, five named mutants
  and summary placement mutants. Preserve tests/direct_run/check.py route
  counts and product guards. Keep existing files/import boundaries and
  private helper probes. tests/catalog_admission/test_count.py counts every
  declared test including the required inputs test. The catalog-durable
  exact lists in mise.toml select durable and specific cmd tests, so require
  separate evidence for selection and named reply tests. Compare dependency
  reports with the file and import inventory in tests/browser_account/launch.json.
  The proposed signatures preserve both files' import lists. Never edit
  a gate to fit implementation.
* Inspection stutters on catalog/model.qnt rows, pins, selected and receipts.
  True uses existing pin/finish. The grant gap is ordinary close, competing
  writes and checked fresh select. No new persistent state, transition,
  issue decision or arithmetic. Keep Catalog, CatalogAdmission, Activation,
  lifecycle, durable selection and RunNumber proofs, models, bounds, negative
  controls, replay and mutants. They do not prove absence of openat effects.
  No new Quint or Lean work unless introducing a new lifecycle or exact
  algorithm, which needs separate design and model or theorem first.
* Coordinator retains test:catalog, verify:catalog-admission,
  verify:catalog-durable, activation and lifecycle gates, verify:run-defaults,
  verify:direct-run, all gates in named-run-explicit-json §4, package and
  importer checks, vet, fatal bad memory, address and thread sanitizers,
  safety, check modes, independent review and final integration and release
  gates. Record checked commit, mode, final exit and complete log path for
  each. No builds, tests or formal execution here. All acceptance remains open.
