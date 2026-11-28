# IMPL-00B Wave 2: noko-procrun Implementation Plan

**Plan ID**: `p0-10-noko-procrun`
**Status**: Ready (Wave 2 — IMPL-00B Owner-Authorized)
**Parent Umbrella**: `impl-plans/active/p0-foundation-sqlite-process.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§§1.2, 3.1, 3.8, 5.2, 7.1); `design-docs/specs/dependencies.md` (§§1, 2.2); `design-docs/specs/design-verification-cutover.md` (`P5`)

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-procrun`, the argv-only bounded subprocess runner with process-group isolation, kill barrier, bounded kill-deadline pipe draining (`P5`), inherited `ExtraFiles` (`fd 3+`), and `InteractiveChild` session handle. Its `ProcessRunner` trait and `CommandSpec` / `RunResult` / `ProcrunError` types are consumed by Wave 3 (`p0-17-noko-kinko`).

`Cargo.toml` (`[lints.rust] unsafe_code = "deny"`, `[lints.clippy] all = "deny"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `crates/foundation/noko-procrun/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-procrun/src`, `crates/foundation/noko-procrun/tests`, `impl-plans/active/p0-10-noko-procrun.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- NEVER invoke `/bin/sh -c` or any shell interpolation.
- NEVER use crate-level `#![allow(unsafe_code)]`; narrow item-scoped `#[allow(unsafe_code)]` with an explicit `// SAFETY:` comment is permitted ONLY for Unix `tokio::process::Command::pre_exec` calling async-signal-safe `setpgid(0, 0)` and `dup2`/`fcntl(F_SETFD, 0)` for `extra_files` (`fd 3+`).
- NEVER call `std::env::{var, var_os, vars, vars_os, set_var}` in `src/` (`noko-archtest` `EnvIsolation`): configure child environments via `tokio::process::Command::{env_clear, env_remove, envs}` directly, and keep `CommandSpec::resolve_env(&self, parent: &[(String, String)])` pure.
- Do NOT implement Seatbelt/Bubblewrap/container sandboxing (`noko-sandbox`, Phase 6).

---

## 2. Repository Patterns to Follow

- Unix/non-Unix platform module split and narrow audited `unsafe`: `crates/foundation/noko-fsafe/src/{lib.rs,sys_unix.rs,sys_other.rs}`.
- Shared UTC timestamp type: `noko_clock::InstantUtc` (`crates/foundation/noko-clock/src/lib.rs:10`).
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-procrun/src/{lib.rs,error.rs,command.rs,runner_unix.rs,runner_other.rs,proctree.rs,interactive.rs}` and integration tests under `crates/foundation/noko-procrun/tests/`.

1. **`error.rs`**:
   - `#[derive(Debug, thiserror::Error)] pub enum ProcrunError`: `InvalidCommand(String)`, `Timeout`, `Cancelled`, `OwnershipLost`, `Launch(std::io::Error)`, `Io(std::io::Error)`, `Cleanup(String)`, `Unsupported`.
2. **`command.rs`** (pinned contract consumed by Wave 3 `p0-17-noko-kinko`):
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum StreamKind { Stdout, Stderr }`.
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Default)] pub enum TerminationProfile { #[default] TerminateGroup, AwaitOwner, KillGroupAlways }`.
   - `pub struct CommandSpec`:
     - `pub path: PathBuf` (absolute, no NUL)
     - `pub args: Vec<String>` (no NUL)
     - `pub env: Vec<(String, String)>` (keys non-empty, no `=`, no NUL; values no NUL)
     - `pub inherit_env: bool`
     - `pub unset_env: Vec<String>` (explicit `env` overrides win over `unset_env`)
     - `pub dir: Option<PathBuf>` (no NUL)
     - `pub stdin: Option<Vec<u8>>` (streamed in 16 KiB chunks, then closed)
     - `#[cfg(unix)] pub extra_files: Vec<std::os::fd::OwnedFd>` (mapped deterministically to child descriptors `fd 3 + i`; omitted or unit placeholder on non-Unix)
     - `pub termination: TerminationProfile`
     - `pub deadline: Option<noko_clock::InstantUtc>`
     - `pub stdout_limit: Option<u64>`, `pub stderr_limit: Option<u64>`, `pub output_limit: Option<u64>`
     - `pub on_line: Option<Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>>`
     - `pub on_chunk: Option<Arc<dyn Fn(StreamKind, &[u8]) + Send + Sync>>`
   - `CommandSpec::new(path: impl Into<PathBuf>) -> Self` (sensible defaults: `inherit_env: true`, `TerminationProfile::TerminateGroup`, empty vectors, `None` caps/callbacks).
   - `CommandSpec::validate(&self) -> Result<(), ProcrunError>` (rejects relative `path`, NUL in `path`/`args`/`env`/`unset_env`/`dir`, empty env key, env key containing `=`).
   - `CommandSpec::resolve_env(&self, parent: &[(String, String)]) -> Vec<(String, String)>` (pure: when `inherit_env`, starts from `parent`, drops `unset_env` keys, then applies explicit `env` overrides so explicit `env` wins over `unset_env`; when `!inherit_env`, returns explicit `env` deduplicated last-wins).
   - `#[derive(Debug, Clone, Default, PartialEq, Eq)] pub struct RunResult`: `pub stdout: Vec<u8>`, `pub stderr: Vec<u8>`, `pub exit_code: i32` (`128 + sig` for signaled exits), `pub signaled: bool`, `pub stdout_retained_bytes: u64`, `pub stdout_invalid_utf8: bool`, `pub truncated: bool`, `pub survivors: usize`.
3. **`lib.rs`**:
   - `pub trait ProcessRunner: Send + Sync { fn run<'a>(&'a self, spec: CommandSpec, cancel: CancellationToken) -> Pin<Box<dyn Future<Output = Result<RunResult, ProcrunError>> + Send + 'a>>; }` (object-safe `Arc<dyn ProcessRunner>` for `noko-kinko`!).
   - `#[derive(Debug, Clone, Default)] pub struct SystemProcessRunner` implementing `ProcessRunner`, plus helper `SystemProcessRunner::spawn_interactive(&self, spec: CommandSpec) -> Result<InteractiveChild, ProcrunError>`.
4. **`proctree.rs` & `runner_unix.rs`**:
   - Pre-dispatch deadline check: if `cancel.is_cancelled()` -> `Err(Cancelled)`; if `spec.deadline` is already in the past (`<= Utc::now()`) -> `Err(Timeout)` with zero spawns.
   - Child env configuration WITHOUT `std::env`: if `!spec.inherit_env` call `cmd.env_clear()` then `cmd.envs(...)`; if `spec.inherit_env`, call `cmd.env_remove(k)` for each `k` in `unset_env` then `cmd.envs(...)` (so explicit `env` wins over `unset_env`).
   - Narrow `#[allow(unsafe_code)]` with `// SAFETY:` ONLY in `pre_exec`:
     - Call async-signal-safe `libc::setpgid(0, 0)` to place child in its own process group (`pgid == pid`).
     - Map `extra_files` cleanly to `fd 3 + i` (handling fd-collision staging via temporary dup above `3 + n` if any source fd overlaps `3..3+n`, then `dup2` into `3 + i` and clearing `FD_CLOEXEC`, closing temporaries — all async-signal-safe syscalls only, zero allocations inside `pre_exec`!).
   - Concurrent stdin streaming (16 KiB chunks, ignoring `BrokenPipe` if child exits early, then dropping stdin to send EOF) and concurrent stdout/stderr draining:
     - `stdout_limit` / `stderr_limit`: retain at most cap bytes in buffer while continuing to drain pipe to EOF so child NEVER blocks on `SIGPIPE` or full pipe buffer; still invoke `on_chunk`/`on_line` cleanly.
     - `output_limit`: when total stdout+stderr bytes exceed `output_limit`, mark `truncated = true` and trigger termination profile early!
   - Termination profiles & kill barrier (`proctree.rs`):
     - `TerminateGroup`: send `SIGTERM` to process group (`-pgid`) -> grace window (e.g., 200 ms) -> `SIGKILL` process group (`-pgid`) -> poll `kill(-pgid, 0)` until `ESRCH` (quiescent, bounded wait) to compute `survivors`; also sweep `-pgid` with `SIGKILL` after normal leader exit to eliminate orphaned grandchildren!
     - `AwaitOwner`: signal leader pid only (`SIGTERM` -> grace -> `SIGKILL`).
     - `KillGroupAlways`: immediately `SIGKILL` `-pgid` on exit/timeout/cancel/limit, wait quiescent, reap leader.
   - **Bounded kill-deadline output drain (`P5`)**: after termination (`SIGKILL`), bound stdout/stderr pipe drain to a short kill-drain deadline (e.g., 500 ms) so an unkillable or inherited-fd holder can NEVER hang `run` indefinitely.
   - Reap leader via `child.wait()`, set `exit_code` (`128 + sig` and `signaled = true` on Unix signal exit), `stdout_retained_bytes`, `stdout_invalid_utf8 = std::str::from_utf8(&stdout).is_err()`, and `survivors`.
5. **`interactive.rs`**:
   - `pub struct InteractiveChild`: wraps spawned child in its own process group (`setpgid(0, 0)`), exposes `write_stdin(&mut self, data: &[u8])`, `close_stdin(&mut self)`, `read_stdout_line(&mut self)` / `take_stdout()` / `take_stderr()`, `shutdown(&mut self, grace: Duration)`, and `Drop` best-effort `SIGKILL` of `-pgid` so dropped handles never leak orphan trees.
6. **`runner_other.rs`**:
   - Clean compiling `#[cfg(not(unix))]` stub returning `Err(ProcrunError::Unsupported)`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Zero heap allocations or locks inside `pre_exec` (post-fork before exec MUST call only async-signal-safe `libc` functions; pre-build the raw fd mapping array BEFORE calling `pre_exec`).
  - Handle `extra_files` fd collision! If an `OwnedFd` happens to have raw fd `4` while `extra_files[0]` wants `fd 3` and `extra_files[1]` wants `fd 4`, naive `dup2` can clobber an uncopied fd — stage colliding fds above `3 + len` first!
  - Always reap the child (`wait()`) before returning to avoid zombies.
  - On `Timeout` or `Cancelled`, MUST kill the process group AND wait for `survivors == 0` BEFORE returning `Err(Timeout)` / `Err(Cancelled)`.
  - Zero `std::env` calls anywhere in `crates/foundation/noko-procrun/src/`.
- **Test cases (input -> expected)**:
  - `CommandSpec::validate`: relative path `"echo"`, NUL in path/args/env/dir, empty env key `""`, env key `"A=B"` -> each returns `Err(ProcrunError::InvalidCommand(_))`.
  - `CommandSpec::resolve_env`: parent `[("A","1"), ("B","2")]`, `unset_env: ["A", "B"]`, `env: [("B","override")]` -> `"A"` removed, `"B" == "override"`.
  - Process-group kill barrier on cancel and deadline: child spawns background grandchild sleeping 60s (writing grandchild PID to temp file) -> on cancel or short deadline, `run` returns `Err(Cancelled)` / `Err(Timeout)` promptly AND BOTH child and grandchild PIDs are dead (`kill(pid, 0) == ESRCH`) before `run` returns.
  - Normal exit with straggler grandchild: child spawns sleeping grandchild holding stdout open and exits 0 -> `TerminateGroup` / `KillGroupAlways` sweeps `-pgid`, bounded kill-deadline drain (`P5`) finishes promptly, grandchild is dead (`survivors == 0`).
  - `stdout_limit`: child writes 256 KiB to stdout with `stdout_limit = Some(1024)` -> child exits `0` (does not block/SIGPIPE), `stdout.len() == 1024`, `stdout_retained_bytes == 1024`.
  - `output_limit`: child streams continuous output with `output_limit = Some(2048)` -> terminates early with `truncated == true` and `survivors == 0`.
  - `ExtraFiles`: create pipe, write `"hello-fd3"` to write end, pass read end in `extra_files[0]`, child reads `fd 3` (`cat <&3`) -> stdout equals `b"hello-fd3"`.
  - `InteractiveChild`: round-trip stdin/stdout lines, then `shutdown()` -> child process group terminated cleanly.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-procrun --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-procrun -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-procrun --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-procrun --locked` -> all validation, env, kill-barrier, `P5` drain, output-cap, `fd 3+`, and interactive tests pass.

### Completion Criteria

- [x] All modules (`lib`, `error`, `command`, `runner_unix`, `runner_other`, `proctree`, `interactive`) implemented with zero `#![allow(unsafe_code)]`, item-scoped `unsafe` ONLY in Unix `pre_exec` with `// SAFETY:`, and zero `std::env` in `src/`
- [x] `ProcessRunner`, `CommandSpec`, `RunResult`, `ProcrunError`, `StreamKind`, `TerminationProfile` match the Wave 3 `p0-17-noko-kinko` contract
- [x] Kill barrier (`survivors == 0`), `P5` bounded drain, output caps, and `fd 3+` inheritance verified
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md` §3.1, `p0-foundation-sqlite-process.md`, and `P5`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented the scoped process runner, platform stub, interactive lifecycle, and regression tests, including forced descriptor collision and an escaped pipe holder.
- Scoped library check, format check, Clippy, and nextest passed under `--locked` where applicable; nextest ran 11 tests successfully. A transient sccache failure on the first final check passed on retry. Complete logs are in `tmp/impl-00b-p0-foundation-part-b/p0-10-noko-procrun/`.
- Formal test-integrity, adversarial, and integration reviews and finalization remain downstream.

### Session: 2026-11-28 (Adversarial Review Revision)
- PROCRUN-ADV-001: bounded combined retained output and line buffering by `output_limit` while continuing pipe drains.
- PROCRUN-ADV-002: cleared process-group ownership after successful interactive shutdown; repeat shutdown is idempotent and Drop signals only owned groups.
- Both focused regressions failed before the fixes and passed afterward. Scoped check, fmt, clippy, nextest (13 passed), and noko-archtest nextest (13 passed) exited 0. Logs are in `tmp/impl-00b-p0-foundation-part-b/p0-10-noko-procrun/`. Independent re-review remains pending.
