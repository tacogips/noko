# Check the named launch grant before taking a run number

This design addresses the second P1 in `.riela/incoming/gap-native-integration142.json`
at `2b5d3cf7`. It covers local `noko run ID` on Darwin. Explicit JSON,
command routing, file runs, explicit stores, remote submission and resume
semantics stay outside this change.

## Contract and failure

For either active, unambiguous origin, a request rejected by the provisional
named parser or the existing single-grant path check must never reach
`runhome.reserve`. It consumes no number, announces no start, creates no run
or journal and dispatches no step. This is a constraint on run effects.
Normal model, variable, catalog and package reads still occur.

The original Rust `a5e62e1:src/commands/run/execute.rs` prepares optional Git
host grants at lines 422–430 before calling `launch_with_options` for a new
execution at 554. Those are different permissions. The numbered directory
contract comes from [run defaults](noko-run-defaults.md), I2–I9.
`odin/runhome/runhome_darwin.odin:reserve` takes a number at successful
`mkdirat`, even if settlement or publication fails later. Hiding an empty
folder, deleting it or reusing its number would break recovery.

At this checkout `main.odin` applies model selection and
`direct_run_darwin.odin:direct_run_main` passes the bounded delegated tail
to `.Named`. `directrun/args.odin:515–548` checks tuple completeness.
A complete tuple can still contain a relative or absent directory.

* In `odin/cmd/noko/default_run_darwin.odin:171–194` the package branch
  spells the generation token, parses a provisional request and checks
  its grant before opening the plan with the resulting capabilities.
* Lines 195–246 select the user head with inputs, summarize it, spell the
  token, finish selection, close the owner and check for missing authority.
  They currently skip the two provisional checks. Lines 251–269 announce
  the reserved number before parsing the real request. A relative workdir
  then fails grammar. An absent absolute directory passes grammar and
  reaches the denial in `runhost/execute.odin:657–664`. Either can leave a
  visible `not_recorded` row despite zero launches. These are predictions
  from source, not measured outcomes.

## Smallest change and ownership

Keep the existing signature
`named_run_main :: proc(o: ^directrun.Run_Options, tail: []string, completed: ^bool = nil) -> int`.
In that file insert this block after the existing missing-agent-grant
diagnostic and immediately before `catalog_run_pause(CATALOG_RUN_NAMED_PREFLIGHT)`.

```odin
if selected == nil {
    preview, parsed := named_request(home, "1", token, tail)
    if !parsed {return named_failure(2, "invalid arguments")}
    if !runhost.catalog_grant_preflight(preview) {return named_failure(1, "denied")}
}
```

At this point nil means a successfully selected user workflow. Missing,
inactive, ambiguous, input, conflict, summary, token, finish and checked
close failures retain precedence. Keep the package block in place, including
its order relative to plan diagnosis and its ID, revision and instance checks.
Check even a supplied grant on a zero-agent plan. Do not require one there.
Narrow the comment above the procedure to describe early refusals and
the remaining fallible admission after reservation.

* File-private `named_request :: proc(path, number, token: string, tail: []string) -> (runhost.Request, bool)`
  prefixes the same bounded tail with `--store HOME --run-id 1 --catalog-snapshot TOKEN`
  in its fixed `directrun.MAX_DELEGATED + 6` array. The placeholders satisfy
  parser shape only. No store is opened and no number is predicted.
  `runhost.parse_request("run", ...)` must return `.Ok` with `has_snapshot`.
  It checks root and snapshot spelling too, and uses `flowrun.decide` with
  the catalog dummy operand for the existing path bounds, absolute spelling
  and grant grammar. Never normalize or fill in a refused path.
* `runhost.catalog_grant_preflight :: proc(req: Request) -> bool` returns
  true without a single grant. Otherwise it requires an absolute reviewed
  executable (final component opened without following a link, regular,
  effective-user owned, no group/other write, X_OK) and openable absolute
  workdir and grant home directories. See `catalog_preflight_darwin.odin`
  and `profile_host_darwin.odin:exe_reviewed_ok`. This does not establish
  directory privacy, pin identities or authorize launch. Keep profile checks
  separate. Use only these existing checks. No trial execution, provider
  query, directory creation, store open or extra catalog selection.
* `catalog.select_head_plan_inputs` in `catalog/selection_darwin.odin`
  owns a plan and pin through the selection. Keep exactly one
  `catalog.finish` on success and retain checked close and retained-owner
  cleanup. `snapshot_token` copies into the caller's 256-byte buffer before
  finish. The preview borrows that token, HOME and argument strings only
  within the block. Never retain its fields, transfer ownership or reset
  temporary storage. The existing variables, registry detail, root handles,
  visibility arena and observed package read keep their current cleanup
  scopes through synchronous use. No new allocation, callback, import,
  exported API or dependency edge.

## Authority after the check

Keep the pause, reservation, real number and start diagnostics, root
construction, fresh `named_request(path, number, token, tail)`,
`direct_add_inputs` and `named_combined_start`. Preserve storage separation
and the second grant check in runhost before durable catalog selection.
A path can change between checks. Keep runtime admission, access, model,
grant and launcher checks unchanged. Never promote preview success to a
capability or substitute its request for the real one.

Keep `package_named_run_darwin.odin` and `catalog_run_darwin.odin` fences.
Reopen and check the expected active head and durable selection, or require
continued user absence for a package. Keep binding checks, visibility guards,
collision detection, same visible workflow comparison, plan matching,
revalidation through publication and checked release. Never retry against
a different head. A late denial, stale selection or crash can still consume
a number. Preserve inspection, journal recovery, unreadable entries and
truthful unrecorded rows.

## Offline acceptance

Extend `tests/run_defaults/cli_check.py` inside case N, keeping the 16-case
harness and every current assertion. Use the ordinary binary and two
independent fresh `Box` homes with the existing clean environment and
private scratch. Keep the user `box.register(AGENT)` and missing grant
control. Insert the refusals after `Agent(box)` before its first valid run.
For the other box use `package_store.cli.package` and its local agent
definition (alias separately), install the local source and sync project
scope as in `package_named_replacement`. Leave that ID out of the user
catalog. Ensure the private app directory exists for the fixture config.
Use the same offline Agent mechanism and configured model in both boxes.
Exercise ordinary named lookup, never package temp-run.

For each origin record the empty `box.listing()`, `box.runs()` and the
presence and tree of `box.home / RUNS` after setup. In that same home run
`run ID` twice with independent copies of `agent.grant`. Change only the
value following `--workdir`.

| Workdir | Exit | Exact stderr bytes |
| --- | --- | --- |
| `relative` | 2 | `noko: run: invalid arguments\n` |
| absent absolute child of the private box | 1 | `noko: run: denied\n` |

After **each** refusal require empty stdout and the exact single line
using `Box.exits` (no starting, session hint or model line), zero
`agent.starts()`, absent missing path, unchanged runs tree including root
absence, and a fresh process listing identical to baseline. An empty list
alone misses a newly created runs root. Then restore the original grant
without cleaning or resetting anything. Require exit 0, start and hint
for number 1 and the selected version, one configured model line, native
string ID `"1"`, terminal cause `succeeded`, exactly one fixture launch,
only directory `1`, its journal and exactly `[row(1, ID, "completed")]`
on reopen. Check the package snapshot against the installed workflow.
Preserve N's prompt, argv, access, explicit model, crash at 3, resume
without and with model, and no-agent controls.

Keep driver evidence separate. At the existing `named_preflight_selected`
pause in a fresh valid user fixture, assert no number yet, rename the
private workdir away and continue. Require late denial, zero starts,
reserved 1 without journal and a reopened `not_recorded` row. Restore the
directory and require the next valid run to take 2. Use the existing
bounded stop and child cleanup pattern. Preserve cases I–K, stale head,
replacement, deactivation, collision, lock release, frozen evidence,
concurrency, privacy, malformed and partial grants and all resume controls.

## Evidence still required

The coordinator should capture the failing user witness against the old
implementation and passing user and package cases against the candidate,
then run the affected CLI check and vet, `verify:run-defaults`,
`verify:direct-run`, `verify:catalog-durable`, `verify:package-store-sync`
(including visible choice and damage), `verify:packages`, `verify:safety`
and `verify:check-modes`. Retain CLI matrix, importer and native completion
coverage, existing dependency checks including runhome isolation, all
formal bounds, proofs, negative controls, mutation tests and production
replays. This reorders existing host checks without changing a transition
or exact algorithm. No new Quint or Lean obligation arises. Existing
reservation proofs alone cannot establish CLI ordering.

Keep final integration and release-mode checks in their assigned stages.
Record checked commit, mode, final exit status and complete log path per
gate. No verification ran for this design. Implementation, regression
evidence, independent review and acceptance remain open.
