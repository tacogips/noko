# Final Review 1.0: Services (`noko-orchestrator`, `noko-knowledge`, `noko-search`, `noko-sandbox`) Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-services-stores-orchestrator`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§3.2 `FR-03`, `FR-04`, `FR-05`; §3.3 `FR-17`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Fix four independent concurrency, security, and data-loss defects across four disjoint service crates:
1. **`FR-03` (`noko-orchestrator`)**: Eliminate AB-BA `flock` deadlock in `DurableMergeIntegrator` by enforcing one global lock hierarchy (`lock_candidates()` ALWAYS before `lock(topic)`).
2. **`FR-04` (`noko-knowledge`)**: Enforce reserved `owner:` topic rejection uniformly in `notes::save`, add `busy_timeout(5s)` + WAL on open, and use `TransactionBehavior::Immediate` for all write transactions.
3. **`FR-05` (`noko-search`)**: Set `busy_timeout(5s)` before `CREATE TABLE` in `Watermark::open`, serialize cross-process `SearchIndex::sync_with_commit` from before reading `applied_seq` through `writer.commit()`, `reader.reload()`, and `watermark.set_many` using ONLY existing dependencies (`noko_fsafe::Root::open_lock_file` + stdlib `try_lock` via `lock_with_deadline`), and use `TransactionBehavior::Immediate` with non-regressing `applied_seq`.
4. **`FR-17` (`noko-sandbox`)**: Add post-exit `projection.revalidate()` drift checks in Apple container `launch.rs` and raise `custody.rs` `container list --all --quiet` `output_limit` from `4096` to `1 MiB`.

### Non-Goals & Guardrails
- Do NOT edit `Cargo.toml` or `Cargo.lock` (strictly NO adding `noko-flock` to `noko-search`).
- Do NOT edit `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Do NOT read `std::env` in library crates. Keep every touched `.rs` file `< 1000` lines.

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-final-review-evidence`
- **Write Paths**:
  - `impl-plans/active/fr10-services-stores-orchestrator.md`
  - `crates/services/noko-orchestrator/src/merge_queue.rs`
  - `crates/services/noko-orchestrator/tests/merge_lock_order.rs`
  - `crates/services/noko-knowledge/src/lib.rs`
  - `crates/services/noko-knowledge/src/distill.rs`
  - `crates/services/noko-knowledge/src/chatlog.rs`
  - `crates/services/noko-knowledge/src/notes.rs`
  - `crates/services/noko-knowledge/tests/chatlog_distill.rs`
  - `crates/services/noko-knowledge/tests/notes.rs`
  - `crates/services/noko-search/src/indexer.rs`
  - `crates/services/noko-search/src/watermark.rs`
  - `crates/services/noko-search/tests/index_sync.rs`
  - `crates/services/noko-sandbox/src/container_run/apple/launch.rs`
  - `crates/services/noko-sandbox/src/container_run/apple/custody.rs`
  - `crates/services/noko-sandbox/tests/apple_container_admission.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-03` | `crates/services/noko-orchestrator/src/merge_queue.rs`, `tests/merge_lock_order.rs` | NOT_STARTED |
| T2 | `FR-04` | `crates/services/noko-knowledge/src/{lib,distill,chatlog,notes}.rs`, `tests/{chatlog_distill,notes}.rs` | NOT_STARTED |
| T3 | `FR-05` | `crates/services/noko-search/src/{indexer,watermark}.rs`, `tests/index_sync.rs` | NOT_STARTED |
| T4 | `FR-17` | `crates/services/noko-sandbox/src/container_run/apple/{launch,custody}.rs`, `tests/apple_container_admission.rs` | NOT_STARTED |

### T1: `noko-orchestrator` Global Lock Hierarchy in `DurableMergeIntegrator`
- **Target**: `crates/services/noko-orchestrator/src/merge_queue.rs:314-615`, new `crates/services/noko-orchestrator/tests/merge_lock_order.rs` (do NOT add tests to `tests/merge_git.rs`, which is already 967 lines and would breach the `< 1000`-line ceiling)
- **Key points & pitfalls**:
  - `prepare_merge` acquires `lock_candidates()` before `lock(topic)`.
  - Update `recover_pending_regression` (:381), `commit_merge` (:475), `abort_merge` (:561), and `cancel_merge` (:606) to acquire `_candidate_lock = self.workspace.lock_candidates()?` **before** `self.workspace.lock(topic)?`.
  - Remove the nested `self.workspace.lock_candidates()?` call inside `finish_regression` (:400) and pass/document the held candidate lock precondition (e.g., `_candidate_lock: &MergeLockGuard` parameter so the compiler enforces lock ownership).
  - Never release and re-acquire `lock_candidates()` while holding `lock(topic)`.
- **Tests (`tests/merge_lock_order.rs` and/or inline `#[cfg(test)]` in `merge_queue.rs`)**:
  - Lock-order-recording `MergeWorkspace` asserting `lock_candidates` is ALWAYS acquired before `lock(topic)` across `prepare_merge`, `recover_pending_regression`, `commit_merge`, `abort_merge`, and `cancel_merge`.
  - Two-thread real `flock` barrier test running concurrent `prepare_merge` and `commit_merge`/`recover_pending_regression` -> completes cleanly with no deadlock.

### T2: `noko-knowledge` `owner:` Guard and SQLite Concurrency
- **Target**: `crates/services/noko-knowledge/src/{lib,distill,chatlog,notes}.rs`, `tests/{chatlog_distill,notes}.rs`
- **Key points & pitfalls**:
  - Move `topic.starts_with("owner:")` rejection into `notes::save` so `upsert_note`, `distill_into_category`, and `archive_chat_log` all enforce it uniformly (returning `Err(KnowledgeError::Invalid(_))`).
  - In `SqliteKnowledgeStore::open`, set `conn.busy_timeout(Duration::from_secs(5))` and `PRAGMA journal_mode = WAL;` **before** `schema::initialize(&conn)`.
  - Replace `DEFERRED` write transactions with `TransactionBehavior::Immediate` across `upsert_note`, `delete_note`, `add_link`, `attach_to_note`, `archive_chat_log`, and `distill`.
- **Tests (`tests/chatlog_distill.rs`, `tests/notes.rs`)**:
  - `distill_into_category` and `archive_chat_log` with `topic = Some("owner:local")` -> `Err(KnowledgeError::Invalid(_))`.
  - Two concurrent `SqliteKnowledgeStore` handles on the same SQLite path executing overlapping `upsert_note` / `distill_into_category` calls -> zero `SQLITE_BUSY` failures, all rows persisted.

### T3: `noko-search` Cross-Process Sync Serialization & Watermark Ordering
- **Target**: `crates/services/noko-search/src/{indexer,watermark}.rs`, `tests/index_sync.rs`
- **Imitate**: Existing `lock_with_deadline` helper in `crates/services/noko-search/src/indexer.rs:314-338`.
- **Key points & pitfalls**:
  - In `Watermark::open` (`watermark.rs:17-18`), call `conn.busy_timeout(Duration::from_secs(5))` **before** `CREATE TABLE IF NOT EXISTS sync_state`.
  - Do NOT use an in-process mutex as a substitute for cross-process locking, and do NOT add any crate dependency. Acquire a cross-process exclusive file lock on `sync.lock` (mode `0o600` inside the index directory via `noko_fsafe::Root::open_lock_file` + `lock_with_deadline`) in `SearchIndex::sync_with_commit` **before** reading `applied_seq` (`indexer.rs:219`) and hold the lock guard through `IndexWriter` creation, document updates, `writer.commit()`, `self.reader.reload()`, and `self.watermark.set_many(...)`.
  - In `Watermark::set_many` (`watermark.rs:65-77`), use `TransactionBehavior::Immediate` and guard updates so `applied_seq` never regresses within the same `(schema_version, analyzer_identity)` (e.g., `WHERE applied_seq < excluded.applied_seq` or explicit monotonic check).
- **Tests (`tests/index_sync.rs`)**:
  - Two concurrent `SearchIndex` handles on the same index directory invoking `sync_from_stores()` / `sync()` concurrently while new writes arrive -> zero `SQLITE_BUSY`, non-regressing `applied_seq`, and all committed items remain searchable.

### T4: `noko-sandbox` Apple Container Post-Exit `revalidate()` & Custody Limit
- **Target**: `crates/services/noko-sandbox/src/container_run/apple/{launch,custody}.rs`, `tests/apple_container_admission.rs`
- **Key points & pitfalls**:
  - At both `launch.rs:465` and `launch.rs:491`, compute `drift |= !unchanged(&mounts) || projection.as_ref().is_some_and(|p| p.revalidate().is_err());`.
  - At `custody.rs:128`, raise `command.output_limit` from `Some(4096)` to `Some(1024 * 1024)` (matching `launch.rs:223`).
- **Tests (`tests/apple_container_admission.rs` / inline unit tests)**:
  - Synthetic launch test mutating projected binary after container exit -> triggers drift / fail-closed error.
  - Custody recovery test with fake `container list --all --quiet` returning `> 4096` bytes -> succeeds and retires stale record without `CustodyBacklog`.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-services-stores-orchestrator.log`:
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-orchestrator --test merge_git --test merge_lock_order -p noko-knowledge --test notes --test chatlog_distill -p noko-search --test index_sync -p noko-sandbox --test apple_container_admission` -> must exit `0`.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-orchestrator -p noko-sandbox --lib` -> must exit `0` (executes inline unit tests in `merge_queue.rs`, `launch.rs`, and `custody.rs` using a single `--lib` flag).
- `mise exec -- rustfmt --edition 2024 --check crates/services/noko-orchestrator/src/merge_queue.rs crates/services/noko-orchestrator/tests/merge_lock_order.rs crates/services/noko-knowledge/src/lib.rs crates/services/noko-knowledge/src/distill.rs crates/services/noko-knowledge/src/chatlog.rs crates/services/noko-knowledge/src/notes.rs crates/services/noko-knowledge/tests/chatlog_distill.rs crates/services/noko-knowledge/tests/notes.rs crates/services/noko-search/src/indexer.rs crates/services/noko-search/src/watermark.rs crates/services/noko-search/tests/index_sync.rs crates/services/noko-sandbox/src/container_run/apple/launch.rs crates/services/noko-sandbox/src/container_run/apple/custody.rs crates/services/noko-sandbox/tests/apple_container_admission.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**: Replaced repeated `--lib` in the library `nextest` command with single `-p noko-orchestrator -p noko-sandbox --lib` and added `--edition 2024` to standalone `rustfmt --check`.
- **Resume**: Rerun the amended verification commands against current source and finalize the plan checklist.

## 5. Completion Criteria

- [x] `T1`..`T4` implemented with red-before/green-after regression tests.
- [x] All touched `.rs` files `< 1000` lines; zero `Cargo.toml`/`Cargo.lock` edits; zero `std::env` in library crates.
- [x] Focused `nextest` and `rustfmt --check` exit `0` and logs recorded under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-10: Implemented T1–T4 and added focused regressions. Red controls for FR-03, FR-04, FR-05 and both FR-17 cases are recorded under `tmp/fr10-noko-1-0-final-review/fr10-services-stores-orchestrator/`. The focused integration run passed 105 tests; corrected library invocation passed 214 tests; corrected Rust 2024 rustfmt invocation passed. The literal library command rejects repeated `--lib` (exit 2), and bare rustfmt defaults to Rust 2015 (exit 1); their corrected invocations and complete logs are retained in the same evidence directory. Formal review and workflow finalization remain downstream.

- 2026-12-10: Added an advancing-feed concurrent sync regression for FR-05. On the shared moving tree, the amended integration gate passed 106 tests, the library gate passed 214 tests (one skipped), and the Rust 2024 rustfmt check passed. Complete logs are retained in the plan-local evidence directory and appended to the required final-review log. Formal review and finalization remain downstream.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.
