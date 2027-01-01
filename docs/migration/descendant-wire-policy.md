# D55 · Bounded descendant results on the public mount

Design for independent review. D55 and Q1 remain open. No dependency
adoption, execution verdict or change of authority follows from this document.

## Subject and dependencies

Freeze Noko P at `a2e7add7cf39d3640551bda44af5898693a3db72`, tree
`8ae15258b488aa332d499b6ac72a29cad8c01c7d`. Use the entire tracked tree,
including sparse paths and all ten gitlinks. P pins vendor/odin-graphql at
`fe4816fa63e14c8694a26276130b96fc21085118`. The supplied proposed
graphql sources represent E = `eb599c4b4390a2d21c8733b967e217ebfc6f5721`
on B = `b479c6cd0b411a964063f274badb62cc3084c4ad`. B is not P's pin.
E is under separate implementation review. The incoming files are review
inputs only.

* The pure and typed vectors below can land independently on P, each with
  its own additive test inventory change. Neither requires a new engine,
  server, CLI fixture, or the other vector.
* Require independent provider implementation approval, integration on
  the provider's authorized line and independent checks of the exact
  integrated revision before adoption. Compare the full old-pin → B and
  B → E → integrated trees, including changes outside graphql, proof,
  model, generated oracle, replay and verification differences. The two
  supplied graphql snapshots alone cannot establish provenance or coverage.
  Require ordinary API compatibility and all existing provider obligations
  plus the new boundary, allocation and transport cases. A changed integration
  ID needs fresh review and new pin calculations even with equal source.
  The supplied proposed graphql/tests sources contain no direct calls
  to the new mount or executor. Require the independent test revision
  and results separately from the implementation snapshot.
* Only then bind the approved gitlink and browser evidence together.
  The consumer depends on that binding. The held comparison can be reviewed
  separately, but needs the working consumer for wire acceptance. Review the
  actual combined tree and rerun affected gates there. No green subset
  substitutes for a blocked dependency.

The earlier depth investigation used another Noko tree and older binaries.
Its reduced fixture showed success through four edges and a depth error at
five. The full fixture stopped at the 64-edge tree assertion without an
error body. Keep both observations as diagnostics. At P one depth limits
admission and raw output. Increasing a domain limit would propagate through
the componentwise maxima to unrelated input and output. Preserve
[native public dispatch](noko-graphql-public-dispatch.md) and the
[session contract](noko-legacy-graphql-public-sessions.md).

## Consumer invariant and exact interface

Only the inclusive raw depth comparison for the current successfully
resolved Query field may change. Require the registered public runs field
`sessionProgress` and its own coerced `includeChildren` Boolean true.
No additional grant, callback, dispatch, traversal, allocation or pass
over a document is needed to choose the ceiling.

E defines these types in coerce.odin and procedures in mount.odin and
execute.odin (signatures in package graphql).

```odin
Root_Result_Depth :: struct {
    field: string,
    argument: string,
    depth: int,
}
Result_Depth_Server :: struct {
    server: Server,
    rules: []Root_Result_Depth,
}
mount_with_result_depths :: proc(schema: Schema, authorize: Authorize_Proc, host: rawptr, limits: Limits, rules: []Root_Result_Depth) -> (Result_Depth_Server, Config_Error)
execute_json_with_result_depths :: proc(server: ^Result_Depth_Server, principal: rawptr, body: []byte, limits: Limits, allocator := context.allocator) -> (Response, Exec_Error)
execute_single_json_with_result_depths :: proc(server: ^Result_Depth_Server, principal: rawptr, body: []byte, limits: Limits, allocator := context.allocator) -> (Response, Exec_Error)
```

Use the general executor. Keep single-root hosts and their existing
entry points unchanged. Keep gql.Root, Schema, Limits, transport and
the public webdispatch register, mount and execute signatures unchanged.

1. In odin/webdispatch/registry.odin append
   `result_depth: Maybe(gql.Root_Result_Depth)` to webdispatch.Root.
   Absence is ordinary. In the existing whole-domain check reject present
   metadata on mutations or whose field differs from its enclosing
   query's canonical name (append Register_Error.Invalid_Result_Depth).
   Never let a contribution target a sibling or another domain. Preserve
   all existing collision, callback, type, capacity and freeze checks.
   No register failure may leave roots, rules, counts or limits changed.
2. Add `rules: [ROOTS_MAX]gql.Root_Result_Depth` and `rule_count: int`
   to Dispatcher and change its server field to gql.Result_Depth_Server.
   Copy a present rule by value in the accepted query copy loop, alongside
   the existing root and Entry, retaining the dispatch_resolve substitution.
   At most one per distinct query gives rule_count ≤ query count ≤ 48.
   Keep 16 domains, 96 types and 48 roots per kind. No second registry
   or domain-specific imports in webdispatch.
3. In odin/cmd/noko/web_sessions_darwin.odin set this option only on the
   canonical progress query in web_sessions_init, using its root name,
   `argument = "includeChildren"` and `depth = 2 * ps.ROLLUP_MAX_DEPTH + 3`.
   Assert the constant fits 1 through gql.MAX_DEPTH_LIMIT (256).
   Preserve the explicit `root.result = gql.ty_nn("JSON")` assignment for
   **all four** roots, .Read, web_sessions_granted, String! sessionId
   and Boolean! with explicit false default. No new argument. Keep the
   schema and rule together through web_sessions_domain. As today,
   web_public_open opens only for public, and web_public_open_with registers
   this domain only on a valid nonempty .Runs launch root. Probe alone,
   instance, owner, catalog, history and console add no rules.
4. After the existing root-field floor and schema assembly call
   `gql.mount_with_result_depths(schema, dispatch_authorize, rawptr(d), d.limits, d.rules[:d.rule_count])`
   once, even with zero rules. Publish the returned wrapper and freeze only
   on .None. Propagate ordinary schema, limits, default and OOM failures
   first. E then rejects out-of-range depths (.Invalid_Limits), duplicate
   fields (.Duplicate), missing Query or argument (.Bad_Name), and types
   other than built-in JSON and Boolean with optional outer non-null
   (.Bad_Type_Ref). No fallback mount. Failed public open closes the
   unpublished context. A second successful mount attempt is refused.
5. In odin/webdispatch/dispatch.odin replace both engine calls with
   `gql.execute_json_with_result_depths(&d.server, rawptr(request), body, d.limits, allocator)`.
   Passing the inner Server to the old executor loses the rule. Keep
   active-principal exclusion and cleanup, first domain failure replacement,
   single query execution, and only the existing one included mutation
   with .Data sizing proceeding to a matching write. Keep sizing disposal,
   canonical argument binding, write counts and indeterminate reply handling.

E's exec_root starts each field at execution limits.depth. After resolver
success and the existing error, OOM and provisional key/path checks, Query
matches rule.field to node.field and uses value_get(node.rargs, rule.argument).
Only a present .Bool with b true and a valid rule gives
`max(execution depth, rule.depth)`. Variable defaults can produce true.
Omission with the location default and explicit false stay ordinary.
Explicit null at this required location fails coercion. No matching on
alias, text, operation name, another field's argument or returned shape.
Pass the ceiling by value to both inspect_raw branches. Keep depth before
unit result charge before width, all siblings' shared counters, ordinary
completion against the declared result, projection, escaping, reservations,
final brace and first terminal failure. No shared limit mutation, extra
inspection on resolver failure, retry, alternate encoder or rewriting.

## Authority and lifetime

Keep web_graphql_handle routing, authenticated loopback POST /graphql,
Host, origin, bearer, complete framing, publication and service binding.
Keep profile, store root/scope, service roots, catalog and console checks.
Authorize all planned fields across operations, including skipped ones,
before effects. Route by kind and canonical name with the same live
principal, per-field authority and current grant. Recheck liveness at
dispatch and enter. Validate nonzero canonical ID and typed Boolean before
enter. Issue and consume one bound slot per included merged read key,
including the preliminary read and entire tree in that same slot.
A later read failure cannot refund it. Preserve missing versus generic
failure, inline family refusal, fallback readers, health and list behavior.

Keep Web_Public at its allocated address from first registration through
last synchronous use. The wrapper borrows dispatcher arrays, schema,
argument/default backing, strings, callbacks and rawptr(d). The launch
owns the root string, read contexts and stable Web_Sessions backing.
Use literals for rule names. Never retain a temporary array, request
argument, or copy/move the mounted owner. Close dependent contexts before
zeroing and freeing Web_Public with its original allocator after last use.
No separate rule destructor. A reopen constructs fresh storage.

Keep session_public_read ancestry confirmation separate from
session_public_tree at ps.ROLLUP_DEFAULT_LIMIT. Confirm every local paired
candidate, binding, source, receipt, journal and lineage, rescan membership
and recheck root identity. Preserve boot/start_ms/numeric-ID preorder,
repeat suppression before charging, and parent-local cuts. Move confirmed
owners once into aligned sessions, clearing sources. Use the tree's root
for the true projection. Preserve all 18 ordered compatibility fields,
monitored activity ID and revision checks, children and global truncated,
and each wrapper's digest, children and truncatedChildren. Copy into
request arena before public_tree_release and public_session_release on
their respective locals on every exit. Check every allocation before use,
unwind partial ownership and publish only complete results. Borrow body,
principal and coerced arguments synchronously. Keep failure and final
reply ownership distinct from scratch. Destroy discarded replies once
with the originating allocator. Transfer the successful body to webhost
for staging, wiping and deletion, including GraphQL error bodies.

## Independent budget calculation

For probe plus runs only, retain body 32768 bytes (also bounded by the
5 MiB host maximum), document 8192 bytes, tokens 1024, **depth 12**,
container entries 128, input nodes 512, selections 128, aliases 32,
root fields 16 after the floor, fragment expansions 32, raw nodes 2048,
projected nodes 4096 and response 65536 bytes. Keep existing maxima with
other grants. No additional grant is assumed. The request cap does not
cap the reply.

* Raw root is 1, children list 2. At edge d ≥ 1 wrapper, digest/list
  and digest members reach 2d+1, 2d+2 and 2d+3. Empty containers and
  nulls count. Keys and the data envelope add no raw depth. Four, five
  and 64 edges need 11, 13 and 131. Edge 65 is omitted. For a derived
  child NOKODRV1 and lineage_header exclude monitored execution
  (runhost/types.odin and derived_binding.odin). Engine is null and
  gateVisitCounts is empty. A populated descendant engine would need
  another level and requires renewed review. A monitored root reaches
  only 3 through its engine.
* Each unmonitored digest costs one object and 18 values. Add the
  list and flag at root, and a wrapper, digest, list and flag per child.
  Both raw and opaque projected counts are 21 + 64 × 22 = **1429**.
  A root engine adds five. Maximum width on this chain is 20. Two distinct
  full aliases cost 2858 raw, so the second must fail under 2048.
* Bound actual compact UTF-8 for the held single-field successful chain
  independently of reduced logs. All keys are ASCII of length ≤24.
  Per digest allow two braces and 18 × 28 bytes for names, quotes,
  colons and commas. For values allow 5 each for quoted three-digit ID
  and parent or null, 22 for quoted u64 revision, 11 each for quoted
  succeeded and completed, 8 for quoted parent workflow name, 20 for
  execution count, 10 for u32 budget or null, 2 for {}, and nine nulls
  at 4 each (engine, age, previous status, failure, current step, stage,
  backend and two timestamps). These strings require no escaping.
  Values total ≤130, hence ≤636 bytes per digest. Allow 64 extra bytes
  per node, covering even `{"digest":D,"children":[],"truncatedChildren":false}`
  minus D, with one child inserted between brackets and no sibling
  comma. Root extensions cost less. Allow 32 for the outer
  `{"data":{"sessionProgress":D}}` minus D. Thus **65 × 700 + 32 =
  45532 < 65536** including closing braces. Both cut flags changing
  false to true save two bytes. Require actual framed lengths and full
  decoded success checks. This bound covers neither arbitrary strings nor
  wide or combined results. Keep independent resource failures visible.

## Independent lower-layer gates

Use literal, individually selectable @(test) procedures, one per row.
No dependency on the held Python program, provider adoption or formal
execution to run either named native case.

| Qualified selection | Source and oracle |
| --- | --- |
| `runhost.session_public_tree_limits_two_and_three` | New odin/runhost/session_views_darwin_test.odin with #+test and #+build darwin. One real confirmed private store, two separate reader calls. |
| `publicsessions.rollup_limit_1000_and_1001` | Append to odin/publicsessions/publicsessions_test.odin. Pure mutable input and caller storage only. |

For the typed case use fixture_store and the production run/derive paths.
Follow session_snapshot_darwin_test.odin's pub_run pattern locally
(file-private helpers stay private). Use a successful single literal
entry at 7, no grant, fixed boot and valid increasing injected times.
Rerun the entry itself via rerun_derive with explicit Derive_Request
parent/child 7/10 then 10/11, empty initial input with no predecessor
carry. Avoid the fixture helper hardwired to SELECT_PARENT. Require
successful terminal reports, child publication and confirmed reopened
IDs, parents 0/7/10 and direct root 7 before comparison. Release all
writer handles and direct reads. No synthetic Public_Tree, HTTP, live
agent or mutation of records. On setup failure fail the case.

Call `session_public_tree(root: string, id: u64, limit: int, a: mem.Allocator) -> Public_Tree`
at id 7. Require .Confirmed and equal exact entry/session lengths.
At 2 require (id,above,depth) [(7,-1,0),(10,0,1)], only 10 marked
truncated_children and global true. At 3 append (11,1,2), all flags
false. Check every session's .Confirmed, ID, parent, revision and owned
workflow/execution content against the fixture while alive. The tree
scan does not populate direct ancestry's root field. Release each tree
by pointer even on assertion failure. Recheck unchanged storage.

Call `rollup(nodes: []Child, root: u64, limit: int, out: []Entry) -> (Rollup, bool)`
with root 1, limit 1000, fresh reverse-ordered distinct children 2..1000
then 2..1001 all parent 1, tied boot and start_ms, and 1000 Entry slots.
Input sorts in place. Require ok, count 1000, root (1,-1,0) then IDs
2..1000 each above 0 depth 1, no child cuts. Only the second run omits
1001 and marks root and global truncation. Repeat the exact-fit vector
with a duplicate last ID after capacity and an earlier duplicate.
Require identical uncut output. Preserve zero, insufficient storage,
cycle, ordering and depth controls. No package imports from hosts.
Neither test earns wire, directory capacity or writer-depth credit.

For each selection the coordinator can use the package's independent
test binary with `-tests:<qualified selection>` and no competing filter,
one test thread, fatal bad memory, state logging and exact singleton
completion by name and exit. Build once per compatible package/mode.
Use private scratch with an empty .raven for runhost fixtures and its
normal prepared native dependencies. Pure needs sessiondirectory only
besides core. Keep runhost free of cmd and GraphQL, webdispatch free of
runhost and services. Use the existing mode selector, -o:none ordinarily
and additional speed only at release. Preserve tests/runhost_native.py
ordinary discovery (+1), specialized exclusions, flush rules, test:runhost
and verify:parallel-checks. No new task or scheduler switch.

Specifically use tests/native_tests.py's existing command interface
from each private fixture cwd with absolute paths. Each binary is a
separate -build-mode:test build with ODIN_TEST_LOG_STATE_CHANGES=true,
ODIN_TEST_FAIL_ON_BAD_MEMORY=true and ODIN_TEST_THREADS=1.

```sh
python -B "$repo/tests/native_tests.py" "$runhost_binary" 1 runhost.session_public_tree_limits_two_and_three
python -B "$repo/tests/native_tests.py" "$pure_binary" 1 publicsessions.rollup_limit_1000_and_1001
```

## Mounted and process gates

Append `webdispatch_result_depth_is_field_local` in
odin/webdispatch/dispatch_test.odin and
`web_sessions_descendant_wire_policy` in
odin/cmd/noko/web_sessions_darwin_test.odin. Keep tests in their own
package and use the real frozen dispatcher and public open/answer/close.
Use injected owned reads for counts and a separate generic domain
returning identical deliberately deep values even for false arguments,
so shallow ordinary projections cannot mask an overbroad rule.

* Check no rules without runs, exactly the declared rule with runs,
  mixed grants, two independent mounts and close/reopen. Reject wrong
  enclosing field, mutation metadata, absent/wrong argument, wrong
  declared result, list, duplicate, capacity and invalid bounds. Check
  registration rollback, failed mount with no publication and freeze.
* At ordinary depth 12 exercise 12/13 raw results and 4/5-edge trees
  with rule absent and present. At true require 131 success and 132
  refusal. Exercise true and false literals, supplied variables, variable
  defaults, omitted argument, explicit null, wrong kind, missing/duplicate
  arguments, invalid IDs and unknown limit. Check the same argument
  name on another root, alias away and alias another root to sessionProgress,
  same-name mutation, mixed true/false and ordinary siblings in both
  orders, fragments, equivalent merges, conflicts, skipped and unselected
  fields, repeated requests. Assert exact call order and slot counts.
* Keep all input boundaries including 12/13 envelope, unused variables,
  literals, defaults and expanded selections with suitable typed fixtures.
  Admission failure gives zero resolver calls. Missing runs, denied late
  or skipped grant, changed services/profile/store, stale publication
  and revoked permission before enter must give zero unauthorized reads.
  Cross runs A with request roots A, B and absent, and true with only
  instance or catalog grants. Only A/A may spend the runs slot. In the
  generic fixture pair a matching field authority with a swapped name
  and a granted resource with a revoked one. A matching alias cannot
  repair either mismatch. Give the registered root a second Boolean,
  true with the registered argument false, and require depth-13 refusal.
  Check one session and one tree at 1000 in one slot for true, no tree
  for false/default, no partial data on bad candidates or report mismatch.
* Independently reach exact and one over for list/object width, cumulative
  raw and projected nodes and escaped response bytes including prior
  errors and final brace. Isolate projection with sufficient raw budget
  in the test domain only. Require first limit, .Failed, null data and
  pathless RESOURCE_LIMIT after dispatch, no later calls. Preserve ordinary
  resolver errors and write sizing/effect precedence. Deny each allocation
  and resize through success, verify cleanup and recovery, including
  response-copy failure. Keep provider stack and hard 256/257 checks.

Coordinate **additions only** to literal TESTS inventories with their
corresponding source increments in separately reviewed gate custody.
tests/graphql_public_sessions/check.py selects all publicsessions 6→7,
runhost session_public_ 3→4, unchanged workview public_ 5, main
web_sessions_ 4→5. tests/graphql_dispatch/check.py selects all
webdispatch 5→6, unchanged localweb 1, webcli 1 and main web_public_ 5.
Preserve every old name, exact source-set comparisons, prefixes, counts,
fatal-memory flags, native and process execution. No validator logic
edits, dynamic expected lists or hidden tests. Retain dispatch's artifact
build site and verify:noko-build-reuse. Keep the session gate's paired
noko and RUNHOST_DRIVER builds, dependencies and caller in mise.toml.
If inventory edits lack independent authorization, keep that gate open.

P's tests/graphql_public_sessions/cli.py is 282 lines, SHA-256
`795126913ff7e33d655fbaf6d5dd57ad52b9f53f042c70e46c9c5ac1c22b0178`.
The held incoming/cli.py is 1056 lines, SHA-256
`8bc9971bf94d57d662355260099265b36fa45dec7ff338cb8542482e9f1fc2fa`.
Require independent P-to-held source comparison and approval, including
compatibility with tests/graphql_dispatch/cli.py and the old expectations.
Use the reviewed program at the tracked path only after release of the
hold. Keep WORK BINARY [BINARY ...], every mode and all cases. Preserve
private HOME, synthetic writers, fresh authenticated IPv4 loopback,
unchanged store inventories, clean shutdown and reap, no credential logs.
Record actual body lengths at framing in a separately reviewed observation
if needed. Never infer them from re-encoded decoded values.

Retain receipts, both CLI prefixes and exact unsupported switch and
unmonitored refusals, monitored reads, list filters, corruption, ancestry
gaps/cycles, restart, isolation, sibling order, inline refusal and recovery.
Require HTTP 200 with exact framing and complete data-only success at
64 edges, direct 164 snapshot/progress and ordered 100..164 without cuts.
Add 165, require identical prefix except global true and only 164 cut
with empty children. Refuse direct 165 snapshot, default and true progress.
Restart with fresh bearer, repeat, remove 165 and recover original bytes
of the store and original view. Then require 256 independent pairs with
singleton tree, valid direct reads at 257 but failed scan, removal and
recovery. Keep 4096 directory entries, 256 rows, list 64, ancestry 64,
rollup 64 and visits 1000 distinct. Never shorten the chain or skip
later cases after a failure to claim success.

## Exact reconciliation and acceptance

Follow [joint graph reconciliation](docs-formal-graph-composition.md).
Before running candidate code independently compare complete clean Git
trees, index and physical inputs with P and the reviewed design addition.
Record each actual parent and accepted patch by mode, path, old/new blob,
length and SHA-256. Require exact P preimages, including absence of the
new typed test. Compose separately approved changes by literal hunks,
including both inventory additions if based on the same old list.
Reverse each delta to recover the exact prior tree including pins.
A moved base, unreviewed overlap, missing input, ambiguous context, link,
mode change or unexplained difference stops integration. No donor-tree
replacement, automatic generation, reserialization, learned baseline or
waiver.

For **E only**, the conditional pin delta is the 160000 GraphQL gitlink
and two 100644 files under tests/browser_account. Replace only the unique
old 40 hex digits at launch.json line 18 with E, then only the unique
MANIFEST_SHA256 literal at gate.py line 23 with the raw manifest hash.
Independent reviewers must reproduce the following byte predictions
including final LF and invert both substitutions.

| File | Bytes | P SHA-256 | Conditional E SHA-256 |
| --- | ---: | --- | --- |
| launch.json | 1268125 | `362217d591cd4e373f8b457a2819c143e56a0280db6640349966507181b11680` | `fba6a2fc98dab8de37bc02fde3f8dc7a70d29c82f987b41b1dfa52941917de70` |
| gate.py | 57909 | `6f7bc832c5f8249bcf15ece0b589f2265d8a6c5f81909ac8d4e2e4c228f3da12` | `0e4af90ba6b9aa67a96a58938b62f8a0a1aa5ebae56aea6ef7cd5bc6f4dca81e` |

Preserve every other gitlink including Raven
`9fb5bc05a5e8e5299daec843e15e59b1f72c0258`, .gitmodules, source pins,
miseBaseline `debe8288b858f9379b5c88bd49fe7f4f1ce35653afd0115e7ff2f4dc9b4acd41`,
task multiplicity, dispatch inventories, formal closures and native
selections. Require exact gitlink equality before and after. Reject stale
driver, manifest-only or gitlink-only updates, extra pin and graph drift.
The production edits keep existing imports. E changes graphql/coerce,
execute and mount in place. Expect unchanged buildGraphs and odinEdges.
Independently compare all seven builds on both Darwin amd64 and arm64,
including webhost:test, webcli:test and cmd/noko which select those
provider files. Check test-tag selection through imported packages,
imports, loads and links and actual compiler closures. Keep browser
controls, installed checks and independent acceptance. Unexpected drift
needs its own reviewed reconciliation.

Check verify:migration-ledger separately. audit_ledger.py's
subsystem:RielaGraphQL cites registry 198–229, dispatch 168–192 and
dispatch_test 122–137 and 162–180 on P. Append tests and preserve existing
witnesses. Registry additions may shift or change the cited handler.
Compare whole input maps, spans, ordered records, relations, findings and
all baseline groups against the exact prior tree. A stale span needs
separate evidence review. Never assume an inputs-only update or change
audit logic, ledger status or report here.

Coordinator retains verify:graphql-public-sessions and
verify:graphql-public-dispatch in full, dependency checks, Lean and
negative controls, Quint invariants and witnesses, seeded production
replay, filter and truncation mutants and dispatch mutant. Keep web host,
public config/catalog/console, directory, snapshot, views, activity,
session commands, rerun, package, safety, check-mode and browser-launch
gates. Inventory and test all provider importers including flowapi,
graphdoc, service and definition APIs, catalog, console, configuration,
manager, answer, Wrike, webhost and CLI consumers. Keep shared dependency
preparation, final aggregate and release suites. Record exact checked
commit, pins, tools, mode, selected names, per-binary outcomes, final
exit and complete log path per foreground gate. Missing, partial,
timed-out or unreviewed evidence stays open.

This change selects an existing comparison operand using immutable
metadata. The vectors observe existing transitions and arithmetic.
No new state machine or exact algorithm is proposed. Only if those
boundaries change require a reviewed Quint invariant with simulation,
model checking and production replay for a new machine, or a reviewed
Lean theorem with controls for a new exact algorithm before coding.
No checks were run for this design.
