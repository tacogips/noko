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

Locked offline probe binary (`probe-084`, pinned to `turso = "=0.8.4"` with `default-features = false, features = ["pure-rust-crypto"]`, `rusqlite = "=0.43.0"`, `tokio = "=1.54.1"`, `rustix = "=1.1.6"`, `libc = "=0.2.191"` on Rust `1.100.0`, edition `2024`). All five review-verification subcommands exited `0` under `CARGO_TERM_QUIET=true mise exec -- env RUSTC_WRAPPER= cargo run --locked --offline --manifest-path "$PROBE_MANIFEST" -- <subcommand>`:

| Subcommand | Finding / Area | Exit Code | Key Verified Result |
|------------|----------------|-----------|---------------------|
| `nofollow` | `D41-NOFOLLOW` (`NoFollowIo`) | `0` | Rejects direct symlinks (RO/RWExisting/RWCreate+mp_wal), synchronized leaf-to-symlink swap after `symlink_metadata`, `-wal`/`-tshm` sidecar symlinks, and regular-file replacement between `ReadOnly` preflight and writable open (`FILE_REPLACED`), with target/sidecars untouched; passes concurrent multi-process WAL through `NoFollowIo`. |
| `cache-scrub-recovery` | `D41-CACHE-SCRUB` (`BoundIo`) | `0` | Two-stage durable `cache_scrub_state(pending)` + admission WAL finalization verified across all five boundaries: commit-to-scrub `SIGABRT` (`pending=1`), `VACUUM` `pwrite` fault (`pending=1`), Stage A `ckpt1` WAL `truncate` fault (`busy=1, log=-1, ckpt=-1`, `pending=1`), Stage B final `ckpt2` WAL `truncate` fault after `pending=0` commit (`pending=0, wal_before=4152 -> wal_after=0`), and child `SIGABRT` after `pending=0` commit before `ckpt2` (`pending=0, wal_before=4152 -> wal_after=0`); all retries yield `leaked=false`, `wal_len=0`, `integrity=ok`, and intact unrelated live rows. |
| `interrupted-open` | `D41-INTERRUPTED-OPEN` | `0` | Deterministic `SIGABRT` and `pwrite` fault during new-file init leave `user_version=0, tables=0` and retry cleanly; deterministic `-wal` `pread` error and `SIGABRT` during reopen of a `12,392`-byte 50-row uncheckpointed WAL fixture recover all 50 rows cleanly on retry (`integrity=ok`). |
| `attach-host-recovery` | `D41-ATTACH-RECOVERY` (`host.rs:95`) | `0` | Under production `multiprocess_wal=true` + `attach=true`: `RAISE(FAIL)` trigger and pre-commit `SIGABRT` roll back both DBs; WAL commit order is `["orchestrator.sqlite-wal", "bot.sqlite-wal"]`; split crash before `bot.sqlite-wal` `pwrite` (`mid_state=(0,1,"pending","h-midcrash-pwrite")`) and crash before `bot.sqlite-wal` `fsync` (`mid_state=(1,1,"pending","h-midcrash-sync")`) both recover cleanly on next `try_acquire` with `integrity=ok`. |
| `digest-jsonb-size` | `D41-DIGEST-JSONB` (`state.rs`) | `0` | Side-by-side `rusqlite = "=0.43.0"` vs `turso = "=0.8.4"` across 7 ASCII & multibyte UTF-8 (`"あ"`) boundary payloads proves identical `typeof=blob`, exact byte lengths (`100012`..`1200012`), identical `Ok(Object)` / `Ok(empty)` classification, and zero-sidecar single-file `ReadOnly` publication after `wal_checkpoint(TRUNCATE)`. |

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
