# R6 committed work detail and lanes

First design only. Read-only design review must explicitly approve this
contract before implementation. Keep [workList](noko-graphql-work.md),
its proofs and all existing commands, help bytes and discovery IDs intact.
This increment covers two Darwin reads. Mutations and the rest of R6 stay open.

## Launch authority

Add two exact forms under the existing work serve route.

```text
noko work serve --profile show --store ROOT --topic TOPIC --task ID --once
noko work serve --profile lanes --store ROOT --topic TOPIC --once
```

Give each profile its own offline `--profile NAME --help` tail.
Keep the original form list-only. Freeze the absolute path, canonical
`topic:SLUG`, profile and show task at launch. Share workcli path and
positive canonical decimal u64 ID validation. Reject missing, duplicate,
reordered or extra operands, combined grants and write flags with fixed
usage and exit 2 before stdin, bind or open. Never infer a broader grant.

Mount only the chosen query and its reachable types. Bind a unique stable
principal to that mount. No request can supply a path, topic, task,
profile or operation grant. Reuse Oneshot, runtimesession and the list
transport contract unchanged. Keep stdin token framing, exact Host and
bearer checks, ephemeral IPv4 loopback, one URL line, one consumed attempt,
60 second expiry, 61 second alarm, exit codes, token wipe and release order.

## Wire contract

These selections show the complete allowlists. Both roots take required
`offset` and `limit` of type `Int!`. An optional `version` of type String
guards a continuation against change. Require a canonical decimal u64
when supplied and require it for positive offsets. Reject explicit null.
It can only test equality with the current board version.

```graphql
{
  workShow(offset: 0, limit: 2) {
    storeVersion
    row { id kind title status revision position depth }
    placements { parent position primary }
    totalComments truncated comments { id body }
  }
}
{
  workLanes(offset: 0, limit: 6) {
    storeVersion totalRows truncated
    counts { status count }
    rows { id kind title status revision position depth }
  }
}
```

Use non-null outputs and elements. Counts, totals and depth are Int.
Flags are Boolean. Other scalars are String. Match workcli JSON spelling
and decimal u64 values exactly. Return only selected fields.

* Show uses `view.row` for exactly the bound ID in the bound topic.
  Include all topic-filtered placements in view order within the board
  placement cap. Parent IDs are references only. Page only that row's
  comments in creation order. Omit reply, promotion, ancestors, links,
  suppressed counts and all related row content.
* Lanes uses the entire ordered `view.rows` sequence before paging.
  Exclude anchors. Include folders and projects. Keep primary placement
  preorder, depth and sibling order within each status. Never duplicate
  a task for secondary placements. Emit every status in board enum order
  with its full count including zeros. Counts sum to totalRows.
  Exclude comments, placements and relationships.
* For sequence R of length n require offset o >= 0 and limit k in
  1 through 6. Set s = min(o,n) and m = min(k,n-s). Return exactly
  `take m (drop s R)`, total n and truncated iff m < n-s. Past the end
  succeeds empty. Never shorten a page to fit. Keep full text or fail.
  Continue in a fresh process with the returned storeVersion and next
  offset. Restart at zero after a version mismatch.

## Admission and ownership

Keep profile and page decisions in a new pure package `odin/workdetail`.
Import `odin/workgraph` only to reuse grant. Leave `odin/workgraph` and
`odin/workgraph/check.py` unchanged. The package keeps exactly its 3 tests
so the unfiltered `Finished 3 tests` gate of verify:graphql-work holds.
Put every unit test for the new decisions in `odin/workdetail`. Give that
package its own check script and test count, run by verify:graphql-work-detail.
Keep workdetail free of OS, store, CLI, vendor and provider dependencies.
Keep schema, request arena copies and transport adaptation
in focused `odin/cmd/noko` files. Use pinned odin-graphql `execute_json`
for these mounts with work_limits and one root occurrence. Keep
`execute_single_json` and alias refusal for list. Let the engine expand
fragments, check aliases, coerce variables and preflight the full operation.
Authorize by canonical field and typed arguments. Charge expanded fields
and aliases under the pinned selection, expansion and node budgets.
Keep 32 KiB body, 8 KiB document and 64 KiB encoded response caps.
No custom parser or response slicing.

Only a live identified borrow, exact principal, matching query root,
valid launch and page, successful rs_check and first rs_dispatch can
start a read. Recheck at resolution. Invalid frames, identity, arguments,
mixed roots, denied nested fields and preflight failures cause zero opens.
Skipped fields grant nothing. Settle each dispatch once, including failure.
Never retry or release while borrowed.

Expose narrow synchronous read_show and read_lanes in `odin/workcli`.
Share the read_list acquisition path and run_query mapping with CLI reads.
Construct only workplan Show_Req or Lanes_Req with local read capability.
Admit before open. Keep component no-follow, descriptor, ownership,
mode, ACL, link, image size and validation checks in their existing owners.
Take one workboard/store snapshot after dispatch. Its named image check
confirms the read point. Check the version guard there. Never combine a
cached view with a later version. Require facts_of and decide to yield
the exact Query. Use workview.project Detail or Lanes on that same state.
Require Ok and equal view and state versions. Anchor-only lanes succeed.
No subprocess, CLI parsing, apply, writer lock, create, repair or sync.

Borrow the view only during the synchronous callback. Check each allocation
and conversion. Copy allowed values into the request arena before releasing
view, state and store in order. Close every descriptor on every path.
Keep schema and launch storage stable through transport return.
Preserve pinned framing, 401 and validation failures. Missing, unanchored,
foreign, stale, replaced during read, unsafe, corrupt or failed projections
give HTTP 200 with null data and fixed RESOLVER. Fail closed on allocation
or output overflow with no partial data. Never echo arguments, credentials,
paths, identifiers, text or payloads in diagnostics or errors.

## Acceptance after approval

1. Add `verify:graphql-work-detail` to mise.toml and aggregate test.
   Follow verify:graphql-work prerequisites and Raven runner. Keep all
   existing gates and exact counts. Run deps.py and direct import checks
   before and after. Require host to import workcli, workgraph, session
   and pinned GraphQL. Keep workcli, workplan and workview transport-free.
   Keep workgraph and workdetail free of OS, store, CLI, vendor and provider
   dependencies. Only workdetail may import workgraph, and workgraph must not
   import workdetail. Build and run an independent external Odin consumer of the public
   decisions and typed reads. Check private helpers cannot be imported.
2. Run a standalone pinned Lean proof beside workdetail without admits
   or new axioms. For arbitrary sequences prove the page equation,
   bounded length, exact remaining flag and preservation of the confirmed
   version under matching scope and guard. Prove denial emits nothing.
   Compare executable vectors with production at zero, exact end, past
   end, six, seven, maximum Int offset and u64 limits. Require negative
   controls removing version equality and changing the end comparison
   to fail their theorems. Assume parser and snapshot correctness only
   at their interfaces. Test those independently.
3. Check an independent finite Quint model with init and recorded action
   inputs. Require deterministic witnesses for both grants, each denied
   guard, foreign row and topic, stale continuation, empty and final
   pages, unavailable read, repeated dispatch, disconnect, timeout and
   close while borrowed. Replay inputs through public production decisions
   and session transitions. Compare actual phase, grant, attempts, reads,
   version, slice bounds, truncation, settlement and releases at every
   step. Require built mutants swapping profiles, ignoring task or version,
   allowing reread and marking exact end truncated to diverge at named
   steps. Shrink genuine failures and retain minimized regressions in tests.
4. Run checked allocation and failure injection in debug and `-o:speed`.
   Count actual opens, snapshots and callbacks. Exercise real CLI binaries
   in both modes and the shipped binary on private loopback. Create two
   synthetic topics with public CLI writes only during fixture setup and
   between reads. Nest a project under a folder. Give a task two placements,
   comments and related tasks with distinct sentinel text. Make sibling
   order differ from ID order. Compare independently decoded show and lanes
   `--json` before and after each read at the same version. Reassemble
   pages across lane boundaries. Retitle, change status and add a comment.
   Reopen and check IDs, revisions, order, counts and new version. Change
   only the other topic and reject the old continuation. Confirm fresh
   local rows remain identical. Commit after bind before request to catch
   launch caching.
5. Try to redirect show to a sibling via an argument and inject a sibling
   row into the callback. Reject both. Test foreign task at launch, missing ID,
   swapped principals, forbidden arguments and mixed selections hidden in
   fragments. Check valid aliases, subsets and variable pages against
   malformed frames, duplicate headers, coercion errors, conflicting
   aliases, repeated roots, mutations, cost overflow and oversized escaped
   responses. Cover missing and register-only stores, symlinks, unsafe
   modes, truncated images and deterministic replacement during load.
   Assert zero reads before admission and at most one after. Compare
   entries, modes and bytes around every read and refusal. Scan responses
   and logs for forbidden sentinels. Check disconnect, expiry, no reuse
   and child reaping.

Use only pinned mise tools and disposable synthetic data and tokens.
No user data, external services, providers or UI. Resolve
`root=$(python3 -B scripts/odin_paths.py)` before changing HOME. Use
`mktemp -d "$root/run.XXXXXXXX"` for isolated HOME, TMPDIR, TMP and TEMP.
Clean only that run. Separate build outputs, verification binaries and
traces under .raven. Fail on missing prerequisites, skipped cases,
unexpected counts or incomplete logs. Leave dependency gitlinks intact.

The verification node owns these foreground checks after implementation.

```sh
git diff --check HEAD
mise run --jobs 1 verify:graphql-work-detail ::: verify:graphql-work ::: verify:discovery
```

Record each final exit status and complete log path. The coordinator runs
`mise run test` on integrated sources. Keep independent final review open.

## Implementation status

Written and not yet verified. Source is in `odin/workdetail`,
`odin/workcli` (`read_show`, `read_lanes`, `Guard`, `parse_task_id`),
`odin/cmd/noko/work_detail_*_darwin.odin` and
`tests/graphql_work_detail/check.py`. The gate is `verify:graphql-work-detail`.

`odin/workdetail/workdetail.qnt` holds 30 named witnesses (13 pure decision
runs and 17 one-read session runs) and the `safe` invariant. The session
proof and the 30 Quint runs typecheck. `odin/workdetail/replay` applies each
step to the production `grant`, `guard_ok` and `slice_of` and to the session
transitions. The gate runs the altered-trace negative controls and five
compile-time mutants (`profile`, `scope`, `guard`, `reread` and `end`), each
built with `-define:WD_MUTANT` and required to diverge at its named witness
and field. The mutants live in the replay runner and not in a production
package. None of this was run by the step that wrote it.

The P1 #3 test step added regressions that were not compiled or run by that
step. `tests/graphql_work_detail/check.py` now has a strict suite with: a commit
after bind and before the request that must be served with the new version and
equal the post-commit CLI view (a refusal or launch-time snapshot fails); a
topic whose sibling order differs from ID order (a task moved away and back),
reassembled across pages and compared with the CLI order; conflicting root,
field, fragment and lane aliases and a 40-alias cost overflow, which must give
no data member and no RESOLVER code (so no read started), after a positive alias
control; and a store replaced after launch, which must give null data with
RESOLVER. `odin/cmd/noko/work_detail_darwin_test.odin` adds
`commit_after_bind_before_request_is_visible`, `lanes_keep_non_id_sibling_order`,
`conflicting_aliases_and_cost_overflow_refuse_with_zero_reads` (zero calls, zero
reads, no data) and `replacement_during_read_is_a_resolver_error_with_null_data`
(one read, null data, RESOLVER, no second read). All older fixtures and tests are
unchanged. That test injects the replacement as a failed read in Odin. The
process-level check replaces the board between launch and request.

The replacement during the read now has an exact regression. The store has a
verification-only read barrier, `READ_BARRIER` in `odin/workboard/store`. It is
false in every normal build and shipped binary unless
`-define:WORKBOARD_READ_BARRIER=true` is given. When false the barrier type is empty, the `Store` field is empty and
no branch of it exists. With the define set to true, `snapshot` fires a barrier
owned by that one handle once, after the image bytes were read and before the
final identity check that confirms the read point. A writer handle never has one.
`odin/workcli/read_trace_darwin.odin` arms the next `read_query` with it and
counts that read's real directory opens and closes, store opens and closes,
snapshots, callbacks and state and view releases. The same constant guards the
counters in `read_query`.
`odin/cmd/noko/work_detail_barrier_darwin_test.odin` builds a real private
board and runs the production `detail_read` through the mounted server. A real
commit through another handle and a byte-identical file replacement with a new
inode each land inside the read. Both profiles must answer with RESOLVER and null
data, leak neither the newer comment nor the path, count exactly one read and no
second read on a later request. The trace must be exactly one directory open and
close, one store open and close and one snapshot, with zero callbacks, states and
views. A fresh read afterwards succeeds and shows the new version or the same
version, with one callback and every resource released once. A control fires the
barrier without a change and must be fully served with the same release counts.
`verify:graphql-work-detail` runs these three tests with the define in both
modes and requires `Finished 3 tests`. They were not compiled or run by the step
that wrote them.

Open for the next attempt. Item 4 counts of opens, snapshots and callbacks now
come from this trace for the replacement case only. The other refusals still
rely on the one-read counter. The Lean proof covers the page equation, bound,
exact remaining flag, guard and denial and has two negative controls. Do not
claim R6 complete until the coordinator has run the integrated gates and the
independent final review has passed.
