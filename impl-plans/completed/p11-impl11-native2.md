# Native execution state lifecycle repair

**Status**: Completed
Deferred to 1.1: native restart reattachment of preserved state directories and the production-path restart/suspend lifecycle tests (D-P11-IMPL11-CARRY, accepted in D-P11-IMPL11-ACCEPT); the native parity fixtures needing a provisioned container engine (DIFF-P11-FINAL-NATIVE-FIXTURE, Bucket C under D-OWNER-1.0-RESOLUTIONS item 4).
**Design Reference**: `target/IMPL-07/evidence/P11-IMPL11-DESIGN/impl11-design.json`; `target/IMPL-07/p7-decisions.md#D-P11-IMPL11`
**Created**: 2026-12-04
**Last Updated**: 2026-12-11

## Scope and tasks

| Task | Deliverables | Dependencies | Status |
| --- | --- | --- | --- |
| Production lifecycle | Per-execution state leases, owner markers, safe orphan sweep | Existing adapter lease | Completed |
| Lifecycle verification | Real terminal, suspend/resume, shutdown and orphan tests | Production lifecycle | Adapter/serve tests done; restart reattach deferred to 1.1 |
| Parity | Trusted engine fixture and collision/cleanup cases | Harness support | Executed; Bucket C disposition |
| Checks | Focused tests, clippy, format, architecture, parity and line counts | Implementation | Completed |

## Completion criteria

- [x] Production uses a lease per execution and reclaims abandoned state safely. (evidence: `enable_execution_state` wired in src/composition/native_nodes.rs:63,426, src/composition/execution/build.rs:688, src/composition/execution_factory.rs:537, crates/services/noko-server/src/builtin_execution/native_host.rs:302, create_register_run production.rs:223 / generator.rs:71 (D-THROUGHPUT rule 3, NATIVE root-cause fix); startup sweep src/composition/serve/application.rs:287 over `sweep_native_state` (noko-adapter state_directory.rs:91); tests `native_state_serve_startup_sweep_uses_sqlite_session_status`, `native_sweep_preserves_live_suspended_and_reclaims_abandoned_suspended`)
- [ ] Real lifecycle and parity cases exercise required behavior. (deferred to 1.1: D-P11-IMPL11-CARRY / D-P11-IMPL11-ACCEPT (native restart reattachment and production-path lifecycle tests, design note in target/IMPL-07/evidence/P11-E5F-IMPL11/items.md) and D-OWNER-1.0-RESOLUTIONS item 4 (DIFF-P11-FINAL-NATIVE-FIXTURE; both native cases Mismatch without an engine in parity run 1796899154136421000-47328 (target/IMPL-07/evidence/P11-E6-SIGNOFF/parity-run-macos-3.log)); adapter lifecycle tests in crates/services/noko-adapter/tests/native_lifecycle.rs pass)
- [x] Required checks pass with complete evidence logs. (evidence: D-FINAL-HEAD-NEXTEST 8827/8827 (target/IMPL-07/evidence/FINAL-HEAD/nextest-workspace.log, EXIT_STATUS=0) plus the final fmt/clippy/archtest/lake gates)

## Progress log

### Session: 2026-12-04

Review identified missing production lease integration, lifecycle coverage and parity evidence. Repair work is in progress; existing changes from other slices are preserved.

The orphan sweep now skips store lookup errors. A SQLite-backed test exercises crashed lease owners for live, terminal and unknown sessions. Production lifecycle wiring remains open: durable terminal observers and resume-time lease reuse require coordination with concurrently modified runner and GraphQL execution paths. Parity fixture provisioning and filesystem assertions remain open; the current macOS harness cannot admit a trusted engine under its temporary root. Focused checks are recorded under `target/IMPL-07/evidence/P11-IMPL11-NATIVE2/`.

Focused native tests, package clippy, package formatting, architecture tests and the listed Rust file line counts passed. Both parity commands exited 1: the collision case was inconclusive after a home canary change, and the cleanup build failed on a concurrent unresolved dependency reference. Expanded all-targets clippy failed in a concurrently modified mesh test.

Latest repair: the sweep documents lock-before-marker publication, skips per-entry and removal errors, and conservatively retains unmarked legacy directories because their owners cannot be identified safely. Both parity scenarios select a container runtime, and the cleanup scenario records before-and-after snapshots; these are not yet cleanup assertions. Production lease integration remains open: terminal notification across execution paths, sandbox and broker policy rebinding, and safe suspended-owner lock handling must be designed together. The parity harness still needs trusted engine provisioning and a filesystem comparison. Verification results are recorded separately in the evidence directory.

Follow-up: a synthetic engine source and parity harness changes for directory snapshots and filesystem comparison were added. Secure installation and end-to-end validation remain open; the harness edits are outside the slice's original write set and require CLOSE coordination.

Latest review repair: moved orphan sweeping to serve startup and prepared adapter broker calls for explicit host and policy arguments. The parity harness now provisions a synthetic engine and isolated profile, pending end-to-end verification. Production lease creation, durable session lifecycle callbacks, and real lifecycle coverage remain open. Mechanical adapter broker and parity harness changes outside the write set require CLOSE coordination.

Verification update: focused native nextest, strict all-target clippy and architecture checks passed. Final package format check reports a concurrent change in `src/composition/serve.rs`. Both parity attempts timed out before execution on the shared release build. The mock engine now uses a private per-case directory under `target`; admission and the parity assertions remain unverified. See `verification-round5-*.log` and `parity-*-round5*.log` in the evidence directory for exact commands and exit statuses.

Repair continuation: extracted the production serve-startup sweep predicate and added a SQLite-backed test for terminal, unknown, running and suspended owners. Native per-execution lease wiring remains open: native binding precedes session allocation and durable session-aware terminal and resume hooks are missing. A suspended session cannot be reclaimed safely while also guaranteeing preservation of live sessions without an abandonment signal. The native parity fixture now uses a private target-backed home and the required libexec layout. Both collision workflows completed successfully, but the parity verdict was inconclusive due to a changed real-home canary; the cleanup rerun was blocked by concurrent mesh compilation errors. See the repair and round-7 evidence logs for exit statuses. Parity harness changes outside the write set need CLOSE coordination.

Repair continuation: the adapter lifecycle sweep test now deletes a persisted suspended SQLite session before asserting reclamation, while retaining a live suspended session. This establishes deletion as an abandonment signal but does not replace the missing production-path lifecycle test. Production integration remains blocked on session-scoped lifecycle notification across launch, resume, recovery and fanout; native step completion is too early to release state. The Riela runtime itself changes the real-home SQLite canary concurrently with parity execution, so the canary failure must be isolated without masking actual home writes.

Verification for this continuation: adapter/server native nextest passed 33 tests, architecture tests passed 28 tests, and package formatting passed. Noko nextest and all-target clippy failed on concurrent orchestrator/bot compilation errors. The collision parity matrix passed both contracts, but its log lacks a final exit status; collision and cleanup reruns failed during concurrent builds. See `verification-repair8-*.log` and `parity-*-rerun.log` for complete recorded statuses. The line-count check covers selected files only.

Repair continuation: the SQLite serve sweep test now covers deletion as an abandonment signal for a suspended session and preservation of a live session, using synthetic markers. Production lease integration and real lifecycle coverage remain open: session IDs become available at native execution, but durable terminal notifications, resume-time reacquisition and lock release require integration across execution and recovery paths. Both parity repair9 runs failed before execution on concurrent bot composition compilation errors; see the parity-collision-repair9.log and parity-cleanup-repair9.log evidence. The fixture and cleanup snapshot comparator exist but are not verified end to end.

Repair9 verification: package formatting passed; Noko nextest failed on concurrent send.rs compile errors, adapter/server nextest was interrupted during Cargo lock contention, strict clippy timed out, and archtest failed on a concurrent oversized mesh test. Logs and parity failures are mirrored in both requested evidence directories. The current turn's touched Rust test is 72 lines; the slice-wide line-count check remains outstanding.

Repair10: the SQLite sweep test creates marked leases through the adapter factory in child processes and simulates crashed owners, including a deleted suspended session. It still does not cover production composition lease creation or real execution lifecycle transitions. Production wiring remains open; session-scoped reuse, execution-time path rebinding and durable terminal notifications need integration. Adapter/server native tests passed; focused Noko tests and strict clippy were blocked by concurrent compilation errors in send.rs and bots.rs. Both parity runs failed during the Noko build. See `verification-repair10-*` and `parity-*-repair10.log` for exact commands and statuses. Changes to GraphQL, adapter exports and broker, parity tooling, and this plan require CLOSE coordination.

Repair11: production now allocates owner-marked leases lazily per session at native execution and rebinds sandbox and broker paths. Persisted terminal callbacks cover GraphQL launch, rerun, recovery and claimed Work. Fanout/nested lifecycle coverage and the real production lifecycle tests remain incomplete. A deleted suspended session remains locked while its owning process is alive; startup sweeping can reclaim it only after that owner exits. The parity cases remain blocked before execution by concurrent compilation errors. GraphQL callback and factory edits are outside the slice write set and require CLOSE coordination.

Repair11 verification: adapter/server native nextest passed 34 tests, package formatting passed, and archtest passed 28 tests. Focused Noko nextest and strict clippy failed on concurrent type errors in send.rs and bots.rs. Both parity runs failed at build on the same errors. The logs include exit statuses in both evidence directories; wc-repair11.log covers the listed slice Rust files, and work_execution.rs has 367 lines.

### Session: 2026-12-11 (bookkeeping reconciliation)

Reconciled against code, tests and decision records. DONE 2, SUPERSEDED 0, DEFERRED-1.1 1, OPEN 0. The repeated concurrent-build blockers recorded above are superseded by the final clean-tree gates. Status set to Completed.
