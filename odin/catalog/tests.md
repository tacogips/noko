# Catalog test-stage status

## Latest test-stage attempt

The coordinator's `ready-catalog-consumer-verify` step reported
`PASS catalog-consumer-verify` with no missing items. That is the only new
evidence in this attempt. The worker's own foreground `odin test odin/catalog`
run was refused by the sandbox (approval required), so no package test,
replay or `check.py` result was produced here. No source or test changes
were made in this attempt. Everything listed as open below stays open until
the coordinator's authoritative package, full-suite and review gates pass.

## Retained restore trace retry

The foreground replay build for `.raven/traces.5955094347/240.itf.json`
exited 1: the linker was denied permission to create its binary under
`.raven`. The complete log is `$TMPDIR/catalog-replay-stage.gx82jgd1`.
The trace was not replayed and this is not a passing check. The coordinator
must rerun it and the authoritative package and full-suite gates. The
previously documented differential, transaction allocation, mutation controls,
RC1/RC5 recovery, RC4/RC6 provenance, CLI, GraphQL and restart coverage remain
open; no journey or replacement is closed.

## Candidate allocation increment

The production `compile_candidate` now has a baseline and a failure at each
allocation observed in that baseline. Each injected failure must return no
plan, report the compiler's `Out_Of_Memory` diagnostic and leave no live
allocations. Its catalog error is currently `Invalid_Input`; this test records
that behavior and does not establish rollback of an `apply` transaction or
correct propagation of allocation failure through the public API.

Focused foreground package runs, both with `-vet`, bad-memory checks and one
test thread, completed 37 tests each: `-o:none` exited 0 (seed
434389134120405, complete log `$TMPDIR/catalog-candidate.9KpB4Z56`), and
`-o:speed` exited 0 (seed 434429108090369, complete log
`$TMPDIR/catalog-candidate-opt.YITmjxZw`). These are package tests in the
worker, not the coordinator's authoritative gates. The prior coordinator log
`.raven/noko-catalog-check.log` ended with an unused `core:os` import; the
ordinary build now references that import and both focused runs compile.
The authoritative checks must be rerun by the coordinator.

The candidate-only sweep does not satisfy the requested transaction-wide
allocation sweep, Lean/Odin differential, pristine-mutant-restored controls,
fresh-process crash cuts, CLI or GraphQL consumer verification. `check.py`
does not yet implement all of those requirements. The previously reviewed
source mappings, replacement IDs, fixtures, P6 corrections, issue and
recovery dispositions in `design-review.md` remain open; no journey or
exclusion is closed by these package runs.

Acceptance remains open. The reviewed head invariant requires an edit against a
stale snapshot to fail after another edit advances the sequence. The production
`decide` operation is exercised by `winning_edit_rejects_stale_competitor`.

`MISE_OFFLINE=1 mise exec -- odin test odin/catalog` exited 0: 36 tests.
The complete foreground log is `$TMPDIR/catalog-test.3S3WGi4g`; this is a
package test, not the coordinator's authoritative verification.

The approved design and review contain the source mappings, replacement IDs,
consumer assignments and remaining outcomes. RC1/RC5 require fresh-process
reservation and commit recovery; RC4/RC6 require pinned execution and retained
provenance. CLI, GraphQL and restart consumer tests remain pending. P6's
historical server line 830 and corrections 841–845, 853–856, 903–905 and
969–971 remain open as described in the design. No journey is closed.

The existing check.py does not yet run the required Lean/Odin differential,
allocation-failure sweep, or pristine-mutant-restored controls. The coordinator's
package and full-suite command gates and independent review remain required.

## Focused test-stage retry

`MISE_OFFLINE=1 mise exec -- odin test odin/catalog -vet -thread-count:1`
exited 0 with 37 tests passing; complete foreground log:
`$TMPDIR/catalog-test-stage.D3zunVvP`. The runner reported 10 test threads;
this command does not establish a single-threaded run. This is a package test,
not the coordinator's authoritative gate.

Direct replay of the previously failing trace could not run: the recorded
`.raven/runner.0699507183/runner_replay` executable is absent. The command
exited 127; complete log: `$TMPDIR/catalog-replay.dwNn0Lmb`. The trace has not
been verified against the changed model. The differential, transaction-wide
allocation, mutant controls and consumer coverage remain open, as do the
coordinator's package, full-suite and independent review gates.

## Optimized package retry

The focused foreground command `MISE_OFFLINE=1 mise exec -- odin test
odin/catalog -vet -o:speed -define:ODIN_TEST_FAIL_ON_BAD_MEMORY=true
-define:ODIN_TEST_THREADS=1` exited 0 with 37 tests passing, one test thread,
and memory tracking enabled (seed 436689440191671). The complete log is
`$TMPDIR/catalog-test-worker.r62VzPkC`. This is package evidence only; the
retained restore trace, transaction allocation sweep, Lean/Odin differential,
mutation controls, crash and restart, CLI and GraphQL consumers, authoritative
package and full-suite gates, and independent review remain pending. RC1/RC5,
RC4/RC6, P6 and the replacement outcomes recorded above remain open.
