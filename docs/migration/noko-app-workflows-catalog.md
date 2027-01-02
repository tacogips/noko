# Catalog actions in Workflows

Open **Catalog actions** in Workflows. Select a workflow to work with its stored
revision. The screen uses the app's default local catalog under
`~/.noko/nokoapp/catalog` and the active local profile.

- **Preview file** uses the Definition file picker. Enter the destination
  workflow ID. A new ID offers **Import**. The current selected ID can offer
  **Replace** when the stored revision and activation state match the preview.
- **Preview catalog revision** copies an exact sequence of the selected workflow
  to a new ID. A complete stored bundle carries its assets into the copy.
- **Activate** offers a separate confirmation for an inactive revision.
- **Edit inputs** works from the list row even when a graph needs inputs.
  **Add parameter** takes a name and a value. **Set empty** stages an explicit
  empty value so you can distinguish it from omission. The plan compiler can
  refuse empty values for fields that require text. Use **Add allowed
  dependency** for each dependency you explicitly approve. **Review and load
  inputs** shows exact values in the panel. Use public, nonsecret values because
  the runner receives them as process arguments.
- **Run** reviews the active revision and the resolved plan. For an agent
  workflow, use **Configured agents** and choose the exact configured route
  and model. Pick an executable, a workspace and a private home for the
  invocation. The review shows each agent node's access and where that level
  comes from. **Authorize launch once** sends a single request to the local
  companion.
- **Open Timeline** becomes available when Workflows can read the matching
  committed journal and catalog binding. For cancellation, use the selected
  run's control in Runs. A durable run can also be reopened with
  `noko session show N`. Use `noko workflow status --store ROOT --run-id N`
  for the explicit store view of a run that the CLI can reopen with its
  supported read options.

A changed file, catalog root, revision, binding or activation requires a fresh
preview. If publication is unresolved, use **Check catalog receipt**. The
screen checks the original request and exact resulting revision.

## Catalog integration

The app composes `flows.SCREEN` through the existing registration and supplies
the borrowed `appmodel.Env.desktop`. Before creating the hub, call
`flows.catalog_desktop_bind` with the following adapters. The adapter record is
immutable while a Source or screen is alive.

- `choose_file(view, executable, allocator)` wraps Desk's Definition and Agent
  executable picker. Return an allocator-owned absolute path or cancellation.
- `open_run(view, reference)` forwards the tagged reference through the shell's
  Open_Key flow. Workflows supplies a `Default_Run` only after readback.
- `agents(home, stamp, allocator)` uses shared configured choice metadata.
  Return allocator-owned `Catalog_Agent` rows, including effective effort and
  a nonzero binding for the exact provider instance, driver, vendor, model,
  configuration revisions and profile selection. The Source calls it again
  under the same stamp before launch. The child must also verify the binding.
- `preflight(request, selected, allocator)` wraps the Process owner's
  read-only Catalog launch preparation. Return `Catalog_Grant_Review` with the
  runhost grant commitment, the path identity commitment, and executable
  digests in argv order. The prospective run number in this call is
  `max(i64)`. No runstore has been reserved. The adapter needs to support
  checking path separation without requiring that syntactic store to exist.

Workflows passes `workflow run --store ROOT --run-id N --catalog-snapshot
AUTHORITY/ID/SEQ` with repeated public input options followed by the grant.
A `--param K=V` argument requires a name and an equals sign. A malformed
argument exits 2. An explicit empty value reaches plan admission. If the
plan requires nonempty text, the run exits 1 with `denied` before creating
run data.
`Desktop_Admission.args` borrows the complete tail through the call.
The config and store descriptors are borrowed through launch. Process owns any
copies, selects the companion, checks the actual exec environment and performs
slot admission. A refusal after number reservation leaves that number spent.

`workflowregister/local.catalog_operation_digest` frames the final argv
operands in order. `catalog_preview_digest` binds both plan digests, the
prospective argv digest, the grant path identity commitment and the ordered
configured agent bindings. Recompute the prospective argv using `max(i64)`
and its corresponding default runstore path. The grant commitment remains in
`Desktop_Choice.grant`.

The Process child can call `catalog_workflow_run_checked` with the parsed
request, both expected digests and a live owner and cancellation guard after
verifying its paired inherited catalog descriptors. The adapter checks the
guard before durable catalog selection and again while the selection fence is
held immediately before journal creation. The standalone public CLI caller
uses the same adapter with its existing authority. The Process owner supplies
its own stop and supervision lifecycle.

## Offline verification

The existing Workflows and catalog gates still apply. The coordinator can run
`python3 -B tests/app_workflows/desktop.py DRIVER NOKO NEW_PRIVATE_SCRATCH` against
its checked binaries. The driver uses a live Source and scripted Desk prompts
in an offscreen shell. This covers picker cancellation, changed file refusal,
file import, exact revision copy, activation at equal sequence and resupplying
the parameter and dependency. The direct snapshot run checks durable readback,
rejects a changed instance pin and requires a valid receipt to report terminal
completion. All fixture paths and values are local.

`catalog_desktop_live_launch` is the driver's additional callable journey for
a coordinator-supplied production Process runtime. Seed the `bound` definition
with `driver catalog-seed SCRATCH` after registering the ordinary seed in the
same HOME. Its Desk script loads the exact input and approves Run through the
screen. It waits for a confirmed run reference. Test real Timeline routing,
cancellation and slot cuts with the integrated shell and companion.
