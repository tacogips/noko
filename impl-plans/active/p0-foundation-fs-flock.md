# P0 Foundation: noko-fsafe and noko-flock Implementation Plan

**Plan ID**: `p0-foundation-fs-flock`
**Status**: Ready (Owner-Authorized for `IMPL-00A` Phase 0 Part A; split into executable child plans `p0-03-noko-fsafe` and `p0-04-noko-flock`)
**Design Reference**: `design-docs/specs/architecture.md#31-layer-0-foundation-crates`, `#52-security-invariants`, `#71-binding-global-d17--d21-production-start-gate`; `design-docs/specs/design-lean-verification.md#41-foundationfsafelean`, `#44-foundationflocklean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Owner Authorization (`IMPL-00A`)

This umbrella plan specifies the Rust implementation of `noko-fsafe` (symlink- and TOCTOU-safe fd-pinned filesystem primitives) and `noko-flock` (POSIX advisory `flock(2)` locks with explicit process-scoped re-entrant ownership proofs), governed by `formal/NokoSpec/Foundation/Fsafe.lean` and `formal/NokoSpec/Foundation/Flock.lean`.

**Scoped Owner Authorization (`IMPL-00A`)**: All 8 planning and Lean 4 specification waves (858 theorems) are merged on `main`, and the project owner has explicitly authorized executing Phase 0 Part A (`IMPL-00A`) immediately while `GATE-0` and `W8-REC-06` remain open and tracked separately (`design-docs/specs/architecture.md` §§7.1–7.2). Execution is decomposed into two parallel Wave 2 child plans depending on `p0-01-workspace-buildinfo-clock`:
- `impl-plans/completed/p0-03-noko-fsafe.md` (`noko-fsafe`)
- `impl-plans/completed/p0-04-noko-flock.md` (`noko-flock`)

### Scope

- **Included**: `crates/foundation/noko-fsafe` (macOS + Linux POSIX implementation and non-Unix `Unsupported` stub) and `crates/foundation/noko-flock` (macOS + Linux `flock(2)` implementation, RAII `LockGuard`, injected `LockRegistry`, and non-Unix stub).
- **Excluded**: Registry layouts, transaction journals, and marker naming (`noko-registry`, Phase 5); lock file paths and cross-subsystem lock ordering (owning crates).

### Non-Goals and Pitfalls to Avoid

- Do NOT use `std::fs` path-based walks below a pinned root (they follow symlinks and are vulnerable to TOCTOU races). Every component traversal MUST use `openat(..., O_NOFOLLOW)`.
- Do NOT use thread-local storage for lock re-entrancy (breaks across Tokio async task migrations); use explicit `HeldToken` ownership proofs in `LockRegistry`.
- Do NOT use crate-level `#![allow(unsafe_code)]`; both crates set `[lints.rust] unsafe_code = "deny"` and confine `#[allow(unsafe_code)]` with `// SAFETY:` comments strictly to darwin/POSIX syscalls unavailable as safe wrappers in `rustix`.

---

## 2. Deliverables and Module Specifications

### Task 1: `noko-fsafe` — Pure Path Rules, Error Hierarchy, and Fault Hooks

- **Files**: `crates/foundation/noko-fsafe/Cargo.toml`, `crates/foundation/noko-fsafe/src/{lib.rs,error.rs,path.rs,hooks.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/Fsafe.lean` (`validComponent`, `validRel`, `splitRel`, `splitLeaf`, `trimRoot`, `clean`, `checkOwnerPolicy`).
- **Public API**:
  - Enum `FsafeError` (`thiserror::Error`): `Symlink`, `NotRegular`, `NotDirectory`, `SpecialFile`, `InvalidPath`, `IdentityChanged`, `AlreadyExists`, `NotOwner`, `PermissiveMode`, `HardLinked`, `TooLarge`, `Unsupported`, `FaultInjected(FaultPoint, String)`, `Io { op: &'static str, path: String, #[source] source: std::io::Error }`.
  - Struct `Identity { pub dev: u64, pub ino: u64 }`
  - Struct `FileInfo { pub kind: FileKind, pub size: u64, pub mode: u32, pub uid: u32, pub nlink: u64, pub identity: Identity }`
  - Struct `OwnerCheck { pub want_dir: bool, pub require_single_link: bool, pub allowed_perm: Option<u32> }`
  - Enum `FaultPoint`: `BeforeLeafOpen`, `AfterTempWrite`, `BeforeRename`, `AfterRename`, `BeforeDirSync`, `ChildDirectory`, `LeafFile`, `BeforeVerification`.
  - Trait `FaultHooks: Send + Sync` (`fn at(&self, point: FaultPoint, rel_path: &str) -> Result<(), FsafeError>`); `NoopHooks` default.
  - Pure lexical functions matching `Foundation.Fsafe`: `valid_component(&[u8]) -> bool`, `valid_rel(&str) -> bool`, `split_rel(&str) -> Result<Vec<String>, FsafeError>`, `split_leaf(&str) -> Result<(String, String), FsafeError>`, `has_parent_component(&str) -> bool`, `trim_root(path: &str, root: &str) -> Option<String>`, `clean_lexical(path: &str) -> String`, `check_owner_policy(meta: &FileInfo, check: &OwnerCheck, euid: u32) -> Result<(), FsafeError>`.

### Task 2: `noko-fsafe` — Syscall Layer, Pinned `Root`, Atomic Writes, and `Container`

- **Files**: `crates/foundation/noko-fsafe/src/{sys_unix.rs,sys_other.rs,root.rs,private.rs,tree.rs}`
- **Public API**:
  - Platform primitives (retry `EINTR`, `O_CLOEXEC` everywhere):
    - `rename_exclusive(old_dir: BorrowedFd, old_name: &str, new_dir: BorrowedFd, new_name: &str) -> Result<(), FsafeError>` (macOS `renameatx_np(..., RENAME_EXCL)`; Linux `renameat2(..., RENAME_NOREPLACE)`; returns `AlreadyExists` if target exists).
    - `fd_path(fd: BorrowedFd) -> Result<PathBuf, FsafeError>` (macOS `fcntl(F_GETPATH)`; Linux `readlink("/proc/self/fd/N")`).
  - Struct `Root` (owns `OwnedFd` + pinned `Identity` + optional `Arc<dyn FaultHooks>`; drops fd automatically via RAII):
    - `Root::open(path: &Path, strict_no_symlink: bool, hooks: Option<Arc<dyn FaultHooks>>) -> Result<Self, FsafeError>`
    - `identity(&self) -> Identity`, `require_identity(&self) -> Result<(), FsafeError>`, `stable_path(&self) -> Result<PathBuf, FsafeError>`
    - `open_dir(&self, rel: &str) -> Result<Root, FsafeError>` (component-by-component `openat(O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)`)
    - `read_file(&self, rel: &str, max_bytes: u64) -> Result<Vec<u8>, FsafeError>` (`O_RDONLY | O_NOFOLLOW | O_NONBLOCK`, verifies regular file & size cap)
    - `write_atomic(&self, rel: &str, data: &[u8], mode: u32) -> Result<(), FsafeError>` (creates `0600`/mode temp file in target parent fd, writes, `sync_all`, renames, fsyncs parent dir, invoking `FaultHooks` at every boundary)
    - `rename_exclusive(&self, from_rel: &str, to_rel: &str) -> Result<(), FsafeError>`
    - `inventory(&self) -> Result<Vec<TreeEntry>, FsafeError>`, `remove_tree_contents(&self) -> Result<(), FsafeError>`, `seal_readonly(&self) -> Result<(), FsafeError>`
  - Private helpers:
    - Struct `PrivateDirOptions { pub allow_root_owned_symlinks: Vec<PathBuf> }` (for macOS `/var`, `/tmp`)
    - `ensure_private_dir(path: &Path, opts: &PrivateDirOptions) -> Result<(), FsafeError>` (`0700`, owner UID check, symlink refusal except allowed root-owned links)
    - `write_private(path: &Path, data: &[u8]) -> Result<(), FsafeError>` (`0600` atomic temp write + parent fsync)
    - `read_private(path: &Path, max_bytes: u64, check: &OwnerCheck) -> Result<Vec<u8>, FsafeError>` (`O_NOFOLLOW | O_NONBLOCK`, rejects FIFO, symlinks, foreign UID, `0o077` bits, `nlink > 1`, oversize)
  - Struct `Container`: owner-only temp directory `<prefix><lowercase-uuid>` (`0700`) pinned by `Root`, with `create(temp_dir, prefix)`, `open(path, prefix)`, `root()`, `path()`, `require_identity()`, `destroy()` (removes contents, verifies `dev`/`ino` via `fstatat`, unlinks dir).

### Task 3: `noko-flock` — Advisory File Locks and Re-Entrant `LockRegistry`

- **Files**: `crates/foundation/noko-flock/Cargo.toml`, `crates/foundation/noko-flock/src/{lib.rs,error.rs,file_unix.rs,file_other.rs,registry.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/Flock.lean` (`Registry`, `acquire`, `release`, `ValidRegistry`).
- **Public API**:
  - Enum `LockMode { Exclusive, Shared }`
  - Enum `FlockError` (`thiserror::Error`): `Cancelled`, `WouldBlock`, `InvalidHolder`, `Unsupported`, `Io(#[from] std::io::Error)`.
  - Struct `LockFile` (owns `OwnedFd`, opened `O_CREAT | O_RDWR | O_CLOEXEC`, mode `0600`):
    - `open(path: &Path) -> Result<Self, FlockError>`, `open_at(dir_fd: BorrowedFd, name: &str) -> Result<Self, FlockError>` (`O_NOFOLLOW`), `from_file(file: std::fs::File) -> Self`
    - `lock(&self, mode: LockMode) -> Result<(), FlockError>` (retrying `EINTR`)
    - `try_lock(&self, mode: LockMode) -> Result<bool, FlockError>` (`LOCK_NB`; `EWOULDBLOCK` -> `Ok(false)`)
    - `lock_async(&self, mode: LockMode, poll_interval: Duration, cancel: CancellationToken) -> Result<(), FlockError>`
    - `unlock(&self) -> Result<(), FlockError>`
  - Struct `LockRegistry` (injected per-process coordinator; zero globals):
    - `new() -> Self`
    - `acquire(&self, key: LockKey, mode: LockMode, held: Option<&HeldToken>, cancel: CancellationToken) -> Result<LockGuard, FlockError>`
    - Struct `HeldToken` (clonable capability proof bound to `(registry_id, key, holder_id)` passed explicitly into nested async/sync calls to enable re-entrant acquisition without self-deadlock).
    - Struct `LockGuard` (RAII: `Drop` decrements holder depth and releases the underlying OS `flock` if and only if total depth hits `0`, matching `Foundation.Flock`).

---

## 3. Invariants and Required Test Cases

- **No fd leaks**: Count open descriptors (`/dev/fd` on macOS, `/proc/self/fd` on Linux) before and after `Root` / `Container` / `LockFile` stress loops -> count delta == `0`.
- **`noko-fsafe` path & security tests**:
  - `valid_rel`: `""`, `"/a"`, `"a/.."` , `"."`, `"a//b"`, `"a\0b"` -> rejected; `"a/b/c"` -> accepted.
  - Symlink in intermediate component or leaf -> `FsafeError::Symlink`.
  - FIFO leaf in `read_private` -> returns `FsafeError::SpecialFile` immediately without blocking (`O_NONBLOCK`).
  - Hard-linked regular file (`nlink == 2`) with `require_single_link = true` -> `FsafeError::HardLinked`.
  - Foreign owner UID (tested via pure `check_owner_policy`) or `0644`/`0755` bits -> `NotOwner` / `PermissiveMode`.
  - `rename_exclusive` over existing file or directory -> `AlreadyExists` on macOS and Linux.
  - `FaultHooks` failing at `AfterTempWrite` or `BeforeRename` -> original file intact, no corrupted partial destination.
  - `fd_path` after directory rename -> resolves to new path.
- **`noko-flock` tests**:
  - Cross-process test (re-exec test binary): child holds `Exclusive`, parent `try_lock` returns `Ok(false)`, parent `lock_async` acquires immediately after child exits.
  - Shared/Exclusive matrix across two independent file descriptions.
  - Re-entrant acquire with `HeldToken` -> depth increments without blocking or re-calling OS `flock`; out-of-order release of guards -> OS lock released if and only if last guard drops.
  - Cancellation during `lock_async` while contended -> returns `FlockError::Cancelled` with zero leaked entries in `LockRegistry`.
  - Non-Unix `sys_other.rs` / `file_other.rs` compiles cleanly and returns `Unsupported`.

---

## 4. Module Status and Dependencies

| Task / Module | Target Path | Depends On | Status |
|---------------|-------------|------------|--------|
| `noko-fsafe` pure path/error/hooks | `crates/foundation/noko-fsafe/src/{error,path,hooks}.rs` | `p0-foundation-workspace`, `Foundation/Fsafe.lean` | NOT_STARTED |
| `noko-fsafe` Unix syscalls, `Root`, `Container` | `crates/foundation/noko-fsafe/src/{sys_*,root,private,tree}.rs` | Task 1 | NOT_STARTED |
| `noko-flock` locks & `LockRegistry` | `crates/foundation/noko-flock/src/*.rs` | `p0-foundation-workspace`, `Foundation/Flock.lean` | NOT_STARTED |

---

## 5. Verification Commands and Completion Criteria

Executed only after the global D17 gate is satisfied:

- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-fsafe -p noko-flock` -> all tests pass on macOS and Linux (zero fd leaks).
- `CARGO_TERM_QUIET=true cargo clippy -p noko-fsafe -p noko-flock --all-targets -- -D warnings` -> exits `0`.
- `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest` -> confirms `unsafe_code = "deny"` exception compliance and zero upward dependencies.

### Completion Criteria

- [ ] Global D17 cross-domain gate satisfied before execution
- [ ] `noko-fsafe` and `noko-flock` match `Foundation/Fsafe.lean` and `Foundation/Flock.lean` contracts
- [ ] Zero fd leaks, all symlink/TOCTOU/FIFO/hardlink/exclusive-rename/re-entrancy/cross-process tests pass
- [ ] All source files under 1000 lines; clippy and archtest clean

---

## 6. Progress Log

### Session: 2026-11-28 (Wave 1 Planning)
**Tasks Completed**: Plan authored against accepted design docs (`architecture.md`, `dependencies.md`, `design-lean-verification.md`).
**Blockers**: Execution gated by Global D17 Prerequisite.

## Related Plans

- **Depends On**: `p0-foundation-workspace.md`, `w1-lean-fsafe-flock.md`, Global D17 gate
- **Next**: `p0-foundation-http-retry.md`, `p0-foundation-sqlite-process.md`
