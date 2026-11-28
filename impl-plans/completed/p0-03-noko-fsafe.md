# IMPL-00A Wave 2: noko-fsafe Implementation Plan

**Plan ID**: `p0-03-noko-fsafe`
**Status**: Completed (Wave 2 — Accepted in IMPL-00A)
**Parent Umbrella**: `impl-plans/active/p0-foundation-fs-flock.md`
**Depends On**: `p0-01-workspace-buildinfo-clock`
**Design Reference**: `design-docs/specs/architecture.md` (§§3.1, 5.2); `design-docs/specs/dependencies.md` (§§1, 2.2); `design-docs/specs/design-lean-verification.md` (§4.1); `formal/NokoSpec/Foundation/Fsafe.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-fsafe`: symlink- and TOCTOU-safe fd-pinned filesystem primitives (`Root`, atomic writes, exclusive rename, private dirs/files, owner-only temp `Container`, injectable `FaultHooks`, and pure lexical path/ownership checks) matching `formal/NokoSpec/Foundation/Fsafe.lean`.

`Cargo.toml` (`[lints.rust] unsafe_code = "deny"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-01-workspace-buildinfo-clock`). This worker touches ONLY `noko-fsafe` source/test files and its own progress log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-fsafe/src`, `crates/foundation/noko-fsafe/tests`, `impl-plans/active/p0-03-noko-fsafe.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache` (gitignored Cargo/rustc/mise build and cache outputs)

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-fsafe/Cargo.toml`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use `std::fs` path-based walks below a pinned `Root`; every component traversal MUST use `openat(..., O_NOFOLLOW | O_CLOEXEC)`.
- Do NOT add crate-level `#![allow(unsafe_code)]`. Confine `#[allow(unsafe_code)]` with explicit `// SAFETY:` comments strictly to narrow Darwin/POSIX syscalls unavailable as safe `rustix` wrappers (`libc::renameatx_np` and `libc::fcntl(F_GETPATH)` on macOS).
- Do NOT call `std::env::var*` in `src/`.

---

## 2. Repository Patterns and Formal Specs to Follow

- Authoritative Lean 4 model: `formal/NokoSpec/Foundation/Fsafe.lean:14-119` (lexical path rules) and `formal/NokoSpec/Foundation/Fsafe.lean:491-521` (`checkOwnerPolicy`).
- Pre-scaffolded manifest and lints: `crates/foundation/noko-fsafe/Cargo.toml`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (split cleanly across modules; every file strictly `< 1000` lines).

---

## 3. Deliverables and Contracts

### Files

- `crates/foundation/noko-fsafe/src/lib.rs`: module wiring and re-exports.
- `crates/foundation/noko-fsafe/src/error.rs`: `FsafeError` (`thiserror::Error`), `FileKind`, `Identity`, `FileInfo`, `OwnerCheck`, `TreeEntry`.
- `crates/foundation/noko-fsafe/src/path.rs`: pure lexical functions and `check_owner_policy` matching `Fsafe.lean`.
- `crates/foundation/noko-fsafe/src/hooks.rs`: `FaultPoint`, `FaultHooks`, `NoopHooks`.
- `crates/foundation/noko-fsafe/src/sys_unix.rs`: `#[cfg(unix)]` syscall helpers (`EINTR` retry, `O_CLOEXEC`, `rename_exclusive`, `fd_path`, `fstat`/`fstatat`, `openat` helpers).
- `crates/foundation/noko-fsafe/src/sys_other.rs`: `#[cfg(not(unix))]` clean compiling stub returning `FsafeError::Unsupported`.
- `crates/foundation/noko-fsafe/src/root.rs`: fd-pinned `Root` (`open`, `identity`, `require_identity`, `stable_path`, `open_dir`, `read_file`, `write_atomic`, `rename_exclusive`).
- `crates/foundation/noko-fsafe/src/tree.rs`: `Root::inventory`, `Root::remove_tree_contents`, `Root::seal_readonly`, and `Container`.
- `crates/foundation/noko-fsafe/src/private.rs`: `PrivateDirOptions`, `ensure_private_dir`, `write_private`, `read_private`.
- `crates/foundation/noko-fsafe/tests/fsafe_security.rs`: security, fault-injection, zero-fd-leak, and `proptest` suites.

### Key Public Signatures

- `FsafeError`: `Symlink`, `NotRegular`, `NotDirectory`, `SpecialFile`, `InvalidPath`, `IdentityChanged`, `AlreadyExists`, `NotOwner`, `PermissiveMode`, `HardLinked`, `TooLarge`, `Unsupported`, `FaultInjected(FaultPoint, String)`, `Io { op: &'static str, path: String, #[source] source: std::io::Error }`.
- `FileKind { Regular, Directory, Symlink, Special }`; `Identity { pub dev: u64, pub ino: u64 }`; `FileInfo { pub kind: FileKind, pub size: u64, pub mode: u32, pub uid: u32, pub nlink: u64, pub identity: Identity }`; `OwnerCheck { pub want_dir: bool, pub require_single_link: bool, pub allowed_perm: Option<u32> }`.
- `FaultPoint`: `BeforeLeafOpen`, `AfterTempWrite`, `BeforeRename`, `AfterRename`, `BeforeDirSync`, `ChildDirectory`, `LeafFile`, `BeforeVerification`.
- `pub trait FaultHooks: Send + Sync { fn at(&self, point: FaultPoint, rel_path: &str) -> Result<(), FsafeError>; }` + `NoopHooks`.
- Pure functions (`path.rs`): `valid_component(&[u8]) -> bool`, `valid_rel(&str) -> bool`, `split_rel(&str) -> Result<Vec<String>, FsafeError>`, `split_leaf(&str) -> Result<(String, String), FsafeError>`, `has_parent_component(&str) -> bool`, `trim_root(path: &str, root: &str) -> Option<String>`, `clean_lexical(path: &str) -> String`, `check_owner_policy(meta: &FileInfo, check: &OwnerCheck, euid: u32) -> Result<(), FsafeError>`.
- `Root`, `PrivateDirOptions`, `ensure_private_dir`, `write_private`, `read_private`, `Container` matching `impl-plans/active/p0-foundation-fs-flock.md` Task 2.

---

## 4. Key Pitfalls and Required Test Cases

- **Exact Lean 4 alignment (`Fsafe.lean`)**:
  - `valid_rel("") == false` and `split_leaf("") == Err(InvalidPath)`, whereas **`split_rel("") == Ok(vec![])`** (`Fsafe.lean:55-65`).
  - `clean_lexical("") == "."`, `clean_lexical("/a/../b") == "/b"`, `clean_lexical("/..") == "/"`, `clean_lexical("a/../..") == ".."`.
  - `check_owner_policy` exact order (`Fsafe.lean:512-520`): (1) `Symlink` -> `Err(Symlink)`; (2) wrong kind -> `SpecialFile` if `Special`, `NotDirectory` if `want_dir`, `NotRegular` otherwise; (3) `uid != euid` -> `NotOwner`; (4) `allowed_perm == None` rejects `(mode & 0o077) != 0`, `Some(perm)` rejects `(mode & 0o777) != (perm & 0o777)` -> `PermissiveMode`; (5) `!want_dir && require_single_link && nlink > 1` -> `HardLinked`.
- **Unix syscall pitfalls**:
  - Always pass `O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC` when opening leaf files (`read_file`, `read_private`) so a FIFO never blocks the thread, then inspect `fstat` and reject non-regular files with `SpecialFile` / `NotRegular`.
  - On macOS, `tempdir()` may live under `/var -> /private/var`; `PrivateDirOptions::allow_root_owned_symlinks` must allow configured root-owned symlinks cleanly without weakening non-root symlink refusal.
  - `write_atomic` must clean up its temp file on any write/sync/fault/rename error so no orphan temp files or partial destinations remain.
  - Every `OwnedFd` must drop cleanly on all error paths (zero fd leaks).
- **Test cases (input -> expected)**:
  - `valid_rel` on `""`, `"/a"`, `"a/.."`, `"."`, `"a//b"`, `"a\0b"` -> `false`; `"a/b/c"` -> `true`; `split_rel("")` -> `Ok(vec![])`; `split_leaf("")` -> `Err(InvalidPath)`.
  - `proptest`: `clean_lexical(clean_lexical(p)) == clean_lexical(p)` for arbitrary paths; `valid_rel(p) => clean_lexical(p) == p`; `trim_root(p, r) == Some(rel)` implies `p == r` or `p` starts with `r/` (or `r` when `r` ends with `/`).
  - Symlink in intermediate component or leaf -> `Err(FsafeError::Symlink)`.
  - FIFO leaf in `read_private` -> returns `Err(FsafeError::SpecialFile)` immediately without blocking.
  - Hard-linked regular file (`nlink == 2`) with `require_single_link = true` -> `Err(FsafeError::HardLinked)`.
  - Foreign UID (`uid != euid`) and permissive modes (`0o644`, `0o755`) -> `NotOwner` / `PermissiveMode`.
  - `rename_exclusive` onto existing file or directory -> `Err(FsafeError::AlreadyExists)`.
  - `FaultHooks` failing at `AfterTempWrite` and `BeforeRename` -> original file intact, no temp leak.
  - `fd_path` / `Root::stable_path` after renaming the underlying directory -> resolves to the new path.
  - Zero fd-leak test: count open descriptors (`/dev/fd` on macOS, `/proc/self/fd` on Linux) before and after 100+ `Root` / `Container` / `write_atomic` / `read_file` iterations -> delta == `0`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-fsafe --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-fsafe -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-fsafe --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-fsafe --locked` -> all unit, security, fault-injection, zero-fd-leak, and `proptest` cases pass.

### Completion Criteria

- [x] All `noko-fsafe` modules implemented matching `formal/NokoSpec/Foundation/Fsafe.lean`
- [x] Zero crate-level `#![allow(unsafe_code)]`; every item-scoped `unsafe` has a `// SAFETY:` comment
- [x] Zero fd leaks, all symlink/FIFO/hardlink/exclusive-rename/fault-hook/proptest cases (including `Container::destroy()` replacement detection under the amended POSIX parent-directory threat model) pass under `--locked`
- [x] Every file strictly `< 1000` lines; `fmt`, `clippy`, and `nextest` exit `0`; Progress Log updated

---

## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)

Resolves `checkpointAmendment.blockers[0]` (`p0-03-noko-fsafe`, citing `design-docs/specs/architecture.md`, `impl-plans/active/p0-foundation-fs-flock.md`, `crates/foundation/noko-fsafe/src/tree.rs`, and `crates/foundation/noko-fsafe/src/root.rs`) via an additive contract clarification with no design revision and no `writePaths` expansion.

### 1. Parent-Directory Mutation Threat Model and POSIX TOCTOU Contract

This clarification aligns verbatim with `design-docs/specs/architecture.md` (§§3.1, 5.2), `design-docs/specs/design-lean-verification.md` (§§4.1, 7), and `impl-plans/active/p0-foundation-fs-flock.md` (Task 2):

- **Guaranteed POSIX protections**:
  - *Fd-pinned traversal & no symlink following*: Every relative walk below `Root` traverses component-by-component via `openat(..., O_NOFOLLOW | O_CLOEXEC)` from the pinned `Root` descriptor; ancestor directory renames above `Root` cannot escape the pinned directory, and intermediate/leaf symlinks are never followed on open (except explicitly configured root-owned symlinks under root-owned non-group/world-writable parents in `ensure_private_dir` / `walk_private`).
  - *Fd-bound inspection & I/O*: `read_file` and `read_private` open with `O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` (never blocking on FIFOs), validate `fstat` metadata on the opened descriptor, and bound reads on both `fstat.st_size` and streamed bytes; `seal_readonly` opens leaves with `O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC` and calls `fchmod` on the opened descriptor.
  - *Atomic file replacement (`Root::write_atomic`)*: Checking the existing destination via `statat(&parent.fd, leaf, SYMLINK_NOFOLLOW)` (rejecting existing symlinks, directories, and special files), creating an `O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC` temp file in the pinned `parent.fd`, writing + `fsync`-ing it, invoking `FaultHooks`, atomically renaming via `renameat(&parent.fd, temp, &parent.fd, leaf)`, and `fsync`-ing `parent.fd` (unlinking `temp` on pre-rename error) satisfies the contract. POSIX `renameat` atomically replaces the directory entry name without following a destination symlink and refuses to replace a directory with a regular file (`EISDIR`), so it cannot write through a symlink target.
  - *Pinned recursion & pre-unlink identity checks (`Root::remove_tree_contents`, `Container::destroy`)*:
    - `Root::remove_tree_contents` descends strictly through `open_dir` (`O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC`) checking `child.identity() == info.identity`, re-verifies `statat(&self.fd, name, SYMLINK_NOFOLLOW)` matching `(dev, ino)` (and `RegularFile` for files) before `unlinkat`, and uses `unlinkat(..., AtFlags::REMOVEDIR)` for directories and `unlinkat(..., AtFlags::empty())` for regular files. POSIX `unlinkat(..., 0)` never follows symlink targets and `unlinkat(..., REMOVEDIR)` only removes empty directories (`ENOTDIR`/`ENOTEMPTY` otherwise).
    - `Container::destroy` verifies `require_identity()` (`fstatat(&self.parent.fd, name, SYMLINK_NOFOLLOW)` matching `(dev, ino, Directory)`), removes contents strictly via the pinned `self.root` fd (`self.root.remove_tree_contents()`), re-verifies `require_identity()`, and unlinks via `unlinkat(&self.parent.fd, name, AtFlags::REMOVEDIR)`.
- **Explicit POSIX threat-model boundary (NOT a blocker)**:
  - Cross-UID tampering in parent directories is prevented by POSIX DAC (`0700` owner-only directories for private dirs and `Container`, plus sticky bit `1777` on shared temp directories).
  - Standard portable POSIX (macOS + Linux) provides no atomic `(dirfd, name, expected_dev, expected_ino)` conditional `unlinkat` or `renameat` syscall. Unconditional race freedom against a **concurrent same-UID (or privileged) actor** mutating the same parent directory in the micro-window between `fstatat(SYMLINK_NOFOLLOW)` verification and `unlinkat`/`renameat` is outside POSIX kernel capabilities and is **explicitly NOT required** by `noko-fsafe`.
  - No edits to `design-docs/specs/architecture.md` or `impl-plans/active/p0-foundation-fs-flock.md` are required or authorized; `writePaths` remain strictly `["crates/foundation/noko-fsafe/src", "crates/foundation/noko-fsafe/tests", "impl-plans/active/p0-03-noko-fsafe.md", "target", ".mise/cache"]`.

### 2. Scoped Verification Boundaries and Required Regression Test

- **Non-Unix stub (`src/sys_other.rs`)**: Clean `#[cfg(not(unix))]` stub parity returning `FsafeError::Unsupported` is required, verified by signature/export review against `src/lib.rs` and `src/{root,tree,private}.rs`. Cross-compiling to uninstalled non-Unix targets is NOT required on this macOS-only host (matching accepted sibling plan `p0-04-noko-flock`).
- **`EINTR` interruption handling**: Retrying `EINTR` via `sys_unix::retry`, `File::write_all`, and restarting directory enumeration in `tree::entries` on `Errno::INTR` satisfies the contract; live OS signal injection during `readdir`/`fsync` is NOT required.
- **Existing replacement-detection regression tests**: `crates/foundation/noko-fsafe/tests/container_races.rs` (`destroy_refuses_replaced_container_entry`) and `crates/foundation/noko-fsafe/tests/fsafe_security.rs` (`tree_rejects_leaf_replaced_during_hook`) already exercise detectable container and leaf replacement returning `Err(FsafeError::IdentityChanged)` without deleting the replacement entry; retain and verify them under `--locked`.
- **Done criteria**: Re-verify the existing implementation and test suite (including `additional_security.rs`, `container_races.rs`, and `fsafe_security.rs`) against all four Section 5 `--locked` verification commands, confirm zero Rust source files `>= 1000` lines and zero crate-level `#![allow(unsafe_code)]` / `std::env::var*`, mark all Section 5 Completion Criteria `[x]`, and record the final passing logs in Section 6.

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored for Wave 2 parallel execution after `p0-01-workspace-buildinfo-clock`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented lexical path and ownership policy, error and hook types, and preliminary Unix pinned-root, tree, private-file, container, and non-Unix stub operations with focused tests.
- The four scoped gates exited 0 on the current source; nextest ran 12 tests, all passing. Complete logs are retained under `tmp/impl-00a-p0-foundation-part-a/p0-03-noko-fsafe/`.
- Implementation remains in progress: container entry replacement race windows, comprehensive security coverage, interruption behavior for directory iteration and file synchronization, and non-Unix compilation require resolution or verification before completion.

### Session: 2026-11-28 (Step 6 Continuation)
- Added interrupted directory-read handling, leaf identity revalidation, and regression tests for entry replacement and fault hooks.
- Scoped check, format, clippy, and nextest gates passed; nextest ran 19 tests. Logs are in the plan-local evidence directory, continuation-04.
- Completion remains open: identity checks and subsequent name-based removal retain replacement races; container creation/destruction and atomic-write destination checks retain similar windows. Non-Unix compilation and complete interruption coverage remain unverified.

### Session: 2026-11-28 (Step 6 Second Continuation)
- Corrected interrupted directory enumeration to restart from a fresh iterator instead of returning a partial inventory after an iterator error. Direct interruption injection remains unverified.
- Scoped check, format, clippy and nextest passed; nextest ran 19 tests. Logs use the continuation-05 prefix in the plan-local evidence directory.
- POSIX name-based unlink and rename do not provide an expected-inode condition; the accepted verify-then-remove sequence cannot establish unconditional race freedom without a defined trusted-parent threat assumption. Non-Unix target compilation remains unverified.

### Session: 2026-11-28 (Step 6 Design Conflict Recheck)
- Rechecked the current source: all four scoped gates passed; nextest ran 19 tests with zero failures. Logs use the recheck-20261128 prefix in the plan-local evidence directory.
- Implementation remains incomplete: architecture requires TOCTOU safety, but the prescribed identity-check then name-based unlink leaves a replacement window; atomic destination validation has a similar window. A documented threat model or revised design is needed before this can be resolved safely.
- Non-Unix stub compilation remains unverified; only the aarch64-apple-darwin target is installed. No Rust source was changed during this recheck.

### Session: 2026-11-28 (Step 4 Checkpoint Amendment, Round 1)
- Added `## Amendment 2026-11-28 (blocked-wave-scope-or-contract, round 1)` clarifying the POSIX parent-directory mutation threat model (fd-pinned traversal, `O_NOFOLLOW`, `fstat`/`fchmod`, non-symlink-following `renameat`/`unlinkat`, pre-unlink `fstatat` identity verification, and the explicit POSIX limit for concurrent same-UID parent mutation) and host-only verification boundaries for `sys_other.rs` and `EINTR` retries, citing the existing `container_races.rs` and `fsafe_security.rs` replacement-detection tests. No design doc revision or `writePaths` expansion is needed.

### Session: 2026-11-28 (Step 6 Amendment Verification)
- Reviewed the implementation and non-Unix stub signatures against the amended contract; no source changes were needed. The same-UID parent mutation limitation remains as stated in the amendment.
- The four Section 5 gates passed; nextest ran 19 tests with zero failures. Complete logs use the `amendment-final-0` through `amendment-final-3` prefix in `tmp/impl-00a-p0-foundation-part-a/p0-03-noko-fsafe/`.
- Inspected source and test file lengths (maximum 366 lines), unsafe use and its safety comment, and ambient environment calls. Formal review and workflow finalization remain downstream.

### Session: 2026-11-28 (Step 6 Test Integrity Revision)
- Addressed FSAFE-TI-001 with deterministic and generated equal, child, trailing-slash and sibling-prefix `trim_root` cases, plus path-focused and valid multi-component generators while retaining arbitrary inputs and existing assertions.
- Fixed an initial proptest macro compilation error; the failed attempt logs use the `ti-001-` prefix. All four final Section 5 gates exited 0; nextest ran 20 tests, all passing. Complete logs: `tmp/impl-00a-p0-foundation-part-a/p0-03-noko-fsafe/ti-001-final-{check,fmt,clippy,nextest}.log`.
- All crate Rust files remain below 1000 lines. Independent review remains downstream.

### Session: 2026-11-28 (Step 6 Adversarial Revision)
- Addressed FSAFE-ADV-001 by validating relative components before atomic close-on-exec duplication; added descriptor flag regression coverage for root, empty and nested walks.
- Addressed FSAFE-ADV-002 by rejecting empty root and private-directory paths and preserving single-component relative private-file operations. Added empty-path, strict symlink and isolated relative-file regressions.
- Both focused regressions reproduced the prior defects in `adv-before-{cloexec,empty}.log`. After correcting formatting and test placement, all four Section 5 gates exited 0; nextest passed 23 tests. Complete logs: `tmp/impl-00a-p0-foundation-part-a/p0-03-noko-fsafe/adv-verified-{check,fmt,clippy,nextest}.log`. All Rust files remain below 1000 lines; independent review remains downstream.
