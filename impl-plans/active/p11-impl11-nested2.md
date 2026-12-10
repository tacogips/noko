# Nested External Execution Implementation Plan

**Status**: In Progress  
**Design Reference**: [External fanout](../../design-docs/specs/design-workflow-runner.md#fanout) and `target/IMPL-07/p7-decisions.md`, D-P11-IMPL11 and D-P11-NESTED  
**Created**: 2026-12-04  
**Last Updated**: 2026-12-04

The architect decisions extend the original depth-one design to nested dispatch. Preserve admission and drift fencing at every level and fail closed on cycles and depth overflow.

## Tasks

| Task | Deliverables | Completion criteria |
| --- | --- | --- |
| Nested execution | Runner, session and dispatch paths | Persist and resume pin chains; verify depth two and three, drift, cycle and depth limits |
| Visibility | External callee composition | Authenticated principals see only their own user entries regardless of local trust |
| Parity | Nested fixtures and difference overlay | Two-level case passes; cycle records the ratified fail-fast difference |
| Verification | Evidence logs | Requested tests, lint, formatting, architecture, parity and size checks complete |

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
