# Nested External Execution Implementation Plan

**Status**: Completed  
**Design Reference**: [External fanout](../../design-docs/specs/design-workflow-runner.md#fanout) and `target/IMPL-07/p7-decisions.md`, D-P11-IMPL11 and D-P11-NESTED  
**Created**: 2026-12-04  
**Last Updated**: 2026-12-11

The architect decisions extend the original depth-one design to nested dispatch. Preserve admission and drift fencing at every level and fail closed on cycles and depth overflow.

## Tasks

| Task | Deliverables | Completion criteria |
| --- | --- | --- |
| Nested execution | Runner, session and dispatch paths | Persist and resume pin chains; verify depth two and three, drift, cycle and depth limits |
| Visibility | External callee composition | Authenticated principals see only their own user entries regardless of local trust |
| Parity | Nested fixtures and difference overlay | Two-level case passes; cycle records the ratified fail-fast difference |
| Verification | Evidence logs | Requested tests, lint, formatting, architecture, parity and size checks complete |

## Completion Criteria (reconciled from the task table, 2026-12-11)

- [x] Nested execution: persist and resume pin chains; depth two and three, drift, cycle and depth limits verified. (evidence: crates/core/noko-runner/tests/fanout_external_nested.rs `external_nested_two_and_three_levels_execute_and_persist_pin_chains`, `external_nested_drift_after_reopen_fences_pending_invocation`, `external_cycle_and_depth_overflow_are_rejected_before_branch_effects`; P11-E5F-IMPL11 items.md 'Nested cycle/depth FIXED+TEST')
- [x] Visibility: authenticated principals see only their own user entries regardless of local trust. (evidence: src/composition/execution/tests/external_callee_tests.rs `external_callee_user_scope_visibility_requires_matching_owner`, `external_callee_rejects_hidden_entry_and_allows_its_untrusted_owner`; D-P11-NESTED #1)
- [x] Parity: two-level case passes; cycle records the ratified fail-fast difference. (evidence: feat-impl11-nested-two-level and feat-impl11-nested-user-scope-callee Pass in parity run 1796899154136421000-47328 (target/IMPL-07/evidence/P11-E6-SIGNOFF/parity-run-macos-3.log); feat-impl11-nested-cycle recorded as DIFF-IMPL11-NESTED-CYCLE (testdata/parity/differences/impl11-nested.toml, D-P11-NESTED #2) and DIFF-P11-FINAL-CYCLE)
- [x] Verification: requested tests, lint, formatting, architecture, parity and size checks complete. (evidence: D-FINAL-HEAD-NEXTEST 8827/8827 (target/IMPL-07/evidence/FINAL-HEAD/nextest-workspace.log, EXIT_STATUS=0) plus the final fmt/clippy/archtest/lake gates)

## Progress Log

### Session: 2026-12-04

User-scope visibility now follows authenticated owner identity. Runner chain
metadata and validation are prepared, but nested execution remains fail-closed:
SQLite local-wave publication does not advance its journal entries to Delivered,
which parent settlement requires. An atomic store change outside this slice's
authorized write set is needed. Depth-two and depth-three execution, restart,
and nested drift remain incomplete. The cycle difference is recorded in an
overlay; the reference timeout also prevents an end-to-end parity comparison.
Verification evidence is under `target/IMPL-07/evidence/P11-IMPL11-NESTED2/`.

### Session: 2026-12-04 (NESTED3)

Nested admission now allows valid chains, and SQLite publishes local-wave journal
entries atomically as delivered. Depth-two and depth-three reopen/resume and
nested drift tests pass; cycle and depth limits remain covered. The requested
runner, external-callee, architecture, clippy and formatting checks pass.
Parity verification and the reference cycle timeout remain under review; see
`target/IMPL-07/evidence/P11-IMPL11-NESTED3/` for evidence.

Composition now prepares descendant callee drivers through the depth limit.
The standard two-level parity run has successful workflow exits for both
products but remains inconclusive because the real-home canary changed during
concurrent work. The cycle verdict is also inconclusive. See the NESTED3
parity logs and mismatch evidence for details.

### Session: 2026-12-11 (bookkeeping reconciliation)

Added a reconciled completion-criteria list derived from the task table. DONE 4, SUPERSEDED 0, DEFERRED-1.1 0, OPEN 0. The real-home canary inconclusive verdicts recorded above are superseded by the E6 parity run. Status set to Completed.
