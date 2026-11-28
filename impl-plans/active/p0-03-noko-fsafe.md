# IMPL-00A Wave 2: noko-fsafe Implementation Plan

**Plan ID**: `p0-03-noko-fsafe`
**Status**: Ready (Wave 2 — Parallelizable Foundation Crate)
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

- [ ] All `noko-fsafe` modules implemented matching `formal/NokoSpec/Foundation/Fsafe.lean`
- [ ] Zero crate-level `#![allow(unsafe_code)]`; every item-scoped `unsafe` has a `// SAFETY:` comment
- [ ] Zero fd leaks, all symlink/FIFO/hardlink/exclusive-rename/fault-hook/proptest cases pass under `--locked`
- [ ] Every file strictly `< 1000` lines; `fmt`, `clippy`, and `nextest` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored for Wave 2 parallel execution after `p0-01-workspace-buildinfo-clock`.
