# Design References

This directory contains reference materials for system design and implementation.

## External References

| Name | URL | Description |
|------|-----|-------------|
| The Rust Book | https://doc.rust-lang.org/book/ | Official Rust programming language book |
| Rust API Guidelines | https://rust-lang.github.io/api-guidelines/ | Rust API design best practices |
| Rust Design Patterns | https://rust-unofficial.github.io/patterns/ | Common Rust design patterns |
| `ai-usage-gauge` (local read-only) | `/Users/taco/gits/tacogips/ai-usage-gauge/crates/ai-usage-core/src/rate_limits/` | Read-only reference for Claude, Codex, Gemini/Antigravity, Kiro, and Muse subscription rate-limit parsing and error classification |
| Turso (SQLite-compatible embedded DB) | https://github.com/tursodatabase/turso | Upstream Turso repository and SQLite compatibility reference (`COMPAT.md`) for `turso = "=0.8.4"` (`D41`) |

## `D41` Turso Compatibility Probe Evidence (`turso = "=0.8.4"`)

Committed executable probe suite in `crates/foundation/noko-sqlitex/tests/turso_compat/` (30 tests, zero `rusqlite` dependency, with genuine SQLite 3 `3.54.1` fixtures in `testdata/turso_compat/`) pinned to `turso = "=0.8.4"` (`default-features = false, features = ["pure-rust-crypto"]`) on Rust `1.100.0` (edition `2024`). Re-run via `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- env RUSTC_WRAPPER= cargo nextest run --offline -p noko-sqlitex --test turso_compat` (**30 passed, 0 failed, exit `0`**):

| Module | Matrix Rows | Key Verified Result |
|--------|-------------|---------------------|
| `wal_and_recovery` | Rows 1–4 | WAL default, `PRAGMA synchronous` (`FULL`/`NORMAL`), child `abort()` uncommitted rollback and 50-row uncheckpointed WAL recovery, interrupted new-file init (`abort()`/`pwrite` fault) and interrupted WAL reopen (`pread` fault/`abort()`), and `PRAGMA journal_mode = DELETE` staying `wal` with `wal_checkpoint(TRUNCATE)` zeroing `-wal`. |
| `multiprocess_and_readonly` | Rows 5–8 | Default exclusive OS lock across processes, `experimental_multiprocess_wal` contention/busy timeout/abort recovery/cross-process DDL `maybe_reparse_schema`, `-tshm` sidecar naming, `NoFollowIo` symlink/TOCTOU/sidecar/inode-replacement rejection, reproduction of the run-1 `-tshm` `wal lock` (`EBADF`) limitation on read-only fds, non-mutating read-only inspection of uncheckpointed multiprocess WALs (live concurrent writer via pure-RAM `MemoryReadSnapshot` AND quiescent `0500` dir), and fail-closed corrupt `-wal` header guard. |
| `readonly_races_and_paths` | Row 8 (`D41-RO-WAL`, `D41-SNAPSHOT-PAYLOAD-LIFETIME`, `D41-MEMORY-SNAPSHOT-IDENTITY`, `D41-SNAPSHOT-ALLOCATION-FAILURE`, `D41-NATIVE-PATH`) | Synchronized multiprocess live checkpoint/WAL-reset race AND absent/empty -> present WAL appearance race (retriable race detection with fixed 64 KiB bounded-scratch second pass, exact committed rows, uncommitted exclusion, zero reader-side writes/sidecars), subprocess snapshot payload-lifetime probe (`readonly_memory_snapshot_leaves_zero_disk_copy_on_hold_and_abort`), overlapping-snapshot isolation probe (`readonly_memory_snapshots_isolate_overlapping_sources_and_generations` via `Database::do_open` + monotonic `snapshot_id`/`FileId`), recoverable allocation-refusal probe (`readonly_memory_snapshot_allocation_refusal_is_recoverable`), plus lossless injective ASCII logical-key <-> native `OsString` path & `-wal` sidecar resolution. |
| `scrub_and_attach` | Rows 10, 17 | `PRAGMA secure_delete = ON` no-op confirmation, two-stage durable `cache_scrub_state` + exclusive `VACUUM; wal_checkpoint(TRUNCATE)` recovery across all 5 fault boundaries (`abort` before `VACUUM`, `VACUUM` `pwrite` fault, Stage A `ckpt1` `truncate` fault, Stage B `ckpt2` `truncate` fault, post-`pending=0`-commit `abort`), and `ATTACH`/`DETACH` `BotHostLease::try_acquire` trigger rollback, pre-commit `abort`, deterministic WAL commit order (`orchestrator.sqlite-wal` then `bot.sqlite-wal`), and mid-commit split-crash restart recovery. |
| `features_and_gaps` | Rows 9, 11–16, 18–21 | Genuine SQLite 3 `DELETE` and uncheckpointed `WAL` fixture reads (`testdata/turso_compat/`), table triggers vs unsupported `INSTEAD OF`, `STRICT` and greenfield rowid `workflows` DDL vs `WITHOUT ROWID` index gap, generated columns (`STORED` unsupported), JSON/JSONB functions & `x/read` multibyte `STATE_BYTES` byte-length parity, stored-NFC column replacement & admission check, inherent-method-shadowing API absence probe for `update_hook`/`commit_hook`/`set_authorizer` on both `turso::core::Connection` and `turso::Connection`, `VACUUM`/`VACUUM INTO`/`auto_vacuum` (`INCREMENTAL` fails, `FULL` unshrunk)/`locking_mode`, discriminating interruption probe (`Statement::run_with_row_callback` -> `Interrupt`, `Statement::step` -> `StepResult::Interrupt`, `Statement::run_collect_rows` & `run_ignore_rows` -> `LimboError::Busy`, idle `interrupt()` no-op, custom busy handler), sync `Send + Sync` `turso::core` + safe `BoundIo` (`MemoryIO` temp files), and `SAVEPOINT`/`RETURNING`/empty `BLOB`/table-valued pragmas/seed materialization. |

## Reference Documents

Reference documents should be organized by topic:

```
references/
├── README.md              # This index file
├── rust/                  # Rust patterns and practices
└── <topic>/               # Other topic-specific references
```

## Adding References

When adding new reference materials:

1. Create a topic directory if it does not exist
2. Add reference documents with clear naming
3. Update this README.md with the reference entry
