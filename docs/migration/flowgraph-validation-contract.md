# Workflow validation of a positional catalog ID

## Decision and baseline

Repair the executable check. Keep the product, planhost tests and goldens unchanged.
At `771dab176d7b599e099922d73a8ef29181a63d4c`, `odin/flowgraph/tests/check.py:116–119`
puts `["validate", "a"]` in the malformed argv table as usage8. Since
`42ee8118`, the command accepts registered IDs. The fixture has no catalog
(lines 33–44), so this well-formed request fails during lookup. Both
`test:flowgraph` (`scripts/check-noko.sh:110–112`) and the preservation phase
of `test:flowrun` (`odin/flowrun/check.py:483–485`) execute that same assertion.

With ODIN_CHECK_RELEASE unset, `mise exec -- python -B scripts/migration/run_checks.py --jobs 1 build:noko-check`
exited 0 (build only, zero checks, complete log `.raven/checks.l3wca0bz/builds.log`).
A focused offline Python probe ran `.raven/check/noko workflow` in a private cwd
with a nonexistent private HOME, then used private catalog fixture descriptors
for init and import. It exited **1** comparing the original usage8 tuple to
the first row below. Complete log including child statuses and comparisons
is at `.raven/completion/validation-baseline.log`. These are observed bytes,
with empty streams shown as `""`.

| Tail | Catalog | Exit | stdout | stderr |
| --- | --- | ---: | --- | --- |
| `validate a` | absent roots | 1 | `""` | `noko: workflow description: catalog unavailable\n` |
| `validate a` | initialized, no a | 1 | `""` | `noko: workflow validate: not found\n` |
| `validate a` | active imported literal a | 0 | `workflow is valid\n` | `""` |
| `validate a..b` | absent or populated | 2 | `""` | `noko: workflow: usage\n` |
| `validate ./a` | absent | 2 | `""` | `noko: workflow: usage\n` |

Each validation left the private tree unchanged and, where initialized, all
logical tables unchanged. Only fixture setup deliberately wrote state.

## Invariant and evidence

For a single plain positional argument, syntax decides routing before storage
availability can affect the outcome. A valid ID selects a read of the visible
current definition. Validation cannot initialize storage, change the source,
activation or history, or launch work. An unavailable catalog and a missing
head are distinct operational failures. A malformed positional argument
retains the legacy usage result. File validation requires an explicit file option.

* Rust `a5e62e1:crates/core/noko-workflow/src/model/ids.rs:15–26,35–38,83`
  admits 1–128 bytes beginning with ASCII alphanumeric, followed by ASCII
  alphanumeric, dot, underscore or hyphen, excluding adjacent dots. Thus
  `a` qualifies and `a..b` does not. At that pin `src/commands/workflow/validate.rs:60–105,233–249,300–306`
  accepts one ID or file, treats store and visible snapshot failures as
  failures and prints the text success line. The Odin routing and diagnostic
  contract comes from `docs/migration/effective-plan-validation.md:7,28,36–37,48,54`.
* `odin/cmd/noko/main.odin:599–601` selects by
  `odin/workflowdescription/request.odin:70–90,103–110,165–166`.
  `odin/cmd/noko/effective_validation_darwin.odin:87–98` forwards the ID to
  `description_darwin.odin:117–141` in the same directory. Missing roots
  fail before open. Existing storage uses .Existing. Hidden heads use
  lines 23 and 74–79, and success uses `odin/workflowdescription/describe.odin:195`.
* For the malformed single token, planhost accepts neither file shape
  (`odin/planhost/cli/decide.odin:104–114`, `cli.odin:309–315`).
  Keep `odin/planhost/tests/check.py:262–278,305–306,457` including the
  actual bare file refusal, help, digest, agent and symlink controls.

## Implementation and regression tests

Change only these two test files alongside this design.

1. In `odin/flowgraph/tests/check.py:116–119` use `["validate", "a..b"]`
   at index 8. Keep every other row and the exact usage assertion. Immediately
   exercise the original `["workflow", "validate", "a"]` separately through
   `run` and `expect` with the first row's complete tuple. Keep the original
   clean environment and missing HOME. Compare recursive relative entries,
   file bytes and kinds under RUN_DIR and CWD before and after each validation,
   including the absence of HOME even as a symlink. Report differences through
   the existing failure accumulator. Keep the final cwd check and all help bytes.
2. At the start of `tests/workflow_description/check.py:943` in
   `check_effective_validation(job)` (called at line 868), use the already
   initialized Job and its existing helpers (lines 596–606,625–694).
   Before importing a, check the second row. Seed `job.source("a.json", definition("a", "seed"))`
   and `job.change("import", "a", "a.json")` outside the read comparisons.
   Require an active a via `job.evidence("a")`. Check the third row and repeat
   the malformed fourth row against this populated store. Use `job.call`
   with the unadorned positional argv and `require` on all three tuple fields
   including trailing newlines. For each call separately capture `job.state()`
   and `job.tree()` beforehand, compare the tree immediately afterward and
   then all table rows. Include config, store, project, home and cwd. Retain
   every later effective validation case, launch sentinel and mutation control.

The original combined check fails before the repair and should pass afterward.
The added witnesses pin existing behavior. Sending all IDs back to planhost
would fail both catalog outcomes, treating every lookup as unavailable would
fail the initialized cases, and accepting adjacent dots would fail usage8.
No range of statuses, substring match or regenerated golden is acceptable.

## Acceptance

The sealed verify node runs the following batch once on the reviewed input.
Retain the exit status and complete runner and task logs. No acceptance result
is claimed here. The coordinator runs the full suite with `--all` at integration.

```sh
mise exec -- python -B scripts/migration/run_checks.py test:flowgraph test:flowrun test:planhost verify:workflow-description verify:check-modes verify:safety
```
