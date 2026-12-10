# Durable Event Deduplication Implementation Plan

**Status**: In Progress  
**Design Reference**: `target/IMPL-07/evidence/P11-IMPL11-DESIGN/impl11-design.json`; `target/IMPL-07/p7-decisions.md#D-P11-IMPL11`  
**Created**: 2026-12-04  
**Last Updated**: 2026-12-04

Persist a bounded seen set for chat and webhooky, recover from receipts and corruption, and cover restart behavior. Network APIs remain mocked; other event sources are out of scope.

## Modules and Tasks

| Task | Deliverables | Status | Dependencies |
|---|---|---|---|
| Store and integration | `noko-events/src/dedupe.rs`, `lib.rs`, `sources/chat.rs`, `sources/webhooky.rs` | Completed | Existing cursor and receipt APIs |
| Tests | `noko-events/tests/dedupe_restart.rs` | Completed | Store and source integration |
| Parity | `testdata/parity/features/impl11-dedupe/`, expected output and overlay | In Progress | Harness |
| Verification | Evidence logs and line limits | Pending | All changes |

## Completion Criteria

- [x] Bounded durable dedupe, read-only handling and receipt recovery implemented.
- [x] Restart, eviction, read-only and corruption tests pass.
- [ ] Restart parity case executed and differences recorded.
- [ ] Required checks complete and logged.

## Progress Log

### Session: 2026-12-04

Implemented the store, source wiring and restart tests. Focused tests, clippy, format, architecture, line limits and hakari pass; parity returned inconclusive because both daemons exited before readiness. The parity fixture exercises CLI webhook emits, not the chat or webhooky sources.

Parity run `1796381598364565000-860` exited 1: the fixture uses an unsupported Noko `--host` option, and Riela exited before readiness. Source-specific parity and persistent compaction across restart remain unverified. See `target/IMPL-07/evidence/P11-IMPL11-DEDUPE/e5-mismatches.md`.

### Review repair: 2026-12-04

Added coverage for persistent eviction and compaction across reopening and for absence of a dedupe file in read-only mode; restored webhooky read-only in-memory suppression. The CLI parity fixture uses bounded serve processes and explicitly records that CLI emits bypass source dedupe. Multiple processes must not serve the same source concurrently: compaction uses an atomic replacement without a stable cross-process lock and reload protocol. A writable webhooky receipt-append failure can result in redispatch on retry.

Fresh release parity run reached both emits and reports a mismatch at `/steps/1/events`; the overlay and mismatch report record the observed output difference and the source-coverage limitation. The runnable CLI scenario does not prove a live-source restart.

### Review repair: receipt failure and parity diagnosis

Webhooky persists the settled key before returning a receipt append error; a regression test verifies suppression in the same process and after reopen. The parity overlay no longer accepts the observed failure as an intended difference. Riela reports the second CLI emit as a duplicate; Noko generates a fresh ID and dispatches again. The mismatch and remaining recovery/concurrency limitations are documented in the evidence report. Verification and refreshed parity are in progress.

Repair verification completed: 18 focused tests, clippy, package formatting, architecture, Hakari and line limits pass. Refreshed parity run `1796385363911275000-53407` reports a product mismatch; parity remains open. See the mismatch report and complete `parity-repair-final.log`.
