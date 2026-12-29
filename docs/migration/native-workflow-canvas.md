# Native steps in the Workflows canvas

## Diagnosis at bb43f7db75cfba38f4f37a44f4e58507378cc3e7

The operation check exposed a product compilation error. At
`odin/appscreens/flows/graph.odin:17–32`, the exhaustive switch on
`fp.Node_View.kind` omits `.Native`. The trailing return cannot satisfy
Odin's exhaustiveness check. The plan already assigns tag 12 and decodes
"native" (`odin/flowplan/graph.odin:21,148`). This case is reachable even
in a read-only screen. `odin/planhost/planhost.odin:35–36` includes it in
`definition_caps()`, the profile used by `graph_build` at graph.odin:49.
The descriptors at `odin/flowplan/native.odin:28–34` cover public search
and page reads. The compiler test at `odin/flowplan/native_test.odin:9–45`
distinguishes native admission and accounting from plugins. Relabeling
these steps as Plugin would misidentify the operation.

The gate is correct. The screen enum at `flows.odin:61–75` also lacks a
corresponding value. Adding that value requires handling it in both
exhaustive presentation switches at `canvas_view.odin:86–114`. The node
stripe and overview mark use the same color function (166, 195), and the
detail line uses the title (170). No other app or shell consumer switches
on this enum. The workflow driver reports layers (tests/app_workflows/driver/main.odin:361–367)
and its demo constructs agent steps. Its existing snapshots cannot catch
a native step mislabeled as another nonliteral kind.

## Baseline evidence

A foreground, isolated compile on this checkout reproduced
`graph.odin(18:2) Unhandled switch case: Native` as its sole diagnostic,
exit 1. Complete log at `.raven/completion/native-graph-consumer.log`.
To reproduce, use a private run directory under the root resolved by
`mise exec -- python -B scripts/odin_paths.py` before changing HOME.
Set HOME, TMPDIR, TMP and TEMP to the run directory. Mirror
`odin/appscreens/flows` there with unchanged graph.odin and a types.odin
containing the flows_screen package, the flowcanvas "canvas" import and
the verbatim declarations from Step_Kind through Graph in flows.odin.
Link canvas and the sibling odin package directories other than appscreens
to this checkout. Run the following through the mise environment and
remove only the temporary mirror on exit.

```sh
odin check "$run/odin/appscreens/flows" -no-entry-point -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access
```

Earlier probe setup failures all exited 1. Complete logs under
`.raven/completion/` are `native-consumer-baseline.log` (the pinned
`odin check` rejects -o, so omit optimization flags for check),
`native-driver-check.log` (vendor/odin-http-client/odin/http/tls_gate.odin:5
imports the as yet unprepared .raven/tls package) and
`native-graph-check.log` (first mirror omitted four flowplan imports).
The final mirror included the real transitive packages. The normal
workflow gate already depends on build:http-tls (mise.toml:1378–1381,
6902). Keep that preparation intact. No dependency or pin change.
No linked program, runtime regression or sealed gate ran during design.

## Invariant and edits

Preserve the definition-to-graph contract in
`docs/migration/noko-app-workflows.md:373–377`. Each projected step keeps
its authored step ID, role and position in plan order. Only literals are
Text. Every native node has the distinct title Native and the theme's
amber accent, shared with other operations that can reach outside the
plan, including Command and Plugin. Color expresses a visual grouping,
never permission to run. The canvas needs no operands, provider details
or operation-specific dispatch.

Change only these files under `odin/appscreens/flows/` after design review.

* In `flows.odin`, append Native after Git in Step_Kind, preserving the
  u8 representation and all old ordinals.
* In `graph.odin`, add the explicit `case .Native: return .Native` to
  step_kind. Preserve the Agent/Reviewer distinction and all prior arms.
* In `canvas_view.odin`, add .Native to the amber arm of kind_color and
  give it its own "Native" arm in kind_title. Keep all three switches
  exhaustive without default or #partial. Leave the existing labels,
  role suffixes, zoom behavior and drawing code unchanged.
* In `flows_test.odin`, extend `each_stored_kind_has_a_title` (4769–4775)
  with the regression below, using a file-private helper if useful.
  Retain the entire existing enumeration loop and both assertions.

The mapping is pure. `graph_build` passes only count, entry, edges and
place storage to layout (graph.odin:71–79). Changing kind cannot change
reachability, edge order, layers, coordinates or extents. Preserve the
existing plan release, name cloning, publication and error paths. No
changes to catalog access, capabilities, launch paths, public procedures,
geometry proofs, harness counts or mutation controls.

## Offline regression

Use a literal source string in the test, following the accepted page case
in flowplan/native_test.odin. Deliberately distinguish step and node IDs.

```json
{
  "format": "noko-plan-2", "id": "readpage", "entryStepId": "start",
  "nodes": [
    {"id": "seed", "kind": "literal", "text": "hi"},
    {"id": "page", "kind": "native", "native": {"op": "public.page", "url": "https://example.org/", "timeoutMs": 1000}}
  ],
  "steps": [{"id": "start", "nodeId": "seed"}, {"id": "fetch", "nodeId": "page"}],
  "transitions": [{"fromStepId": "start", "target": {"kind": "local", "toStepId": "fetch"}}]
}
```

Call production graph_build on the bytes with a fresh Graph and separate
kept and scratch growing arenas following flows_test.odin:1795–1818.
Check each initialization before use and defer each successful arena's
destruction. Require success and clear scratch before inspecting the
graph. Guard lengths before indexing. This exercises real definition
admission, projection and plan release without a store, window, launch
or URL access.

Require entry 0, two Plain steps start/Text and fetch/Native in order,
one forward edge 0 to 1 with back false, and no problem. Check places
(layer,row,x,y) of (0,0,40,40) and (1,0,312,40) and world 528 by 144,
from canvas/layout.odin:8–12,105–111. For the actual projected kinds
assert titles "Text" and "Native" and colors emerald and amber respectively
with both light and dark appshell.theme_for values. Use the existing test
so the exact 33 screen and 10 canvas counts remain intact
(mise.toml:6919, tests/app_shell/harness.py:36). Before repair compilation
fails. A compiling substitution of Plugin would pass the old nonempty
and non-Text assertions but must fail the new kind and title checks.
An emerald native stripe must fail the color check. The correct mapping
must pass all of them. Keep the wave, refusal, pixel and mutant cases.

## Verification

Leave ODIN_CHECK_RELEASE unset. The implementer can use the isolated
compile above for feedback. With generated dependencies prepared,
`odin check tests/app_workflows/driver -vet -vet-nil-deref -vet-uninitialized -vet-atomic-access`
checks the full consumer without linking. Use private scratch and HOME.
The automatic verify node runs the following batch once on the sealed
commit with modes from the repository and all dependencies intact.

```sh
mise exec -- python -B scripts/migration/run_checks.py verify:operation-check verify:app-workflows verify:app-shell verify:packages verify:check-modes verify:safety
```

Require final exit statuses and complete log paths for every task.
Retain the workflow gate's Lean proof, exact unit totals, memory checks,
offscreen and private fixture checks and clean-before/after mutant runs.
The coordinator owns `mise exec -- python -B scripts/migration/run_checks.py --all`
at integration. No duplicate precommit batch.
