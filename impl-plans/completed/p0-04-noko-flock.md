# IMPL-00A Wave 2: noko-flock Implementation Plan

**Plan ID**: `p0-04-noko-flock`
**Status**: Completed (Wave 2 — Accepted in IMPL-00A)
**Parent Umbrella**: `impl-plans/active/p0-foundation-fs-flock.md`
**Depends On**: `p0-01-workspace-buildinfo-clock`
**Design Reference**: `design-docs/specs/architecture.md` (§§3.1, 5.2); `design-docs/specs/dependencies.md` (§§1, 2.2); `design-docs/specs/design-lean-verification.md` (§4.4); `formal/NokoSpec/Foundation/Flock.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-flock`: POSIX advisory `flock(2)` file locks (`LockFile`, `LockMode`, `lock_async`) and an injected per-process re-entrant `LockRegistry` using explicit `HeldToken` capability proofs and RAII `LockGuard`, matching `formal/NokoSpec/Foundation/Flock.lean`.

`Cargo.toml` (`[lints.rust] unsafe_code = "deny"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-01-workspace-buildinfo-clock`). This worker touches ONLY `noko-flock` source/test files and its own progress log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-flock/src`, `crates/foundation/noko-flock/tests`, `impl-plans/active/p0-04-noko-flock.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache` (gitignored Cargo/rustc/mise build and cache outputs)

### Non-Goals and Forbidden Actions

- Do NOT modify root `Cargo.toml`, `Cargo.lock`, `crates/foundation/noko-flock/Cargo.toml`, sibling crates, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, or `formal/NokoSpec/`.
- Do NOT use thread-local storage or process-global static registries; `LockRegistry` is explicitly constructed and injected.
- Do NOT add crate-level `#![allow(unsafe_code)]`; prefer 100% safe `rustix::fs::flock` (zero `unsafe` needed if `rustix` suffices).
- Do NOT call `std::env::var*` in `src/` (re-exec harness env markers belong strictly in `tests/` integration tests).

---

## 2. Repository Patterns and Formal Specs to Follow

- Authoritative Lean 4 model: `formal/NokoSpec/Foundation/Flock.lean:10-80` (`LockMode`, `LockEntry`, `acquire`, `release`, `ValidRegistry`) and `Flock.lean:603-658` (`registryReleaseActions_perm`).
- Pre-scaffolded manifest and lints: `crates/foundation/noko-flock/Cargo.toml`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every file strictly `< 1000` lines).

---

## 3. Deliverables and Contracts

### Files

- `crates/foundation/noko-flock/src/lib.rs`: re-exports.
- `crates/foundation/noko-flock/src/error.rs`: `LockMode`, `FlockError` (`thiserror::Error`).
- `crates/foundation/noko-flock/src/file_unix.rs`: `#[cfg(unix)]` `LockFile` over `OwnedFd` + `rustix::fs::flock` (retrying `EINTR`, `O_CREAT | O_RDWR | O_CLOEXEC`, `0600`, `O_NOFOLLOW` in `open_at`).
- `crates/foundation/noko-flock/src/file_other.rs`: `#[cfg(not(unix))]` clean compiling stub returning `FlockError::Unsupported`.
- `crates/foundation/noko-flock/src/registry.rs`: pure `RegistryModel` (matching `Flock.lean`) + `LockKey`, `HeldToken`, `LockGuard`, `LockRegistry`.
- `crates/foundation/noko-flock/tests/flock_cross_process.rs`: cross-process re-exec exclusion, shared/exclusive matrix, re-entrancy, cancellation, zero-fd-leak, and `proptest` suites.

### Key Public Signatures

- `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum LockMode { Exclusive, Shared }`
- `FlockError`: `Cancelled`, `WouldBlock`, `InvalidHolder`, `Unsupported`, `Io(#[from] std::io::Error)`.
- `LockFile`: `open(path: &Path) -> Result<Self, FlockError>`, `open_at(dir_fd: BorrowedFd<'_>, name: &str) -> Result<Self, FlockError>`, `from_file(file: std::fs::File) -> Self`, `lock(&self, mode: LockMode) -> Result<(), FlockError>`, `try_lock(&self, mode: LockMode) -> Result<bool, FlockError>`, `pub async fn lock_async(&self, mode: LockMode, poll_interval: Duration, cancel: CancellationToken) -> Result<(), FlockError>`, `unlock(&self) -> Result<(), FlockError>`.
- `LockKey(PathBuf)` (with `LockKey::new(path: impl Into<PathBuf>) -> Self`, `path(&self) -> &Path`), `HeldToken` (`Clone`, bound to `(registry_id, key, holder_id)`), `LockGuard` (`token(&self) -> HeldToken`, `mode(&self) -> LockMode`, `key(&self) -> &LockKey`, RAII `Drop`), `LockRegistry`:
  - `pub fn new() -> Self` (also `Default`)
  - `pub fn try_acquire(&self, key: LockKey, mode: LockMode, held: Option<&HeldToken>) -> Result<Option<LockGuard>, FlockError>`
  - `pub async fn acquire(&self, key: LockKey, mode: LockMode, held: Option<&HeldToken>, cancel: CancellationToken) -> Result<LockGuard, FlockError>`

---

## 4. Key Pitfalls and Required Test Cases

- **Exact Lean 4 alignment (`Flock.lean`)**:
  - `acquire` rules: absent key -> acquire OS `flock(2)` and insert `depth = 1` (`AcquiredOs`); existing key with `e.mode != mode` -> `Contended` (even for the same holder—never silently upgrade/downgrade in-place); existing key with same mode and matching active `HeldToken` -> bump holder depth by 1 without re-calling OS `flock` (`Reentered`); existing `Shared` key with `held == None` -> add new holder with `depth = 1` without re-calling OS `flock` (`JoinedShared`); existing `Exclusive` key with `held == None` -> `Contended`.
  - Passing `held: Some(token)` whose `registry_id != self.id`, `token.key != key`, or whose `holder_id` is no longer active on `key` MUST return `Err(FlockError::InvalidHolder)`.
  - `Drop` on `LockGuard` decrements holder depth (removing holder when depth hits `0`); releases the underlying OS `flock(2)` and erases the registry key **if and only if** total holder depth hits `0` (independent of guard drop order).
  - Cancellation during contended `acquire` or `lock_async` MUST leave zero leaked registry entries and zero leaked fds, returning `Err(FlockError::Cancelled)`.
  - Do NOT hold the registry `Mutex` across `.await` points or blocking OS `flock` calls; notify waiters cleanly via `tokio::sync::Notify` when a key is released.
- **Test cases (input -> expected)**:
  - Cross-process test (`tests/flock_cross_process.rs` re-execing test binary): child holds `Exclusive` -> parent `try_lock` returns `Ok(false)` -> child exits -> parent `lock_async` acquires cleanly.
  - Shared/Exclusive matrix across two independent `LockFile` handles: `Shared + Shared` succeeds; `Shared + Exclusive` contends; `Exclusive + Shared` contends; `Exclusive + Exclusive` contends.
  - Re-entrant `LockRegistry::acquire` with `guard.token()` -> succeeds immediately without blocking; out-of-order guard drop -> OS lock remains held until last guard drops, then released immediately.
  - Forged/stale/cross-registry `HeldToken` -> `Err(FlockError::InvalidHolder)`.
  - Same-holder `Shared` -> `Exclusive` attempt -> contended (times out / cancels cleanly without deadlock).
  - Cancellation during contended `acquire` / `lock_async` -> `Err(FlockError::Cancelled)` and registry entry count returns cleanly to baseline.
  - `proptest` on `RegistryModel`: arbitrary acquire/release permutations preserve `ValidRegistry`, frame isolation across distinct keys, and release OS lock iff the final token drops.
  - Zero fd-leak test: open fd count delta == `0` after 100+ `LockFile` and `LockRegistry` acquire/drop cycles.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-flock --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-flock -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-flock --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-flock --locked` -> all unit, cross-process, cancellation, zero-fd-leak, and `proptest` cases pass.

### Completion Criteria

- [x] `LockFile` (Unix + non-Unix stub) and `LockRegistry` / `HeldToken` / `LockGuard` implemented matching `formal/NokoSpec/Foundation/Flock.lean`
- [x] Zero crate-level `#![allow(unsafe_code)]`; zero `std::env` in `src/`
- [x] Cross-process, shared/exclusive, re-entrancy, cancellation, zero-fd-leak, and `proptest` suites pass under `--locked`
- [x] Every file strictly `< 1000` lines; `fmt`, `clippy`, and `nextest` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored for Wave 2 parallel execution after `p0-01-workspace-buildinfo-clock`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented the Unix lock file, non-Unix stub, injected registry and pure transition model, with scoped integration and property tests.
- Final locked library check, format check, clippy, and nextest passed; nextest ran 10 tests with zero failures. Complete logs are in `tmp/impl-00a-p0-foundation-part-a/p0-04-noko-flock/verified-{check,fmt,clippy,nextest}-02.log`.
- All crate Rust files are below 1000 lines. Only the host Unix target is installed, so the non-Unix stub was not cross-compiled.
- Formal reviews and workflow finalization remain downstream.

### Session: 2026-11-28 (Step 6 Fresh Verification)
- Reviewed the current implementation against the assigned plan and formal transitions; no source correction was identified.
- Fresh locked check, format, clippy, and nextest gates passed on the shared working tree; nextest ran 10 tests with zero failures. Logs: `tmp/impl-00a-p0-foundation-part-a/p0-04-noko-flock/step6-fresh-{check-20261128-b,fmt-20261128,clippy-20261128,nextest-20261128}.log`.
- Independent review and workflow finalization remain downstream; the non-Unix stub has not been cross-compiled.
