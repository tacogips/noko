# Refuse an unused single launch grant before named selection pins or reserves

Design against `6d3db72cb`. This extends [named refusal preflight](named-run-refusal-preflight.md)
and [named JSON](named-run-explicit-json.md). The reported njprobe154a witness
spends number 1 on a literal before denial. Case N's new
`literal_grant_preflight` expects success with the same excess authority.
The late denial is correct. Move knowledge of that mismatch into preflight
and correct the expectation. No probe was run for this design.

## Decision and scope

For an active, uniquely resolved local named plan with valid inputs, a parsed
single launch grant and zero effective agent steps, return exit 1, empty
stdout and exactly `b"noko: run: denied\n"`. No ordinal acquisition, selection
slot, grant reopen, reservation, start, hint, model line, journal, receipt or
child. Preserve a preexisting pin and the entire private tree. Never create
then remove a pin or run, reclaim a number, drop a grant or retry without it.
The same literal with its exact dependency permission and no launch grant
must still run. A grant needed by even one effective step stays eligible for
the existing checks regardless of which branch eventually runs.

Cover both user and visible installed package origins in
`odin/cmd/noko/default_run_darwin.odin`. Cover `run ID` with default output
and both `run ID` and `workflow run ID` with explicit JSON (split and
equals forms). Keep the actual dispatch in `main.odin` and
`direct_run_darwin.odin`. The workflow spelling claims only explicit named
output via `direct_named_alias_main`. An unclaimed bare workflow tail still
goes to standalone admission. Do not create a default-output alias to make
a test matrix rectangular. Leave store, HTTP, file, submit, call-step,
package run and temp-run, service, desktop, resume and activation routes alone.

## Why the local answer is exact

* `runhost/execute.odin` rechecks grant paths, selects and admits the catalog
  source, verifies the plan and applies the create access rule.
  `step_authority_darwin.odin:admit_step_tree` opens calls, then compares
  `tree_need(s)` with `request_given(&s.req, typed)` through `sg.admit_run`.
  In `step_grant.odin` a single grant, profile mode or typed provider supplies
  Agent. `plan_needs` includes Agent exactly when the projected agent count
  is positive. `stepgrant/admit.odin` requires valid equal sets for a new
  run. An extra Agent gives Refused, mapped to denied. Preserve that final
  decision, all other bits, push diagnostics, child narrowing, seals,
  access, runtime model and resume checks.
* `flowplan/inspect.odin:summary` counts Agent occurrences over the compiled
  graph's expanded steps. `flowplan/local/view.odin` copies that count into
  the execution plan. Count effective steps including workers and possible
  branches, independent of output projection, node declarations, a literal
  Finish, limits or observed launches. An agent feeding a public final
  literal needs the grant. Never scan source text or infer need from a sink.
* A root count alone is unsafe in general. In `runhost/call_tree_darwin.odin`
  a Workflow step itself adds no Agent. `calls_open` checks the directory
  mode, `call_walk` visits expanded steps, and `call_visit` admits bound
  descendants and unions each plan's needs. `tree_need` uses the frozen
  closure for the root or the callee row for a child. A zero-agent root
  calling a child or grandchild with an agent needs Agent. Keep this path
  intact, including cycle, depth, fanout, binding and frozen evidence checks.
* Here `catalog/candidate.odin` uses `planhost.definition_caps()` for ordinary
  user definitions. Reviewer and Native definition support confer no runtime
  grant. Bundle projections add command inspection only and selection
  rejects tag 2. `planhost/planhost.odin:local_caps` has Compute and Assistant
  and a variable agent bit. Neither profile enables Workflow, which
  `flowplan/kinds.odin` gates and `flowplan/plan.odin:admit` checks on steps.
  The package preview and ordinary catalog runtime in `runhost/admit.odin`
  use local caps. Named arguments provide no workflow directory, typed
  host, profiles or other step grants. Thus no admitted named call can
  hide an Agent need. Keep definition and runtime roles distinct. Do not
  switch to run_caps, validation, review or native execution, add flags,
  resolve callees here or apply this shortcut to shared runhost. Any future
  named call support must revisit this premise and use the full closure.
* `planhost/inputs.odin:open_inputs` bounds inputs, substitutes the supplied
  dependency list, compiles bindings, admits and rejects unrequired
  permissions. Capability shape, roles, required dependencies, agent,
  command, gated kinds and dynamic admission retain their order. An enabled
  agent bit permits agent steps without requiring any. Matching `db` satisfies
  only the dependency. It neither consumes Agent nor excuses its surplus.
* `runhost/launch_darwin.odin` already checks agent presence against supplied
  authority after admission. `catalog_preflight_darwin.odin:catalog_launch_preflight`
  checks exact stepgrant equality. Its separate `catalog_grant_preflight`
  checks executable and directories only. Preserve both APIs.
  `tests/graphql_launch/check.py` rejects an unused grant before an endpoint,
  `tests/catalog_durable/process_check.py` checks the absent fingerprint on
  a literal, and `tests/step_combinations/check.py` checks extra permissions,
  nested rows and deep descendant needs. These support refusal and the
  no-grant positive control. They do not prove named filesystem ordering.

## Minimal implementation and diagnostic order

Change only the existing CLI composition file and case N in
`tests/run_defaults/cli_check.py`. No public API, import, package, callback
or gate change. Keep these signatures and add one file-private scalar field
`needs_agent: bool` to `Named_Inspection`.

```odin
named_check :: proc(ctx: rawptr, plan: ^fp.Plan) -> bool
named_user_preflight :: proc(state: ^Named_Preflight_Catalog, caller: catalog.Caller,
    head: catalog.Snapshot, inputs: ph.Inputs, inspection: Named_Inspection) -> int
named_run_at_root :: proc(o: ^directrun.Run_Options, tail: []string, completed: ^bool,
    home: string, variables: ^Direct_Variables, inputs: ^ph.Input_Set,
    state: ^Named_Preflight_Catalog) -> int
```

1. Keep model filling, option ownership, tuple completeness, unsupported
   flags, delegated bounds, variable loading, HOME, catalog reads, visibility
   and ambiguity before active filtering. A lone `--model` remains an
   incomplete grant under directrun. Keep configured and explicit models on
   complete tuples. Never infer authority from a model or a dependency.
2. User selection still starts with `catalog.check_head_inputs`. Preserve
   exact head, compiled source, input and stored instance checks before the
   callback. In `catalog/snapshot_darwin.odin:load_definition`, Denied maps
   to Unauthorized before caller diagnostic classification. Missing or extra
   dependency therefore keeps exit 1 and `Unauthorized\n`, even with a bad
   executable. Keep variable mismatch (2), stored value conflict (1), damage,
   unsupported, memory, inactive, busy and close diagnostics unchanged.
3. In `named_check`, after successful summary and token validation assign
   `check.needs_agent = summary.agents > 0`. Use it in the existing missing
   authorization check. Preserve reply computation and wiping, missing grant
   guidance, provisional `named_request(home, "1", token, tail)`, Bad_Request
   and the no-grant path including Pin only on success. Every parsed
   `preview.has_grant` still returns false with Check_Grant, including surplus
   and invalid reply. No path probe, dispatch, wait, catalog reentry or
   retained plan under the writer.
4. Keep checked close, Finish_Failed, selection errors and result/decision
   matching in their current order. Only Inspected with Check_Grant enters
   the supplied path. Reparse from unchanged storage and require has_grant
   (otherwise 2, invalid arguments). Immediately after the existing
   `catalog_grant_preflight(preview)` failure return, insert
   `if !check.needs_agent {return named_failure(1, "denied")}`.
   Thus malformed spelling precedes path refusal, and grant denial precedes
   reporting `result unavailable`, the grant reopen pause and any ordinal
   error. A valid needed grant with an invalid reply still gives result
   unavailable. Do not short-circuit the existing filesystem predicate.
5. Include the package branch. It currently validates the tuple and paths
   before opening the active generation under local caps. Those caps allow
   a granted literal. Both origins then share reserve and
   `package_named_run_darwin.odin:named_combined_start`, which routes both
   outputs through catalog execution with the same exact admission. Leaving
   this branch out would retain the same late failure by source inspection.
   Keep token, parse, checked writer close for supplied paths, path preflight,
   `ph.open_inputs`, Denied before caller input classification, summary
   ID/revision, instance capture, reply computation, checked close and
   existing missing-grant check in place. Immediately before reporting a bad
   reply insert `if req.has_grant && summary.agents == 0 {return named_failure(1, "denied")}`.
   Preserve package invalid input (2), denied (1), plan and identity errors.
   In particular invalid paths still precede package input diagnosis.
   No package ordinal or user selection is required.
6. Only eligible supplied user requests reach the reopen pause. Preserve
   root, authority, database and reservation identities, fresh comparison
   of head and both digests with identical inputs, pin, finish and checked
   close. Preserve no-grant Finished/Pin and fail closed on inconsistent
   results. Keep pre-reservation pause, atomic reserve, real request and
   inputs, durable selection, user absence for packages, guards, generation,
   binding, collision and publication revalidation, checked release and
   late unrecorded rows. A subsequent race may still spend a number.

The callback borrows the stack context and read-only plan synchronously.
Only the new boolean survives plan release alongside existing verdicts and
by-value digests. No summary string, seed, request or plan escapes. Catalog
owns load, pin transfer and finish. Keep retained-owner retry before root
close and earlier diagnostic precedence. Package plan has one deferred
`fp.release` after successful open. Keep argv, variables, input set, token
buffer, registry detail, visible arena and observed read alive through their
current last uses. No new allocation, owner, lock, process or cleanup.

## Offline evidence and review

* Retain all 16 cases. In N use fresh private Boxes and ordinary binary per
  named spelling/output. Include plain DAILY and the existing imported
  daily with `p=x`, literal sink `q` and `requires=["db"]`. Retain missing
  and extra dependency and invalid executable checks. Cross surplus with
  missing binding, conflicting value, relative path, malformed tuple,
  explicit model and an invalid explicit object reply. Assert the first
  applicable diagnostic above. Keep the same bad reply without a grant as
  a result-unavailable control.
* Replace the granted success in `literal_grant_preflight` with
  `preflight_refusal(box, pin, 1, DENIED_GRANT, *args, *permissions, *agent.grant, agent=agent)`.
  Repeat with a typed fixture model. Keep the open empty stdin pipe, timeout,
  exact three outputs, full `tree(box.base)`, ordinal and runs root lstat
  including absence, empty fresh listing and runs, and zero fixture starts
  after each rejection. No exclusions or cleanup between attempts. Repeat
  with a normal existing ordinal from activation in a separate fixture.
* In the same fresh rejection home run `box.run(*args, *permissions)`.
  Require exit 0, exactly `box.started(1)` without a model line, explicit
  `expect_named_json` with `b'"q"'` or default report ID `"1"`, succeeded
  and correct sink. Require normal pin, only folder 1 and one journal,
  zero starts and completed show/list/latest with imported version. Keep
  the matching no-grant control for plain DAILY too.
* N's `unusable_ordinal_refusals` mode fixture currently expects Corrupt on
  a granted DAILY. That surplus must now be denied before touching the
  damaged pin. Preserve the original no-grant Corrupt and invalid path
  checks. **Retain the granted Corrupt coverage** in a separate mode-damaged
  fixture using `static_after_agent()`, valid explicit projection and valid
  needed grant, same exact `b"Corrupt\n"` and full refusal assertions. Keep
  symlink, dangling, directory, hardlink, sentinel, held lock and retry rows.
* Install and project-sync a local literal package as in
  `package_named_replacement`, no user head. Exercise the same named routes,
  full refusal tree and first no-grant success with generation, snapshot,
  digest, sink and journal checked. Keep package agent success, reviewer
  refusal, collision, replacement, deactivation, activation and stale races.
  Keep genuine agent missing/path/bad sink checks, agent before public literal,
  one launch with exact prompt, argv, access and model, crash and resume.
  Preserve expanded worker and descendant-only authority controls in their
  supported routes. Review a zero-agent caller with an agent descendant
  against exact, missing and surplus grants. Never enable calls on named
  runs for a fixture. Keep driver races and late denial separate. The
  reservation-replaced fixture correction belongs to separate work.
* Independent design review should check closure, competing diagnostics,
  damaged-pin coverage and package parity before implementation. Require
  independent implementation review of the checked commit and complete
  before/after evidence. Coordinator owns all execution, including focused
  CLI vet and tests, named reply and catalog selection tests, run-defaults,
  direct-run, catalog admission/durable/lifecycle, workflow activation,
  package-store sync and visibility, workflow calls, step combinations,
  GraphQL launch, CLI matrix, native completion, package dependencies,
  importers, safety, check modes and existing memory and sanitizer gates.
  Preserve every prior proof, bound, replay, mutation and negative control.
  This reads one compiled fact and exits through existing refusal paths.
  No new lifecycle, state machine or exact algorithm requires a new model
  or theorem. If scope adds one, require separate design and Quint invariant
  with simulation and checking or Lean theorem and proof before Odin, plus
  production replay as applicable. Existing proofs cannot show tree equality.
  Keep full integration and release gates at their assigned stages. Record
  commit, mode, final exit status and complete log path per check. No build,
  test, CLI probe or formal check ran here. Implementation, evidence, review
  and acceptance remain open.
