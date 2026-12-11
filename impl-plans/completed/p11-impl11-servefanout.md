# Serve External Fanout Implementation Plan

**Status**: Completed  
**Design Reference**: [External fanout](../../design-docs/specs/design-workflow-runner.md#fanout), `target/IMPL-07/p7-decisions.md` D-P11-IMPL11, and `target/IMPL-07/evidence/P11-IMPL11-DESIGN/`  
**Created**: 2026-12-04  
**Last Updated**: 2026-12-11

## Tasks

| Task | Deliverables | Completion criteria |
| --- | --- | --- |
| Principal-bound execution | Composition and GraphQL launch | Preflight all reachable external callees before admission, bind resolver to request principal, and wrap instance runs |
| Coverage | GraphQL and CLI integration tests | Owner success, foreign denial, nested pins, resume drift, authenticated live serve |
| Parity | Serve GraphQL fixture and difference overlay | Run the requested case against the prebuilt reference |
| Verification | Evidence logs | Required tests, lint, formatting, architecture, parity, and size checks complete |

## Completion Criteria (reconciled from the task table, 2026-12-11)

- [x] Principal-bound execution: preflight reachable external callees before admission, bind resolver to the request principal, wrap instance runs. (evidence: `with_external_callee_preflight` crates/services/noko-graphql/src/execution/launch.rs:227; test `external_fanout_preflight_receives_principal_and_rejects_before_driver` (crates/services/noko-graphql/tests/execution_external_fanout.rs:83); `external_callee_prepares_drivers_for_nested_chain` (src/composition/execution/tests/external_callee_tests.rs:550))
- [x] Coverage: owner success, foreign denial, nested pins, resume drift, authenticated live serve. (evidence: tests/cli_serve_external_fanout.rs `cli_serve_external_fanout_launches_with_authenticated_token`, `cli_serve_external_fanout_nested_pins`; src/composition/execution_factory_fanout_tests.rs `execution_factory_external_callee_resume_fences_drift` now un-ignored and runs the unchanged control plus drift (P11-E5F-CORE external-route recording); Rust integration tests accepted as 1.0 evidence for DIFF-IMPL11-SERVEFANOUT by D-P11-BUCKET-A-RULINGS)
- [x] Parity: run the requested case against the reference. (evidence: feat-impl11-servefanout-graphql-launch executed in parity run 1796899154136421000-47328 (target/IMPL-07/evidence/P11-E6-SIGNOFF/parity-run-macos-3.log); project-scope host-owner-only difference ratified as DIFF-0049 / DIFF-P11-FINAL-FANOUT-SCOPE under the D-P11-NESTED addendum REVISED (14:30))
- [x] Verification: required tests, lint, formatting, architecture, parity and size checks complete. (evidence: D-FINAL-HEAD-NEXTEST 8827/8827 (target/IMPL-07/evidence/FINAL-HEAD/nextest-workspace.log, EXIT_STATUS=0) plus the final fmt/clippy/archtest/lake gates)

## Progress Log

### Session: 2026-12-04

Implementation and verification in progress.

Principal-aware wrapper construction and unauthorized preflight error mapping are
in place. The rerun guard remains because pinned-callee reproduction is not
established. Serve admission and recovery still need a request-scoped preflight
hook and witness-preserving resolver propagation; project-origin ownership has
no trusted principal binding. The CLI and parity fixtures are provisional;
GraphQL authorization, nested-pin, and resume-drift integration coverage remains
outstanding. Verification evidence is under
`target/IMPL-07/evidence/P11-IMPL11-SERVEFANOUT/`.

### Repair round: 2026-12-04

Added request-scoped launch and recovery preflight, shared prepared nested drivers,
and CLI fixtures with explicitly provisioned user-scope owners. Project-scope
serve ownership remains fail closed. GraphQL preflight rejection passed its
filtered test, but actual owner success, nested execution, and resume drift still
require passing end-to-end evidence. The shared-tree `bots.rs` compilation error
blocks the Noko tests and release parity build. The difference overlay remains
proposed until a successful parity run establishes the replacement contract.

The local `instance run` path uses the local-owner wrapper, appropriate for its
locally trusted CLI caller. GraphQL instance launches use the same request-bound
preflight as other launches. Serve preflight currently builds callees with empty
actions and no sandbox policy or scenario path; these inputs can differ from a
local build and need alignment before claiming equivalent execution semantics.
The real catalog end-to-end cases are placed in the CLI integration test because
the composition resolver is not exposed to the GraphQL service test crate.

### Review repair: 2026-12-04

The CLI fixture now applies private permissions to its synthetic tree; the
subsequent run was blocked by a concurrent compilation error, so the correction
and the owner, foreign, and nested cases remain unverified. The existing local
interrupted-run drift test does not cover GraphQL recovery. Parity retains
DIFF-0049: its static fixture cannot pre-provision the owner binding keyed by a
temporary absolute path. The inferred rejection expectation is not a recorded
parity result. See `target/IMPL-07/evidence/P11-IMPL11-SERVEFANOUT/`.

### Latest review repair: 2026-12-04

The live serve CLI owner launch and foreign-principal denial pass with a
provisioned user-scope owner and a witnessed projection route. The nested
case still returns EXECUTION_FAILED; the resume reproduction cannot reach the
drift fence because API-key principals fail the locally trusted session-control
check. Both reproductions are ignored with reasons and remain incomplete. The
preflight and serve factory now share the same action list; the serve factory
has no sandbox policy or scenario input, and callee driver equivalence remains
unverified. See the evidence directory for complete logs.

### Review repair: nested dispatch and recovery control

The real serve cases are mapped as follows: owner success and foreign denial in
`cli_serve_external_fanout_launches_with_authenticated_token`, nested pins in
`cli_serve_external_fanout_nested_pins`, and the recovery regression in
`execution_factory_external_callee_resume_fences_drift`. The nested fixture now
uses the fanout item path and passed with both pin levels checked. The recovery
regression remains ignored: a process-restart test reached the real preflight,
but its unchanged-callee positive control also returned session unavailable.
Consequently the rejection cannot yet be attributed to drift. See
`drift-staged-control.log` in the evidence directory.

The parity fixture now runs from the secured fixture home. A diagnostic run
with a synthetic runner home and restrictive umask produced a mismatch and
confirmed the Noko denial expectation. DIFF-0049 remains open pending the
project-owner binding decision. The final release build passed; the final parity
run recorded a mismatch (Noko's expected authorization denial versus Riela's
failed workflow status), with no inconclusive case. See
`repair-final-parity-build.log` and `repair-final-parity-run.log`.

### Review follow-up: parity and service coverage

The real owner, foreign-principal, and nested-pin cases are intentionally
covered by the live Noko CLI integration test; the GraphQL service test uses a
fake preflight and only checks admission ordering. The parity overlay names
the case, but its comparison uses `equivalent`, not the runner's `deferred`
rule, so the observed result is a raw mismatch. The overlay's decision reference
is proposed, not an architect ruling. DIFF-0049 remains open.

The recovery regression remains ignored: the unchanged-callee control has not
completed successfully. Further diagnosis encountered concurrent compilation
errors in `src/commands/send.rs` (see `diagnose-resume4.log`). The staged
projection recovery change and test fixture need review and a passing control
before drift fencing can be claimed. The live-serve authorization test now uses
equal key scopes and checks that a denied request creates no persisted rows.

### Continuation: 2026-12-04

The unchanged-callee provider recovery control was run without its ignore and
reached the runner, where it failed with `Store(InvocationConflict)`. Diagnostic
tracing isolated the conflict to direct-route history validation for a running
external child. The regression remains ignored with this specific reason; neither
recovery nor drift fencing is established. A pre-existing recursive debugging
helper in the GraphQL recovery module was removed mechanically.

The D-P11-NESTED project-grant ruling cannot be enforced using the current
principal and API-key records: they do not carry a project grant or project
identity. The resolver remains fail closed. Project-grant provisioning and
transport need changes beyond this slice's production write set. DIFF-0049
remains open until authorized parity passes. See
`target/IMPL-07/evidence/P11-IMPL11-SERVEFANOUT2/e5-mismatches.md` and the
verification logs in that directory.

Final continuation verification: the fresh parity run
`target/parity/runs/1796361768235135000-84515` reports a mismatch and
`external_callee_unauthorized`; DIFF-0049 remains open. GraphQL fanout tests,
strict clippy, package formatting, architecture tests, and touched-file size
checks passed. The filtered Noko tests failed on the native-state lifecycle test,
and Hakari verification reported workspace feature unification discrepancies.
Complete command logs and exit statuses are in the continuation evidence directory.

### Session: 2026-12-11 (bookkeeping reconciliation)

Added a reconciled completion-criteria list derived from the task table. DONE 4, SUPERSEDED 0, DEFERRED-1.1 0, OPEN 0. Per-project principal grants remain a future feature (D-P11-NESTED addendum REVISED), not a criterion of this plan. The earlier ignored recovery regression and concurrent-build blockers are superseded by the un-ignored test and the final gates. Status set to Completed.
