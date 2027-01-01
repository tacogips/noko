# Wrike validation at the plan boundary

Design against `e4fba797161da1f08ec9aae6e3ad403a5c0a5e35`. **Proceed with the request extraction only. Keep the package repair open.** The standalone compiler has to decide the same language of stored reads even when there is no host. This checkout supplies the exact decision only through a forbidden dependency.

## Evidence and invariant

`.riela/incoming/tpkg97.log` ends the actual task at `forbidden vendor` for `odin/workflowdescription --require odin/flowplan --forbid vendor --forbid-tests-under odin`. The subsequent echo carries no verdict. The log supplies no numeric task exit. `.riela/incoming/fpdiag97.log` identifies both GraphQL packages, including `graphql/internal`. The production edges are

```
workflowdescription/describe -> flowplan/native_wrike -> reader
                                                     -> operands -> reader
runstate, runstore -> flowcore/call_input -> flowgraph/read_view -> flowplan
reader/{query,result,schema} -> vendor/odin-graphql/graphql
```

Paths below use `odin/connectors/wrike` as the connector root. Odin includes the whole imported package. Moving a procedure between files in reader or removing just the direct import leaves reachability. The later three package failures are predicted by the graph. The task stopped at the first. Preserve every requirement and exclusion in `mise.toml`, including the independent flowplan bans in command, data, state and other step gates.

For identical source, bindings, mode and available resources, keep the first diagnostic, phase, locations including related sites, and success set. No failed schema may publish a plan, report, registration or executable work. On success preserve source bytes, spans, digest, typed projection, grants and dispatched bytes. Validate every definition at its present schema position before resolution, lowering, profile inspection or any effect. Do not defer a decision to admission or check only the selected node.

## Independently implementable first change

Move the declarations through `valid` in `reader/request.odin` once into `reader/request/types.odin` (package `wrike_request`, import only `../../spec`). The child is a separate package with no import of its parent. This location also lies under the recursive reader copy in the planhost mutant harness. Leave the HTTP path/form builder in the parent. Use explicit import alias `req` for the child in both reader and operands.

```odin
// reader/request
Filters :: struct {
    status, importance, title: string,
    responsibles: []string,
    sub_tasks, descendants, deleted, versions, with_urls: Maybe(bool),
    permalink, metadata, start, end, created_date: string,
}
Request :: struct {
    op: spec.ID,
    target: spec.Target,
    page_size: int,
    cursor, destination: string,
    filters: Filters,
}
// Retain the existing bodies and calling conventions.
status_valid :: proc "contextless" (s: string) -> bool
importance_valid :: proc "contextless" (s: string) -> bool
valid :: proc(r: Request) -> bool

// reader/request.odin, in the parent
Filters :: req.Filters
Request :: req.Request
status_valid :: req.status_valid
importance_valid :: req.importance_valid
valid :: req.valid
```

In `operands/operands.odin` replace the reader import with `req "../reader/request"`. Change the two constructors and validity calls, the signatures below and the lookup field. Use aliases in reader as above, never distinct types or conversions.

```odin
direct_request :: proc(s: ^spec.Selection) -> (req.Request, bool)
lookup_request :: proc(op: spec.ID, target: spec.Target) -> (req.Request, bool)
Effect_Request :: struct {
    op: spec.ID,
    target: spec.Target,
    path, body, correlation: string,
    facts: writer.Facts,
    lookup: req.Request,
}
```

Keep `Effect`, `effect_from`, `build_effect` and the connector's `direct_request :: operands.direct_request` intact. Leave `reader.direct`, `validate`, `execute`, schema, result mapping and both calls from `wrike_view_valid` intact in this change. The reader API remains usable by correlation, query callbacks, read identity, direct CLI, tracker delivery (including `reader.status_valid`) and the native worker. No constructor adds allocation. Requests borrow selection strings or decoded query storage, including the responsible list, through synchronous use only. Check the boolean even when a refused constructor returns populated fields. Effect lists, paths and bodies borrow the supplied arena and input. Never retain them in a plan or grant.

The first change succeeds locally when the operands dependency export contains the child, spec, admin, writer and wire, with **no parent reader package and no vendor**, and a separate reader consumer accepts the very same request with the old API. Compare exact directory names for parent vs child because a subtree ban on reader would also exclude the child. Check the child independently with vendor forbidden. Exercise direct and lookup targets with the light consumer, then pass both into the real reader in a separate integration consumer. Expect the direct flowplan edge and the original package failure to remain. This stage can be implemented and tested independently of a parser decision.

## What still requires the exact interpreter

Keep `schema_wrike`'s closed fields, decoded duplicate handling, version 1, account rules, literal checks, empty-description exception and 4096-byte operand ceiling. Keep `wrike_selection(Wrike_View) -> (spec.Selection, bool)`, including unseen-value rejection, the one canonical grant, reconstructed flags, `--plan` for effects, `spec.parse`, `operand_options_valid` and the stored field-list containment scan. This selection alone is insufficient. Keep the public `wrike_view_valid(Wrike_View) -> bool` contract and its operand-token `.Invalid_Value` rejection.

* For effects retain `effect_from`, explicit rejection of a present unresolved reader grant, then `build_effect`. Keep writer validation, disjoint lists, correlation and group confirmation. A separate reader must differ from the writer and match tasks/folders list for create or get for update. Keep admin free of reader authority.
* For reads require `direct_request` including target, ID, scope, cursor, page and exact safe destination/sink equality. Then run the following single, synchronous operation at the same point. This is the precise interface for factoring the current read branch in reader if an edge is needed. Its inputs come only from that successful selection and request. It confers no authority.

```odin
validate_direct :: proc(r: req.Request, fields: string, grants: [spec.ID]bool,
                        sink_grant: string, a: mem.Allocator) -> bool {
    doc, vars, built := direct(r, fields, a)
    return built && validate({document = doc, variables = vars,
                              grants = grants, single = true}, sink_grant, a)
}
```

Pass `selection.options[.Select]`, `selection.grants` and `selection.options[.Sink_Grant]` unchanged. Retain the call-local dynamic arena with destruction on every exit, the interpreter's nested scratch and response cleanup, no escaping pointers and no resolver or profile. Preserve the current failure mapping and compiler allocation diagnostics. Only after complete success move owned source and pool into Backing. Views borrow until release. Keep `native_service.odin` projection, arm checks and `wrike_node` independent of scratch.

The reference is the generated document **and** JSON variables, with defaults, task nodes/pageInfo wrapper, seven root signatures, actual closed output types, coercion, authorization and dry-result rules. Preserve the pinned engine defaults and overrides (64 KiB document and variables each, body eight times that document bound, depth 8, one direct root, 16 MiB response ceiling), dummy tenant, safe download detection and sink presence. Keep general query mode's separate ten-root limit. A balanced `id { title }`, unknown field or bare object field can pass the containment scan. Valid aliases and nested selections such as `id project { lead: authorId }` on folders must survive. A token allowlist, independent grammar, schema copy, generated verdict cache or accepting only defaults cannot supply this contract.

## Why the second change is blocked

The three-argument `flowplan.compile` has no parser input. In `native_service_test.odin`, `native_service_projections_own_source_and_reject_wrong_arms` compiles a read with `id title`, admits it, overwrites caller input, exports and recompiles it with that same API. Allocation tests also require success before fault injection. A nil-by-default validator that refuses reads loses valid inputs. An optional validator that accepts without parsing publishes invalid plans. Even a mandatory typed procedure parameter would change this standalone contract and require an allowed provider at every caller. A host wrapper cannot repair it. No global installation, implicit context, link trick, test-only import or unchecked intermediate Plan is acceptable.

The missing prerequisite is a reviewed, single-source, vendor-free implementation of the **same** direct decision available to standalone flowplan under its allowed source closure. The only observed implementation mounts and executes the engine at gitlink `fe4816fa63e14c8694a26276130b96fc21085118`. Even a smaller subpackage under vendor is forbidden. A shared upstream factoring would need an independently approved ownership and distribution arrangement satisfying the actual closure, preserving the one parser and schema and proving identical behavior with the pinned reader. No such component or approved relocation is established here. Do not move vendor sources into Noko. Until that prerequisite exists, leave the last import in place. A different design requiring all callers to supply a parser would first require an explicit change to the standalone API contract, outside this repair.

Any future proposal must cover these actual call paths together.

| Entry | Consumers and ordering to preserve |
| --- | --- |
| `compile`, `compile_checked`, `compile_watched`, `compile_effective` | All reach `compile_in_mode → prepare → schema_check → schema_native`. Keep planhost open modes, flowgraph reads, runhost admission, effective plans, watch and reopen. |
| Direct compilation | Timeline names, console inventory and web console, instancehost selection, instances service, webcli sessions/writes, webhost console/drafts, workflow conversion, external consumers and replay must retain their modes. |
| Workflow description | `describe_impl` checks rights and origin before checked compile. Preserve revision checks and the second checked compile of effective bytes in `effective.odin` before executable inventory decisions. |
| Other schema users | `declared_parameters` goes straight to schema checking for catalog registration, call trees, mixed calls and status. Catalog literal edits use `replace_literal_text → prepare`. Preserve the separate already-verified bundle path. |

## Runtime and independent gates

Retain `wrike_workflow_rights`, `native_service_grant_matches` and `native_wrike_grant`. Compare operation, account, reader pair and approved create path to both destination and sink at the shared gate. Preserve read vs effect approval fields, snapshot/source/instance/step binding, policy seal, ticket and live checks. In the CLI keep `wrike_query_args → validate_query` before host open, including operation and document forms. During workflow bind keep `read_identity`'s direct reconstruction and exact validation before inspect, then live right, page cap, sink identity and byte commitment. During dispatch keep `native_wrike_read`'s independent validation before inspect, query reinspection, root authorization and resolver recheck. Preserve preview, approval freshness, mutation identity recheck, apply, cancellation, uncertain publication and recovery. These checks cannot substitute for compile-time rejection.

There are additional integration constraints independent of the reported failure.

* `odin/flowplan/check.py` invokes `tests/boundaries.py` inside that package. Its exact compiler set contains flowplan, agentaccess, datastep, statestep, cachepolicy, stdoutprojection and launchvalues. Replay adds only replay and Raven's Quint binding. Even unrelated existing connector specs in the supplied graph exceed that set. `tests/replay_controls.py` stages only those local dependencies. Planhost's separate copy list also omits several imported connector specs. Preserve those controls, their linkage checks and original/mutant/restored verdicts. A broader production dependency reconciliation is required for those exact closures. No whitelist edits or synthetic packages.
* `mise.toml` also forbids odin-graphql under runhost in the task-handover checks. Darwin `runhost/wrike_darwin.odin` directly imports reader and the full connector, which itself imports GraphQL. Separately relocate concrete Wrike execution to the composing CLI edge if required, retaining typed grant and dispatch checks in runhost. The concrete helper callers are in `cmd/noko/wrike_workflow_darwin.odin`. Audit all other transitive routes before claiming that gate.
* `tests/browser_account/launch.json` records the affected files and imports. Its gate checks exact edges and a pinned manifest hash. Even stage one needs independent reconciliation of those reviewed inputs before integration. Leave validation tools and pins untouched here.

## Acceptance for the coordinator

1. Check and vet changed packages, importers and external consumers, run fatal bad-memory tests and safety checks. For stage one verify the two dependency exports above. For final repair rerun the original `verify:packages` through exit and export all five affected closures independently, plus nodecatalog, noderun and instancepatch. Require zero vendor reachability where banned and retain every positive dependency, test exclusion and link check.
2. Compare old and candidate compile outcomes and exact diagnostics across all modes, declaration and edit paths, registration, description and effective validation. Use all twelve operations, defaults, aliases, nested fields, inline fragments, directives, comments, conflicts, malformed escapes, scalar/object errors, wrapper breakout, page 1/1000/1001, cursor and operand boundaries, wrong grants and unsafe or unequal sinks. Use the pinned direct interpreter as oracle outside pure packages. Compare generated bytes and identities. Require zero profile observations, credentials created, dispatches and peer calls on invalid source. Exercise every compiler allocation failure, release, overwritten input, wrong arm, export and reopen.
3. Retain flowplan, planhost, flowgraph, workflow-description, registration, runstate, runstore, runhost, browser launch, serviceworkflow discovery, completion productivity, Wrike query/change/admin/workflow and tracker fixtures, including loss, resume, duplicate prevention and result caps. Use isolated synthetic fixtures only. Preserve Flowplan Lean budget/span/resolution proofs, WorkflowDescription access and binding proofs, existing Quint invariants, refutations, directed and seeded production replays, flowproof selection and publication controls and all mutation witnesses. These do not establish parser equivalence. Moving unchanged declarations adds no state machine or exact algorithm and needs no new model or theorem.
4. Keep final integration and the full suite open. Record each checked revision, complete log path and actual exit status. No implementation, compilation, test, replay or formal verdict is claimed by this design.
