# IMPL-02 Wave 2: Bounded Process Group Runner and Line Exchange

**Plan ID**: `p2-03-proc-lineexchange`
**Status**: In Progress
**Parent Umbrella**: `impl-plans/active/p2-aiagents-core-drivers.md`
**Depends On**: `p2-01-workspace-core-contracts`
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1 item 3, 5.2, 8.1 item 3)

---

## 1. Intent, Context, and Ownership

Implement native Rust Unix process-group subprocess lifecycle with independent per-stream `16 MiB`-bounded framing BEFORE line accumulation (`src/driver/proc/`) and bounded bidirectional line exchange (`src/driver/lineexchange/`) inside `crates/ai-agents/noko-ai-agents`, under `unsafe_code = "forbid"` with zero edits to `noko-procrun`. Runs in parallel with `p2-02`, `p2-04`, and `p2-05` in Wave 2 with strictly disjoint `writePaths`.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/driver/proc`, `crates/ai-agents/noko-ai-agents/src/driver/lineexchange`, `crates/ai-agents/noko-ai-agents/tests/proc_lineexchange.rs`, `impl-plans/active/p2-03-proc-lineexchange.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT modify `crates/foundation/noko-procrun/*`, `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/driver/mod.rs`, or sibling Wave 2 modules.
- Do NOT pair `noko_procrun::SystemProcessRunner` with `on_line = Some(...)` for streaming output (its `on_line` path accumulates an unterminated line without an independent per-line cap).
- Do NOT place a `16 MiB` framer in front of `codex app-server` stdout (`p2-09` attaches Codex stdout directly to `noko_acp::StreamTransport::new(..., 32 MiB)`); export reusable process-group teardown helpers for `p2-09` and `p2-06`.
- Do NOT use `unsafe`, shell execution (`sh -c`), or `std::env::*` anywhere under `src/`.

---

## 2. Repository Patterns to Follow

- Safe process-group spawning and kill sweep under `unsafe_code = "forbid"`: `crates/sdk/noko-google-auth/src/gcloud.rs` (`Command::process_group(0)` + `rustix::process::kill_process_group`).
- `noko-procrun` `CommandSpec` (with `on_line = None`): `crates/foundation/noko-procrun/src/lib.rs`.
- `noko-clock::Clock` cancellation-aware grace sleep: `crates/foundation/noko-clock/src/lib.rs`.

---

## 3. Deliverables and Pinned Contracts

### 3.1 Process Execution & Bounded Stream Framing (`crates/ai-agents/noko-ai-agents/src/driver/proc/`)

Split across `mod.rs`, `framer.rs`, `group.rs`, `spawn.rs`:
- Constants:
  - `pub const MAX_STREAM_LINE_BYTES: usize = 16 * 1024 * 1024;` (`16 MiB`)
  - `pub const STDERR_TAIL_BYTES: usize = 2 * 1024;` (`2 KiB`)
  - `pub const READ_CHUNK_BYTES: usize = 16 * 1024;` (`16 KiB`)
  - `pub const DEFAULT_KILL_GRACE: Duration = Duration::from_secs(2);`
- `pub enum StreamName { Stdout, Stderr }`
- `pub enum ProcessError { Spawn(String), Cancelled, Timeout, OutputLimitExceeded { stream: StreamName, limit: usize }, NonZeroExit { code: i32, stderr_tail: String }, Io(String) }`
- `pub struct BoundedLineFramer`:
  - `pub fn new(max_line_bytes: usize) -> Self`
  - `pub fn push_chunk(&mut self, chunk: &[u8]) -> Result<Vec<Vec<u8>>, usize>`: scans incoming `16 KiB` chunks incrementally, splitting on `b'\n'`, **rejecting BEFORE buffering more than `max_line_bytes`** even for a single unterminated record (returning `Err(limit)` immediately without allocating unboundedly).
  - `pub fn finish(&mut self) -> Result<Option<Vec<u8>>, usize>`: flushes non-empty final line on EOF.
- `pub struct StderrTail`: ring/rolling buffer retaining only the last `STDERR_TAIL_BYTES` (`2 KiB`) bytes, scrubbed via `noko_redact::Redactor` BEFORE truncation.
- `pub struct ProcessRequest { pub executable: String, pub args: Vec<String>, pub cwd: Option<PathBuf>, pub env: EnvMap, pub extra_env: ChildEnvironment, pub stdin: Option<Vec<u8>>, pub kill_grace: Duration, pub max_stdout_line_bytes: usize, pub max_stderr_line_bytes: usize }`.
- `pub struct ExitOutcome { pub exit_code: i32, pub stderr_tail: String }` (on Unix, signal termination maps to `128 + signal`).
- Reusable Unix process-group teardown helper (used by `cliturn`, `lineexchange`, `codex`, and `usage`):
  - `#[cfg(unix)] pub async fn terminate_process_group(pgid: u32, grace: Duration, clock: &dyn Clock)` using `rustix::process::{kill_process_group, test_kill_process_group, Pid, Signal}`: sends `SIGTERM`, waits up to `grace` via `clock.sleep` (polling `test_kill_process_group` to return early once empty), then escalates to `SIGKILL` and sweeps survivors.
- `pub async fn run_streaming_lines<F>(req: ProcessRequest, cancel: CancellationToken, clock: Arc<dyn Clock>, redactor: &Redactor, on_stdout_line: F) -> Result<ExitOutcome, ProcessError>` where `F: FnMut(Vec<u8>) -> Pin<Box<dyn Future<Output = Result<(), AgentError>> + Send>> + Send`:
  - Spawns argv-only `tokio::process::Command` with `env_clear().envs(...)`, `#[cfg(unix)] cmd.process_group(0)`, `Stdio::piped()` for stdin/stdout/stderr.
  - Writes `req.stdin` in `16 KiB` chunks then closes stdin (drops `ChildStdin`).
  - Reads `ChildStdout` and `ChildStderr` concurrently in `16 KiB` chunks into **two independent `BoundedLineFramer` instances** (`max_stdout_line_bytes`, `max_stderr_line_bytes`).
  - On overflow of EITHER `stdout` OR `stderr`, stops reading immediately before excess buffering, terminates the child process group (`SIGTERM -> grace -> SIGKILL`), reaps the child, and returns terminal `Err(ProcessError::OutputLimitExceeded { stream, limit })`.
  - On `cancel.cancelled()`, terminates the child process group, reaps the child, and returns `Err(ProcessError::Cancelled)`.
- `pub fn spawn_piped_group(executable: &str, args: &[String], cwd: Option<&Path>, env: &EnvMap, extra_env: &ChildEnvironment) -> Result<(tokio::process::Child, Option<u32>), ProcessError>`: shared argv-only, `env_clear`, `process_group(0)` spawner returning child + pgid for `codex app-server` (`p2-09`) and `cli client --agent` (`p2-10`).

### 3.2 Bounded Line Exchange (`crates/ai-agents/noko-ai-agents/src/driver/lineexchange/`)

- `pub struct LineExchange` wrapping a spawned process-group child (`spawn_piped_group`) with a `16 MiB` `BoundedLineFramer` on stdout and bounded `16 MiB` / `2 KiB` stderr drain task:
  - `pub async fn spawn(req: ProcessRequest, clock: Arc<dyn Clock>, redactor: Redactor) -> Result<Self, ProcessError>`
  - `pub async fn write_line(&mut self, line: &[u8], cancel: &CancellationToken) -> Result<(), ProcessError>`
  - `pub async fn read_line(&mut self, cancel: &CancellationToken) -> Result<Option<Vec<u8>>, ProcessError>`
  - `pub async fn close(self) -> Result<ExitOutcome, ProcessError>` (closes stdin, waits briefly, then `terminate_process_group`).

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Checking line length ONLY after seeing `\n` allows a hostile child emitting 100 MiB without `\n` to OOM before failing; `BoundedLineFramer::push_chunk` MUST reject as soon as `pending.len() + slice_to_nl.len() > max_line_bytes`.
  - Checking only `stdout` cap while leaving `stderr` unbounded violates the independent per-stream cap; BOTH streams MUST enforce independent `16 MiB` limits and trigger immediate group termination on overflow.
  - A child that spawns grandchildren holding stdout/stderr open will hang `wait()` unless the entire process group (`process_group(0)` + `kill_process_group`) is signalled and swept.
  - Redaction of `stderr_tail` MUST run BEFORE truncating to `2 KiB` so secrets spanning the `2 KiB` boundary are never partially exposed.
- **Test cases (`crates/ai-agents/noko-ai-agents/tests/proc_lineexchange.rs`)**:
  - `BoundedLineFramer` unit + `proptest` -> arbitrary chunk splits reproduce identical lines; exact `16 MiB` terminated record accepted; `16 MiB + 1` unterminated record fails immediately without allocating past cap.
  - Real Unix subprocess (`sh` or test helper binary/script) -> normal multi-line streaming turn succeeds with exit `0`.
  - Unterminated `> 16 MiB` `stdout` child -> returns `ProcessError::OutputLimitExceeded { stream: Stdout }`, terminates process group, completes promptly.
  - Unterminated `> 16 MiB` `stderr` child -> returns `ProcessError::OutputLimitExceeded { stream: Stderr }`, terminates process group, completes promptly.
  - Child emitting `> 2 KiB` stderr containing a registered secret spanning the tail boundary -> returns scrubbed `<= 2 KiB` tail containing zero secret substring.
  - Child ignoring `SIGTERM` + spawning grandchild -> `cancel` triggers `SIGTERM -> grace -> SIGKILL` on group, leaves zero surviving processes in pgid, returns `Cancelled`; killed-by-signal exit maps to `128 + signal`.
  - `LineExchange` -> request/response exchange over stdio succeeds; cancellation tears down process group cleanly.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; scoped strictly to owned files/target):
- `rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/driver/proc/*.rs crates/ai-agents/noko-ai-agents/src/driver/lineexchange/*.rs crates/ai-agents/noko-ai-agents/tests/proc_lineexchange.rs`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents --test proc_lineexchange --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents --test proc_lineexchange --locked`

### Completion Criteria

- [x] `src/driver/proc/` and `src/driver/lineexchange/` implement bounded process-group execution with zero `unsafe`, zero `std::env`, and every `.rs` file `< 1000` lines.
- [x] All unit, `proptest`, and subprocess lifecycle tests in `tests/proc_lineexchange.rs` pass under `--locked`.
- [x] All 3 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 2 parallel child plan authored for `IMPL-02`).
- **Notes**: Depends only on `p2-01-workspace-core-contracts`; disjoint from `p2-02`, `p2-04`, `p2-05`.

### Session: 2026-11-29 (Step 6 implementation)
- **Status**: Implementation complete; formal reviews and integration remain pending.
- **Changes**: Added bounded per-stream framing, process-group lifecycle and interactive exchange with cancellation and stderr redaction; added property and subprocess regression tests.
- **Verification**: Scoped rustfmt, offline locked Clippy and nextest passed; 13 tests passed. Complete logs: `tmp/impl-02-p2-aiagents/p2-03-proc-lineexchange/check-agent-{fmt,clippy,nextest}-2.log`.

### Session: 2026-11-29 (test-integrity revision)
- **Changes**: Strengthened redaction boundary, ordered streaming delivery, and cancellation process-group assertions for P2-03-TI-001, P2-03-TI-002, and P2-03-TI-003; published the separate group-test PID after the grandchild fork.
- **Verification**: Scoped rustfmt and offline locked Clippy passed; offline locked nextest passed 13 of 13 tests with no leaky report. Logs: `tmp/impl-02-p2-aiagents/p2-03-proc-lineexchange/ti-revision-fmt-2.log`, `ti-revision-clippy.log`, and `ti-revision-nextest.log` in the same directory. Independent review remains pending.

### Session: 2026-11-29 (adversarial revision)
- **Changes**: P2-03-ADV-001 preserves child outcomes after stdin BrokenPipe; P2-03-ADV-002 prioritizes cancellation before spawn, callbacks and exchange I/O. Added stdin and cancellation regressions.
- **Verification**: Scoped rustfmt and offline locked Clippy passed; offline locked nextest passed 18 tests without a leaky report on rerun. Logs: `tmp/impl-02-p2-aiagents/p2-03-proc-lineexchange/adv-final-fmt.log`, `adv-final-clippy.log`, and `adv-final-nextest-2.log` in the same directory. One earlier 18-pass run reported a leaky test; the diagnostic and final reruns did not reproduce it. Independent review remains pending.
