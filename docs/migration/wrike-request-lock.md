# Browser launch lock for the Wrike request extraction

Scope is the first step of [Wrike validation](wrike-plan-dependencies.md).
Compare P `e4fba797161da1f08ec9aae6e3ad403a5c0a5e35` with C
`08ba858ddf90eefa78f4c2ae4c1f3bd8fb9a32df`. Require exact agreement
between reviewed edges, selected source and compiler inputs for every
build on each Darwin target. This design leaves the lock untouched.

## Source derivation

The P to C diff contains the prior design, three production files in
`40c2a1bf1` and two external test files in C. Under `odin/connectors/wrike/`
the only allowed `odinEdges` rows after extraction are as follows for
the three touched paths. All three have `loads = []` and `links = []`.

| Path | Package | Complete ordered imports |
| --- | --- | --- |
| operands/operands.odin | wrike_operands | `["../admin", "../reader/request", "../spec", "../writer", "core:mem", "core:strconv", "core:strings"]` |
| reader/request.odin | wrike_reader | `["../spec", "../wire", "core:encoding/json", "core:mem", "core:strconv", "request"]` |
| reader/request/types.odin | wrike_request | `["../../spec"]` |

Operands drops only `../reader` and imports the child as `req`. The parent
adds only `req "request"`. The new child imports the existing spec.
Aliases do not enter the lock. All three files are unconditional.
Package traversal selects immediate files, so the two explicit imports
reach the child once. Neither external test package is imported.

The Darwin files `webhost/console_darwin.odin`, `webcli/session_darwin.odin`
and `cmd/noko/call_inputs_darwin.odin` each import flowplan.
`flowplan/native_wrike.odin` still imports **both** operands and reader.
Thus reader/{query,request,result,schema}.odin and the GraphQL closure
including internal survive in all three builds. The CLI also reaches
reader through connector_wrike, specialist_tracker_delivery and runhost's
Wrike worker. Connector correlation imports both packages, effect and
operands use operands, and query and read_identity use reader. Localweb,
local auth and both replay selections reach neither changed package in P
and have no changed upstream import. Test mode propagates through imports.
Keep all existing platform and test selections, including imported tests.

| Exact build ID | amd64 P → proposed | arm64 P → proposed | Added / removed / changed per target |
| --- | ---: | ---: | ---: |
| odin/localweb:test | 16 → 16 | 16 → 16 | 0 / 0 / 0 |
| odin/webauth/local:test | 22 → 22 | 22 → 22 | 0 / 0 / 0 |
| odin/webhost:test | 717 → 718 | 717 → 718 | 1 / 0 / 2 |
| odin/webcli:test | 1028 → 1029 | 1028 → 1029 | 1 / 0 / 2 |
| tests/browser_account/replay:test | 19 → 19 | 19 → 19 | 0 / 0 / 0 |
| tests/browser_account/replay | 14 → 14 | 14 → 14 | 0 / 0 / 0 |
| odin/cmd/noko | 3016 → 3017 | 3016 → 3017 | 1 / 0 / 2 |

Insert `odin/connectors/wrike/reader/request/types.odin` between
`request.odin` and `result.odin` in precisely six arrays and once in the
shared map. Change the two existing import lists once each. No path or
row disappears. The union grows from 3310 to 3311. No CLI test ID.

## Contract behind the edges

Keep the exact field order, types and bodies from P through `valid`
as specified in the [first change](wrike-plan-dependencies.md#independently-implementable-first-change).
Reader aliases `req.Filters`, `req.Request`, both contextless
`status_valid` and `importance_valid` of type `proc "contextless" (s: string) -> bool`,
and `valid :: proc(r: Request) -> bool`. Operands exposes
`direct_request :: proc(s: ^spec.Selection) -> (req.Request, bool)`,
`lookup_request :: proc(op: spec.ID, target: spec.Target) -> (req.Request, bool)`
and `Effect_Request.lookup: req.Request`. Preserve the connector alias,
reader HTTP builder and direct document plus variables validation before
publication. Retain all target, filter, paging, sink and independent grant
checks. A populated request on false confers no authority. Strings and
responsibles borrow selection or decoded storage for synchronous use.
Effect data borrows input and caller arena. No new owner, allocation,
escaping scratch, state machine or exact algorithm arises. No new proof
or model obligation follows.

## Evidence and permitted follow-up

The unchanged v1 `tests/browser_account/launch.json` has raw SHA-256
`063c9aaf7b2677c84c629a1d211d7abbef11892fd639f2b8e58607221d785a6c`,
equal to `gate.py`'s `MANIFEST_SHA256`. The driver SHA-256 is
`b13aa8fe414a579d6c3d65daed4dc346b2f02a1bfa312127dce076e479557c60`.
All ten gitlinks match the lock. No touched Wrike file is a separate
`sources` pin. The reviewed commit binds the driver. Execution records
both files separately.

Against the derivation above, `.riela/incoming/graph97t.log` reports P
inventory and both graphs equal. `fpgraph99.json` and `fpgraph99.log` in
that directory match C, the old pin and every delta above. Inventory
still agrees. Both checks first reject at `odin/webhost selected sources
and edges: inventory or identity changed`. Keep these failures. The
diagnostic sweep supplies no terminal exit or compiler verdict.
`ifpch98.log` and `ifpdep98.log` report three package checks and exact
exports at `40c2a1bf1`. Request selects only reader/request and spec
(3 files), operands adds operands, admin, wire and writer (7 total).
Exclude exact parent reader and all vendor in both. `ifprequest98.log`
and `ifpreader98.log` report 5 and 3 passing cases. `ifplan99.log` records
C compile and execution exits 0 with 168 cases. Retain `safeifp99.log`
and all original evidence without inferring missing exits.

After independent review follow `0c03b0f60` and
[the graph review](cli-browser-graph-review.md). A separate atomic
implementation may hand-edit only those arrays and rows and the matching
driver literal after independent hashing of the reviewed raw bytes,
including final newline. Preserve every other byte, source pin including
test_gate.py, task, tool, gitlink and validator. No regeneration, pin
substitution, digest bypass or approval from discovery.

## Coordinator acceptance remains open

1. On complete clean pinned trees retain P agreement and C rejection with
   the original pair. Require the reviewed pair to agree on C's production
   tree and reject P's old edges. Check raw pin refusal on altered bytes.
   Require exact IDs and flags, sorted unique arrays, exact union and
   full per-path `odin_graph(root, entry, target, test)` equality against
   each projected map, including unchanged cells. Run inventory and both
   graph checks. Reject missing or extra child membership, stale imports,
   orphan rows and unrelated changes even at equal counts. Preserve
   shadow, symlink, transitive tagged-test and gitlink controls. Never
   infer absence from sparse files.
2. Independently compare P and candidate real compiler JSON exports for
   all 14 cells with the gate's native test and ordinary recipes on
   matching hosts. Use `build_inputs` and `dependency_report` against
   reviewed expectations. Require exact checkout `source_files` including
   vendor, only the six child additions and both changed file identities
   there. Check literal `load_files`, mandatory browser.html, library bytes,
   prepared Hako and TLS archives, links and SDK stubs before and after.
   Reject missing, duplicate, escaped or unexplained inputs. Permit only
   existing mutant copy remaps. Keep separate CLI exports and selections.
3. Retain [browser launch](browser-launch-gate.md) in full on both targets,
   none and release-added speed, 8 gate and 6 replay controls, 6/7/4/3/4
   native selections, AccountPort audit, exhaustive safety, 37 nominal,
   five disabled, 1000 simulations, ten refutations, 1047 traces, all
   witnesses and ten compiled first cuts. Keep installed identity, both
   restoration values, all six groups, health and numeric document only,
   zero protected dispatch or session creation, busy refusal, authority
   loss and cleanup. Separate formal, current and production judgments.
4. Keep importer, safety, mode, external, Wrike, tracker, flowplan and
   planhost checks including recursive reader staging, exact boundaries,
   mutations, proofs and replays. Leave the vendor bans for
   workflowdescription, flowcore, runstate and runstore open and unchanged.
   Retain all other independent gates and final suite. Bind reviewed
   commits, commands, inputs, hashes, binaries, complete persistent log
   paths, final exits and cleanup including failures. Missing evidence
   leaves acceptance open. No checks ran for this design.
