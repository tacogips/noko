# IMPL-03B-CONT Wave 2: S3 POSIX Backend & Safe `rustix::fs` Durability Seam

**Plan ID**: `p3b-11b-s3-backend-posix`
**Status**: In Progress
**Parent Plan**: `impl-plans/active/p3b-11-plugin-s3.md`
**Depends On**: `["p3b-11a-s3-domain-security"]`
**Design Reference**: `design-docs/specs/design-plugins-social-web-apple.md` (§1.4 `IMPL-03B-DR-04`, §5.1, §8 `W4-D21-10`)

---

## 1. Intent, Context, and Non-Goals

Implement `crates/plugins/s3/backend-posix` (`noko-plugin-s3-backend-posix`) providing the fd-pinned POSIX S3 storage `Backend`, combining `noko-fsafe` lexical validation (`split_rel`, `valid_rel`, `check_owner_policy`) with S3's own safe `rustix::fs` fd-relative `PosixCommitOps` + `SyncTraceHook` durability seam (`Relaxed`, `Data`, `Strict`), sidecar metadata, `FileIdentity`, `RecoverPendingCommits` (cap 10,000), 3-point `FaultInjector` + injectable sync failures, and per-key write serialization.

**Non-Goals**:
- Do NOT route `PosixCommitOps` through `noko_fsafe::Root::write_atomic` (it unconditionally syncs both file and dir regardless of `DurabilityMode`).
- Do NOT edit `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-fsafe/`, or any crate outside `crates/plugins/s3/backend-posix`.
- Do NOT print `"gateway"` in user-facing error messages (retain `.s3-gateway-*` solely as internal disk-compatibility constants).
- Keep every Rust source file strictly under 1,000 lines and inherit workspace `unsafe_code = "forbid"`.

### Write Ownership

- **writePaths**: `crates/plugins/s3/backend-posix/src`, `crates/plugins/s3/backend-posix/tests`, `impl-plans/active/p3b-11b-s3-backend-posix.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `["target", ".mise/cache"]`

---

## 2. Existing Code to Imitate & File-Level Changes

Imitate `crates/plugins/anydoc/core/src/reader.rs:SafeRootReader` (safe `rustix::fs` fd-relative `openat(O_NOFOLLOW|O_CLOEXEC)` under `unsafe_code = "forbid"`) and `crates/foundation/noko-fsafe/src/root.rs`.

1. **`crates/plugins/s3/backend-posix/src/commit.rs`**:
   - `SyncEvent { FileSync, PublishRename, DirSync }`.
   - `CrashPoint { AfterStagingWrite, AfterCommitRecord, AfterPublishBeforeCleanup }`.
   - `SyncTraceHook: Send + Sync` (`on_event(&self, event: SyncEvent) -> Result<(), BackendError>`, `on_crash_point(&self, point: CrashPoint) -> Result<(), BackendError>`) with default no-op `NoopTraceHook`.
   - `PosixCommitOps`: executes real `rustix::fs` syscalls (`openat(O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC)`, write, optional `fsync(staging_fd)`, `renameat`, optional `fsync(parent_dir_fd)`, `unlinkat` cleanup) per `DurabilityMode`:
     - `Relaxed`: staging write -> `renameat` (`PublishRename`) -> ack (zero `fsync`).
     - `Data`: staging write -> `fsync(staging_fd)` (`FileSync`; failure aborts before `renameat`, unlinks staging, returns `Err` without ack) -> `renameat` (`PublishRename`) -> ack (zero dir `fsync`).
     - `Strict`: staging write -> `fsync(staging_fd)` (`FileSync`) -> `renameat` (`PublishRename`) -> `fsync(parent_dir_fd)` (`DirSync`; failure returns `Err` without ack, leaving recovery to `RecoverPendingCommits`) -> ack.
2. **`crates/plugins/s3/backend-posix/src/layout.rs` & `lib.rs`**:
   - Fd-pinned `Mapper` supporting `LayoutPolicy::ManagedPrivateLayout` and `LayoutPolicy::SharedLocalDirectory`, reserved internal compatibility dirs (`.s3-gateway-objects`, `.s3-gateway-staging`, `.s3-gateway-commits`, `.s3-gateway-<uuid>.tmp`), modes `0750`/`0700`/`0600`.
   - `FileIdentity` (`dev:ino:size:sec:nsec`), sidecar metadata & commit records, `RecoverPendingCommits` (default cap 10,000), per-key `tokio::sync::Mutex` write serialization, and full `Backend` trait implementation (`PosixBackend`).

---

## 3. Key Pitfalls & Test Matrix

- **Pitfalls**: Emit `SyncTraceHook` at the real `rustix::fs` syscall boundary (never fake events without running the real syscall). Reject symlink traversal on every intermediate directory and leaf (`O_NOFOLLOW`). Unlink temporary staging files on every pre-rename error path. Ensure `close()` marks backend closed and rejects subsequent writes cleanly.
- **Required Tests**:
  - `DurabilityMode::Relaxed` commit -> recorded trace is exactly `[PublishRename]` (zero `fsync`).
  - `DurabilityMode::Data` commit -> recorded trace is exactly `[FileSync, PublishRename]` (zero dir `fsync`); injected `FileSync` error aborts before rename, unlinks staging file, returns `Err`, target absent.
  - `DurabilityMode::Strict` commit -> recorded trace is exactly `[FileSync, PublishRename, DirSync]`; injected `DirSync` error returns `Err` without ack, and subsequent `RecoverPendingCommits` leaves clean consistent state.
  - All 3 `CrashPoint` faults recovered cleanly by `RecoverPendingCommits` (cap respected).
  - Symlink inside bucket root or key path -> rejected with `BackendError::AccessDenied` / `InvalidObjectKey`, never escaping bucket root.
  - Conditional reads (`If-Match`, `If-None-Match`), byte-range reads, SHA-256/CRC32C checksum verification, and `ListObjectsV2` prefix/delimiter pagination.

---

## 4. Verification & Completion Criteria

Run in foreground:
1. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo fmt -p noko-plugin-s3-backend-posix -- --check` -> exit 0.
2. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-plugin-s3-backend-posix --all-targets --locked -- -D warnings` -> exit 0.
3. `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-plugin-s3-backend-posix --locked` -> exit 0.

- [ ] `PosixBackend`, `PosixCommitOps`, `SyncTraceHook`, `RecoverPendingCommits`, and `FaultInjector` implemented (`< 1000` lines/file, `unsafe_code = "forbid"`).
- [ ] All durability-mode trace, sync-failure non-ack, 3-point crash recovery, and symlink confinement tests pass under `--locked`; Progress Log updated.

---

## Progress Log

### Session: 2026-11-29
- **Status**: Plan authored for `IMPL-03B-CONT` Wave 2.

### Session: 2026-11-29 implementation
- Added a provisional fd-relative backend, durability hooks, recovery, layouts, and focused tests. Scoped formatting and clippy passed; nine locked tests passed on the shared working tree.
- Implementation remains incomplete: sidecar metadata and checksum verification, owner-policy enforcement, journal durability across power loss, and shared-layout prefix collisions need resolution. The core request has no caller-supplied checksum field; its ownership must be resolved before that validation can be integrated.
- Formal review and integration remain downstream. Completion criteria remain unchecked.

### Session: 2026-12-04 P11-S3-FIX2
- Bounded recovery descriptors by re-resolving from the root; added wildcard GET preconditions and create-only publication failure and recovery handling.
- Verified the 256-descriptor deep-key case, S3 and formal-harness tests, architecture tests, strict clippy, and scoped formatting. Evidence: `target/IMPL-07/evidence/P11-S3-FIX2/`.
- This closeout does not change the status of the broader plan's outstanding criteria.

### Session: 2026-12-04 P11-S3-FIX2 review repair
- Replaced root-to-leaf reopening on every directory with a 64-descriptor depth-first window, and bounded recovery depth at 520 based on the maximum valid layout plus margin.
- Added a 511-directory open-count check and moved the excessive-depth rejection case just above the limit; the existing 256-descriptor valid-key test remains in place.
- Full closeout verification is recorded under `target/IMPL-07/evidence/P11-S3-FIX2/`; the broader plan's outstanding criteria remain unchanged.
