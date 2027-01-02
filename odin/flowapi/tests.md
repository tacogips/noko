# noko workflow serve: test evidence

Run from the repo root: `mise exec -- python -B odin/flowapi/check.py`
(exit 0 only if every stage ran and passed; any SKIPPED stage exits 3).

## Status: rerun pending after the A2 escape-fixture repair

Run `check.r2uiiykm` (`.raven/noko-flowapi-check.log`) passed all 12 stages
(design, deps, check, unit, consumer, model, replay, lean, cli, existing,
loopback, slow; exit 0). It is the newest full pass and supersedes the older
`check._n0pvokk` run described further down. Afterwards only test files changed:
real `\uXXXX` escape fixtures in `flowapi_test.odin` and
`flowapi_budget_test.odin` (built from `"\x5cu"`), a 129-escaped-byte refusal,
a depth-12 `Outcome.Data` assertion and success/OOM assertions in
`service_execute_unwinds_on_allocation_failure`. These edits have not been
compiled or run: command execution was refused in the session that made them.

The older notes below are kept for history.

The latest repairs (default loopback/slow stages, A5 budget tests in
`flowapi_budget_test.odin`, Host header tests, `process_main` ordering, timer
order in `serve_loop`) have not been compiled or run. In the session that wrote
them every `odin`, `python`, `mise` and `raven` invocation was refused with
"requires approval". Nothing below is a pass for the current tree.

## Last recorded run (older tree, `.raven/noko-flowapi-check.log`)

Run id `check._n0pvokk`. These stages exited 0 on that older tree:

- design, deps, check, unit, consumer, model (Quint rust backend invariant and
  seeded simulation), replay (9 named traces, 100 simulated traces, 8 negative
  controls), lean (bindings regeneration, native comparison, 3 mutants), cli
  (debug and speed builds, offline cases), existing (flowgraph, pdfcli, aicli).
- `loopback` and `slow` were SKIPPED. That run was not a pass for them.
- `verify-design.sh flowapi recheck`: axiom audit ok, design.md,
  design-review.md and Flowapi.lean OK.

The repairs listed above postdate that run, so it is evidence only for the
unchanged stages, not for the current sources.

## To obtain evidence

1. `mise exec -- python -B odin/flowapi/check.py > .raven/noko-flowapi-check.log 2>&1`
2. Read the per-stage summary; every stage must be PASS and the exit 0.
3. Replace this file's status with the real stage results and log path.
