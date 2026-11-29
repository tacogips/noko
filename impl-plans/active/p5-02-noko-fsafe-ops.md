# IMPL-05 Wave 2: Backward-Compatible Additive noko-fsafe FsafeOps Surface (Zero New Unsafe)

**Plan ID**: `p5-02-noko-fsafe-ops`
**Status**: In Progress
**Parent Umbrellas**: `impl-plans/active/p5-dirtxn-retention.md`, `impl-plans/active/p5-pkg-registry.md`
**Depends On**: `p5-01-workspace-scaffolds-archtest`
**Design Reference**: `design-docs/specs/design-work-pkg-registry.md` (§§3.1, 4.3, 6.3, 10 `W6-REC-02`, 10.1 `IMPL-05-DR-05`); `design-docs/specs/architecture.md` (§§3.1, 7.1)

---

## 1. Intent, Context, and Ownership

Add the backward-compatible, 100% safe-Rust `FsafeOps` primitives to `crates/foundation/noko-fsafe` consumed directly by Phase 4 `noko-retention` and Phase 5 `noko-dirtxn`, `noko-registry`, and `noko-pkg`:

1. Keep existing `FileInfo` completely unchanged (preserving external struct-literal callers in `crates/sdk/noko-google-auth/src/storage/unix.rs` and `crates/plugins/tiktok-business/core/src/fs.rs`).
2. Add `StatInfo { pub info: FileInfo, pub mtime_ns: i128 }` and `SyncMode { StandardFsync, FullBarrier }`.
3. Add safe `Root` methods (`copy_tree`, `sync_tree`, `sync_dir`, `remove_sealed_tree`, `seal_execution_readonly`, `unlink_at`, `mkdir_at`, `rename_at`, `stat_at`, `names_at`) and safe free functions (`standardize_path`, `realpath_longest_prefix`, `current_euid`) using ONLY safe `rustix::fs` / `rustix::process` / `std` APIs — introducing **ZERO new `unsafe` blocks and ZERO new `#[allow(unsafe_code)]` allowances**.
4. Keep `crates/foundation/noko-fsafe/src/sys_other.rs` in full signature parity for non-Unix compilation.

### Write Ownership

- **writePaths**: `crates/foundation/noko-fsafe/src`, `crates/foundation/noko-fsafe/tests`, `impl-plans/active/p5-02-noko-fsafe-ops.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT add, remove, or rename fields on existing `noko_fsafe::FileInfo` (breaks external struct literals).
- Do NOT introduce ANY new `unsafe` block or ANY new `#[allow(unsafe_code)]` attribute in `crates/foundation/noko-fsafe` (`IMPL-05-DR-05`). Existing audited bridge blocks in `sys_unix.rs` (`fd_path`, `darwin_acl_reply`) remain untouched.
- Do NOT edit `crates/foundation/noko-fsafe/Cargo.toml`, root `Cargo.toml`, `Cargo.lock`, `AGENTS.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT follow symbolic links on any tree copy, sync, stat, remove, seal, unlink, mkdir, or rename operation.
- Do NOT exceed 1,000 lines in any Rust source file (add new tree/ops logic in modular files such as `src/ops.rs` rather than bloating `src/root.rs` or `src/tree.rs`).

---

## 2. Repository Patterns to Follow

- Existing `Root` and `Container`: `crates/foundation/noko-fsafe/src/root.rs`, `crates/foundation/noko-fsafe/src/tree.rs`.
- Safe `rustix` helpers and errno mapping: `crates/foundation/noko-fsafe/src/sys_unix.rs:retry`, `error`, `info`, `open_dir`.
- Non-Unix parity stubs: `crates/foundation/noko-fsafe/src/sys_other.rs`.
- Security regression tests: `crates/foundation/noko-fsafe/tests/fsafe_security.rs`, `crates/foundation/noko-fsafe/tests/additional_security.rs`.

---

## 3. Deliverables and Contracts

### 3.1 New Public Types (`src/error.rs`, re-exported from `src/lib.rs`)

- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct StatInfo { pub info: FileInfo, pub mtime_ns: i128 }` — populated from `statat(..., AtFlags::SYMLINK_NOFOLLOW)` with `mtime_ns = i128::from(stat.st_mtime) * 1_000_000_000 + i128::from(stat.st_mtime_nsec)` on Unix (`stat.st_mode`, `st_dev`, `st_ino`, `st_size`, `st_uid`, `st_nlink` mapped identically to `sys_unix::info`, returning `FileKind::{Regular, Directory, Symlink, Special}` WITHOUT failing on symlinks or special files so `noko-retention` and `PinnedRecordCleanup` can classify `Symlink`/`NonRegular` safely!).
- `#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)] pub enum SyncMode { #[default] StandardFsync, FullBarrier }`.

### 3.2 Safe Sync Primitive (`src/sys_unix.rs`)

- `pub(crate) fn sync_fd(fd: impl AsFd, mode: SyncMode, path: &str) -> Result<(), FsafeError>`:
  - `SyncMode::StandardFsync`: calls safe `retry(|| rustix::fs::fsync(&fd))`.
  - `SyncMode::FullBarrier`:
    - On `#[cfg(target_vendor = "apple")]`: calls **100% safe** `retry(|| rustix::fs::fcntl_fullfsync(&fd))`; if `Err(Errno::NOTSUP | Errno::INVAL | Errno::OPNOTSUPP)` (filesystem without fullfsync support), falls back cleanly to safe `retry(|| rustix::fs::fsync(&fd))`.
    - On non-Apple Unix (Linux): calls safe `retry(|| rustix::fs::fsync(&fd))`.

### 3.3 Additive `Root` Methods (`src/ops.rs`, `src/root.rs`, `src/tree.rs`, `src/sys_other.rs`)

All methods reject invalid/parent-traversal relative paths via `split_rel` / `split_leaf` and walk directories strictly via `O_NOFOLLOW`:
- `pub fn open_lock_file(&self, rel: &str, mode: u32) -> Result<(std::fs::File, FileInfo), FsafeError>`: opens `(self, rel)` via pinned parent using safe `rustix::fs::openat(&parent.fd, leaf.as_str(), OFlags::CREATE | OFlags::RDWR | OFlags::NOFOLLOW | OFlags::CLOEXEC, Mode::from_raw_mode((mode & 0o777) as _))` (retrying `EINTR`), calls `sys_unix::info(&fd)` rejecting non-`FileKind::Regular` (symlinks, directories, specials) fail-closed, and returns `(std::fs::File::from(fd), info)` so `noko-retention` and `noko-dirtxn` can pair `LockFile::from_file(file.try_clone()?)` with locked-fd `(dev, ino)` verification and in-place owner-ID write + `sync_all()` without replacing the locked inode (`sys_other.rs` parity stub returns `Err(FsafeError::Unsupported)`).
- `pub fn stat_at(&self, rel: &str) -> Result<StatInfo, FsafeError>`: stats `""` (pinned root itself via `fstat`) or `rel` via `open_dir(parent)` + `statat(&parent.fd, leaf, AtFlags::SYMLINK_NOFOLLOW)` returning `StatInfo` (including `Symlink` and `Special` kinds without erroring so callers can inspect and reject them).
- `pub fn names_at(&self, rel: &str) -> Result<Vec<String>, FsafeError>`: opens `rel` (or self if `""`) no-follow and returns UTF-8 sorted child entry names (excluding `.` and `..`).
- `pub fn mkdir_at(&self, rel: &str, mode: u32) -> Result<(), FsafeError>`: creates directory `rel` under pinned parent with `mkdirat(..., Mode::from_raw_mode((mode & 0o777) as _))` (maps `EEXIST` -> `FsafeError::AlreadyExists`).
- `pub fn unlink_at(&self, rel: &str) -> Result<(), FsafeError>`: delegates to `self.remove_file(rel)` (unlinks non-directory entry relative to pinned parent without following symlinks).
- `pub fn rename_at(&self, from_rel: &str, to_rel: &str) -> Result<(), FsafeError>`: pinned sibling/descendant `renameat` under `self` (opening both parents no-follow, retrying `EINTR`, honoring `FaultPoint::BeforeRename`/`AfterRename`).
- `pub fn sync_dir(&self, mode: SyncMode) -> Result<(), FsafeError>`: syncs `self.fd` via `sync_fd`.
- `pub fn sync_tree(&self, rel: &str, mode: SyncMode) -> Result<(), FsafeError>`: walks `rel` no-follow (rejecting symlinks and special files), syncs every regular file first, then syncs every directory bottom-up (children before parent) via `sync_fd`.
- `pub fn copy_tree(&self, src_rel: &str, dst_root: &Root, dst_rel: &str) -> Result<(), FsafeError>`: copies directory tree rooted at `(self, src_rel)` into `(dst_root, dst_rel)` strictly no-follow (rejecting symlinks and special files), preserving regular file permission bits (`mode & 0o777`, clearing setuid/setgid/sticky `0o7000`) and creating directories as `0700` (or `mode & 0o777 | 0o700` during copy, then restoring safe mode without set-id/sticky bits). Uses `O_EXCL` on destination file creation so pre-existing targets fail closed.
- `pub fn seal_execution_readonly(&self, rel: &str) -> Result<(), FsafeError>`: walks `rel` no-follow (rejecting symlinks/special files), verifies `(dev, ino)` before `fchmod`, seals every regular file with `(source_mode & 0o100 != 0)` to **`0o500`** (owner read+execute; strips `0o7277`), seals every regular file with `(source_mode & 0o100 == 0)` to **`0o400`** (owner read-only; never promotes to executable), and seals directories bottom-up to **`0o500`** (`0o7277` stripped). Distinct from data-only `seal_readonly` (`0444`/`0555`).
- `pub fn remove_sealed_tree(&self, rel: &str) -> Result<(), FsafeError>`: removes a sealed (`0444`/`0555` or `0400`/`0500`) or writable tree at `rel` (if `rel` is a directory, recursively restores owner `0o700` on sealed directories top-down via `fchmod` after verifying identity, unlinks children no-follow, then removes empty dirs bottom-up including `rel` itself; if `rel` is a regular file, unlinks it). Never follows symlinks.

### 3.4 Additive Free Functions (`src/path.rs`, re-exported from `src/lib.rs`)

- `pub fn standardize_path(path: &Path) -> Result<PathBuf, FsafeError>`: resolves absolute/clean path lexically without requiring full path existence (rejects empty paths and NUL bytes; cleans `.`/`..` via `clean_lexical`).
- `pub fn realpath_longest_prefix(path: &Path) -> Result<PathBuf, FsafeError>`: walks upward from `path` until an existing prefix is found, canonicalizes that existing prefix via `std::fs::canonicalize`, and appends the remaining lexical components cleanly (rejecting `..` in uncreated tail components).
- `pub fn current_euid() -> u32`: returns `rustix::process::geteuid().as_raw()` on Unix (`0` on non-Unix) so `noko-dirtxn` needs zero direct POSIX/rustix dependency for target lock paths.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `stat_at` MUST return `Ok(StatInfo)` with `info.kind == FileKind::Symlink` (or `Special`) for symlinks/FIFOs rather than returning `Err(FsafeError::Symlink)`, because `noko-retention::log_executor` and `noko-dirtxn::PinnedRecordCleanup` inspect `StatInfo.info.kind` to classify `Symlink`/`NonRegular` entries!
  - `remove_sealed_tree` MUST restore owner `0o700` on a `0o500`/`0o555` directory BEFORE listing/unlinking its children (and verify the pinned parent dir is writable or temporarily restore if needed? Note: parent of `rel` must remain owned/writable; `rel` itself and its descendants are `0500`/`0555` and restored top-down via `fchmod` on opened dir fds, NOT by path `chmod`!).
  - `seal_execution_readonly` MUST inspect `fstat(&fd)` before `fchmod(&fd, ...)` and apply `0o500` iff `mode & 0o100 != 0` else `0o400`, stripping all group/other/write/setuid/setgid/sticky bits (`0o7277`).
  - On macOS, `O_RDONLY | O_DIRECTORY | O_NOFOLLOW` succeeds on `0o500`/`0o555` dirs; verify `fchmod(&dir_fd, 0o700)` works before `unlinkat`.
- **Test cases (`crates/foundation/noko-fsafe/tests/fsafe_ops.rs`, input -> expected)**:
  - `stat_at` on regular file, directory, and symlink -> returns exact `StatInfo` with non-zero `mtime_ns`, matching `(dev, ino, size, mode)`, and `FileKind::Symlink` for symlinks without following target.
  - `seal_execution_readonly` on tree containing `0o755` executable script and `0o644` data file + subdirectory -> script becomes `0o500` (and stays runnable via `Command` or permission check), data file becomes `0o400`, subdir and root become `0o500`; symlink inside tree -> `Err(FsafeError::Symlink)`.
  - `remove_sealed_tree` on both `seal_readonly` (`0444`/`0555`) and `seal_execution_readonly` (`0400`/`0500`) nested trees -> removes entire tree cleanly leaving sibling files intact; symlink target -> fails closed without traversing target.
  - `copy_tree` + `sync_tree` (both `SyncMode::StandardFsync` and `SyncMode::FullBarrier`) -> preserves regular file contents and executable bits, strips set-id bits, rejects symlinks inside source tree, fails closed on pre-existing destination file.
  - `open_lock_file` creating/reopening `0o600` regular lock file -> returns `(File, FileInfo)` whose `identity` matches `stat_at` and supports in-place write + `sync_all()` + `try_clone()` without changing inode; symlink or directory target -> fails closed (`FsafeError::Symlink` / `FsafeError::NotRegular`).
  - `mkdir_at`, `names_at`, `rename_at`, `unlink_at`, `sync_dir`, `standardize_path`, `realpath_longest_prefix` (existing prefix + non-existent tail; `..` in uncreated tail rejected), and `current_euid` -> all pass.
  - Existing `noko-fsafe` tests and `FileInfo` struct literal compatibility -> 100% pass unchanged.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `! git --no-optional-locks diff -- crates/foundation/noko-fsafe | grep -E '^\+.*(\bunsafe[[:space:]]*(\{|fn\b|impl\b|trait\b)|allow\(unsafe_code\))'` AND `for f in $(git --no-optional-locks ls-files --others --exclude-standard -- crates/foundation/noko-fsafe/src crates/foundation/noko-fsafe/tests); do ! grep -E '(\bunsafe[[:space:]]*(\{|fn\b|impl\b|trait\b)|allow\(unsafe_code\))' "$f" || exit 1; done` -> confirms zero new `unsafe` items/blocks or `#[allow(unsafe_code)]` allowances in both modified and untracked new `.rs` files under `crates/foundation/noko-fsafe/{src,tests}`.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-fsafe -- --check`
- `CARGO_TERM_QUIET=true cargo clippy -p noko-fsafe --all-targets --locked --offline -- -D warnings`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-fsafe -p noko-google-auth --locked --offline`
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked --offline`

### Completion Criteria
- [x] `StatInfo`, `SyncMode`, all `Root` `FsafeOps` methods (including `open_lock_file`), and path/euid helpers implemented in safe Rust with zero new `unsafe` allowances and `sys_other.rs` parity
- [x] Existing `FileInfo` struct unchanged; `noko-google-auth` and all `noko-fsafe` tests pass
- [x] Every modified/created `.rs` file `< 1000` lines
- [x] All verification commands exit `0` and Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Creation)
**Tasks Completed**: Authored Wave 2 backward-compatible safe-Rust `noko-fsafe` additive contract plan.
**Notes**: Parallelizable with `p5-03-noko-work`.

### Session: 2026-11-29 (IMPL-05 Step 4 Plan Revision — IMPL-05-PLAN-02)
**Tasks Completed**: Added safe `Root::open_lock_file` contract, `sys_other.rs` stub, `fsafe_ops.rs` test case, and untracked-file-aware zero-new-unsafe verification command.

### Session: 2026-11-29 (IMPL-05 Step 6 Implementation)
**Tasks Completed**: Implemented additive safe filesystem operations, non-Unix parity, path helpers, and integration coverage. Existing `FileInfo` remains unchanged.
**Verification**: Both unsafe scans, scoped formatting and clippy passed; scoped nextest passed 141 tests and architecture nextest passed 28 tests. Changed Rust files are below 1000 lines. Final logs are under `tmp/impl-05-p5-work-dirtxn-retention-pkg-registry/p5-02-noko-fsafe-ops/final2-*`.
**Notes**: Formal review and serial integration remain downstream.
