# IMPL-02-CONT-v2 Wave 2: Subscription Usage, 9-Vendor Dispatch, Embeddable CLI, and Standalone Binary

**Plan ID**: `p2-10-usage-dispatch-cli-bin`
**Status**: Completed
**Parent Umbrellas**: `impl-plans/active/p2-aiagents-core-drivers.md`, `impl-plans/active/p2-aiagents-codex-antigravity.md`, `impl-plans/active/p2-aiagents-agent-cli-embed.md`
**Depends On**: `p2-05-agent-inproc`, `p2-09-codex-driver` (`p2-06-cli-drivers`, `p2-07-http-vendors`, and `p2-08-http-utilities` are already landed in HEAD)
**Design Reference**: `design-docs/specs/design-aiagents-acp.md` (§§1.1, 1.2, 5.5, 6, 7.2, 8.1 item 3); `design-docs/specs/command.md` (§5); `formal/NokoSpec/Agents/AgentDriverPolicy.lean` (lines 6–75)

---

## 1. Intent, Context, and Ownership

Complete Phase 2 AI Agents by implementing stdio-only subscription usage (`src/utilities/usage/`), the total injective 9-vendor `MultiVendorExecutor` dispatch root (`src/driver/dispatch/`), the embeddable `noko-cliargs`/`noko-buildinfo` CLI library (`src/cli/`), and the thin standalone composition root `bins/noko-ai-agents/src/main.rs` (`package = "noko-ai-agents-cli"`, `[[bin]] name = "noko-ai-agents"`), plus comprehensive library and compiled-binary integration tests. Runs alone in Wave 2 after Wave 1 (`p2-05-agent-inproc` and `p2-09-codex-driver`) completes.

### Write Ownership

- **writePaths**: `crates/ai-agents/noko-ai-agents/src/utilities/usage`, `crates/ai-agents/noko-ai-agents/src/driver/dispatch`, `crates/ai-agents/noko-ai-agents/src/cli`, `crates/ai-agents/noko-ai-agents/tests/cli_and_usage.rs`, `crates/ai-agents/noko-ai-agents/tests/cli_and_usage`, `bins/noko-ai-agents/src/main.rs`, `bins/noko-ai-agents/tests/cli_binary.rs`, `impl-plans/active/p2-10-usage-dispatch-cli-bin.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT use `clap`, `reqwest`, or `async-trait`; use landed `noko-cliargs` (`Scanner`, `Token`, `classify_arg`) and `noko-buildinfo::format_version("noko-ai-agents")`.
- Do NOT implement OpenCode (exact 9 vendors in `AgentDriverPolicy.lean` only).
- Do NOT call `std::env::*` anywhere inside `crates/ai-agents/noko-ai-agents/src/` (`bins/noko-ai-agents/src/main.rs` is the ONLY composition root that snapshots `std::env::vars()` and `std::env::args()`).
- Do NOT use `"gateway"` in ANY user-facing help, usage, version, CLI prose, or error output (`D12`; verified by `noko-archtest`).
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `src/lib.rs`, `src/agent/`, `src/inproc/`, `src/driver/codex/`, `AGENTS.md`, `CLAUDE.md`, `mise.toml`, `formal/NokoSpec/`, or Phase 0/Phase 1 crates; keep every `.rs` file strictly `< 1000` lines; do NOT use worktrees, branch switches, or concurrent git commands.
- Perform fresh reads before editing any file, verify pre/post changes cleanly, and edit only this plan's Progress Log.

---

## 2. Repository Patterns to Follow

- `noko-cliargs` scanner & `--` terminator barrier: `crates/foundation/noko-cliargs/src/scanner.rs:1-123`.
- `noko-buildinfo::format_version("noko-ai-agents")`: `crates/foundation/noko-buildinfo/src/lib.rs:29-42`.
- `noko-acp::StreamTransport`, `TransportDecorator`, `Client::negotiate`, `V2TurnTracker`, `V2StateUpdate`, `AcpError`: `crates/sdk/noko-acp/src/{transport,client,in_process,types/v2,wire}.rs`.
- Landed drivers & utilities: `crates/ai-agents/noko-ai-agents/src/driver/{claudecode,cursor,antigravity,openai,anthropic,gemini,openrouter,cursorapi,codex,lineexchange,httpturn}/`, `crates/ai-agents/noko-ai-agents/src/utilities/{models,decisions,transcription}/`.
- `noko-archtest` `GatewayBan`, `EnvIsolation`, and `FileLengthLimit`: `crates/tooling/noko-archtest/src/scan.rs:169-215,381-438`.

---

## 3. Deliverables and Pinned Contracts

### 3.1 Stdio-Only Subscription Usage (`crates/ai-agents/noko-ai-agents/src/utilities/usage/`)

- `pub enum UsageWindowKind { FiveHour, Weekly, Other(u64) }`.
- `pub struct UsageWindow { pub kind: UsageWindowKind, pub minutes: u64, pub utilization_pct: f64, pub resets_at: Option<String>, pub limit_hit: bool }`.
- `pub struct SubscriptionUsage { pub vendor: Vendor, pub status: String, pub limit_hit: bool, pub next_reset_at: Option<String>, pub windows: Vec<UsageWindow> }`.
- `pub async fn subscription_usage(vendor: Vendor, protocol_version: &str, executable: Option<&str>, env: &EnvMap, clock: Arc<dyn Clock>, cancel: CancellationToken) -> Result<SubscriptionUsage, AgentError>`:
  - Checks `protocol_version == "1.0"` first (`AgentError::UnsupportedProtocolVersion`); rejects vendors where `!vendor.supports_usage()` with `AgentError::UnsupportedCapability { code: -32040, .. }`.
  - **Stdio-only (ZERO credential file reads, ZERO HTTP calls)**:
    - `Vendor::ClaudeCode`: resolves executable via `env::resolve_vendor_executable`, spawns via `driver::lineexchange::LineExchange`, sends `control_request: get_usage`, parses response.
    - `Vendor::Codex`: resolves executable via `env::resolve_vendor_executable`, calls `driver::codex::appserver::read_rate_limits(&exe, env, clock, cancel).await?`, and normalizes the returned JSON payload in `utilities::usage`.
  - Classifies `300`-minute window -> `FiveHour`, `10080`-minute window -> `Weekly`, others -> `Other(mins)`, deriving `status`, `limit_hit`, and earliest `next_reset_at`.

### 3.2 Total 9-Vendor Dispatch (`crates/ai-agents/noko-ai-agents/src/driver/dispatch/`)

- `pub struct MultiVendorExecutor`: holds all 9 concrete drivers (`ClaudeCodeDriver`, `CodexDriver::new(clock.clone())`, `CursorDriver`, `AntigravityDriver`, `CursorApiDriver::new(transport.clone(), clock.clone())`, `OpenAiDriver::new(...)`, `AnthropicDriver::new(...)`, `GeminiDriver::new(...)`, `OpenRouterDriver::new(...)`).
  - `pub fn new(transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock>) -> Self`
  - `pub fn with_default_transport(clock: Arc<dyn Clock>) -> Self`
- Implements `Executor`: exhaustive `match config.vendor` dispatching all 9 `Vendor` variants 1-to-1 (`AgentDriverPolicy.lean:dispatch_total_and_injective`).

### 3.3 Embeddable CLI Library (`crates/ai-agents/noko-ai-agents/src/cli/`)

Split cleanly across `mod.rs`, `args.rs`, `client.rs`, `server.rs`, `commands.rs` (each strictly `< 1000` lines):
- `pub struct CliIo { pub stdin: Box<dyn AsyncRead + Send + Unpin>, pub stdout: Box<dyn AsyncWrite + Send + Unpin>, pub stderr: Box<dyn AsyncWrite + Send + Unpin> }`.
- `pub async fn run(args: Vec<String>, env: EnvMap, io: CliIo, cancel: CancellationToken) -> i32` (plus testable `run_with_executor(..., executor: Arc<dyn Executor>, transport: Arc<dyn StreamingHttpTransport>, clock: Arc<dyn Clock>) -> i32`).
- Global & subcommand parsing via `noko_cliargs::Scanner` (`--help`/`-h`/`--version` -> stdout + exit `0`; `--` passthrough; leading-dash value guards -> exit `2`; zero `"gateway"` in help/version/errors):
  - Subcommands: `server`, `client`, `readiness`, `models`, `subscription-usage`, `transcribe`, `decide`.
  - Exit codes: `0` (success / `end_turn` / ready / help / version), `1` (runtime / RPC / unavailable / non-`end_turn`), `2` (usage error).
- **`client` mandatory contracts (`client.rs`)**:
  - `--permission <cancel|allow|reject>` configures `PermissionResponder` (valid in BOTH embedded and external `--agent` modes); `--permissions <none|ask>` configures embedded hosted agent permission mode.
  - **Mandatory exit-2 rule**: combining `--permissions` and `--agent` in **EITHER flag order** MUST fail at parse time with exit code `2` and stderr containing `UsageError: --permissions cannot be combined with --agent` **BEFORE spawning any child or opening any ACP session** (`AgentDriverPolicy.lean:permissions_with_agent_rejected`).
  - **Prompt & multimodal precedence**: `--prompt-blocks -` reads a non-empty JSON array of ACP `ContentBlock`s from `stdin` (non-array or empty -> exit `2`) and **takes precedence over** co-supplied `--prompt`, `--image`, `--image-data` without error. Otherwise `--prompt <text>` is required (`--prompt -` reads full UTF-8 stdin; invalid UTF-8 -> exit `2`), with repeatable `--image <path>` and `--image-data <mimeType>:<base64>` appended as ACP `Image` blocks after the text block.
  - **Resume metadata**: embedded mode passes `_meta.<key>.vendorSessionId = <id>` keyed by **negotiated** ACP version (`agentGateway` for v1, `io.github.tacogips/agentGateway` for v2); external `--agent` suppresses `vendorSessionId` from `session/new`.
  - **Negotiation & execution (consuming `p2-05` v2 contract)**: default v1 (`initialize` -> `session/new` -> blocking `session/prompt`, exit `0` iff `stopReason == "end_turn"`); `--acp-version 2` calls `client.negotiate` (v2 with v1 fallback; v2 subscribes via `UpdateHub` + `V2TurnTracker`, collects until `state_update(idle)`, parses `V2StateUpdate`: `stopReason == "end_turn"` -> exit `0`; `stopReason == "error"` parses embedded `error` as `noko_acp::wire::AcpError` and writes `agent error <code>: <message>\n` to `io.stderr` -> exit `1`; any other non-`end_turn` stopReason -> exit `1`).
  - **Embedded vs external & echo wire decorator**: embedded runs `inproc::Host` (no self-reexec); external `--agent <path>` resolves `<path>` on `env["PATH"]` (default `/usr/bin:/bin`), spawns via `spawn_piped_group` passing args after `--`, attaches directly to `noko_acp::StreamTransport` (`64 MiB` default), and relays child `stderr` directly to `io.stderr`. BOTH modes wrap client transport with an `echo` `TransportDecorator` writing each incoming NDJSON frame verbatim + `\n` to `io.stdout` in arrival order before connection processing; all diagnostics, agent errors, child stderr, and unwrapped `CodexError::HomeKept` warnings go strictly to `io.stderr`. Bounded `10s` teardown runs even on `cancel` (`Host::close(10s)` or external stdin close -> wait -> `terminate_process_group`).
- **`server` (`server.rs`)**: runs dual-stack `noko_acp::Server` over `StreamTransport` (stdio) with `Agent::attach_conn`, closing `Agent` and draining `Conn` cleanly on EOF/cancel, writing any unwrapped `CodexError::HomeKept` to `io.stderr`.

### 3.4 Standalone Binary Composition Root (`bins/noko-ai-agents/src/main.rs`)

- Thin composition root ONLY:
  1. Snapshots `EnvMap` once via `std::env::vars().collect()` and args via `std::env::args().skip(1).collect()`.
  2. Installs Unix `SIGINT`/`SIGTERM`/`SIGHUP` (and `ctrl_c`) signal handler cancelling a root `CancellationToken` (allowing `cli::run`'s 10s teardown grace).
  3. Delegates to `noko_ai_agents::cli::run(...)` and exits via `std::process::ExitCode::from(code as u8)`.

---

## 4. Key Pitfalls and Test Cases

- **Pitfalls**:
  - Checking `--permissions` + `--agent` ONLY after spawning or only when `--agent` precedes `--permissions` violates `AgentDriverPolicy.lean:permissions_with_agent_rejected`; parse ALL flags first and check `has_permissions && has_agent` before ANY I/O.
  - `noko_cliargs::Scanner::consume_value(true)` (`crates/foundation/noko-cliargs/src/scanner.rs:94-104`) rejects bare `"-"` because `"-".starts_with('-') == true`; options accepting the stdin sentinel `"-"` (`--prompt -`, `--prompt-blocks -`) MUST explicitly accept `Token::Positional("-")` (via `scanner.peek()`) before calling `consume_value(true)` to reject other leading-dash values.
  - Using `eprintln!`/`println!` directly inside `src/cli/` instead of writing to `CliIo.{stdout,stderr}` breaks stdout/stderr wire isolation and makes tests nondeterministic.
  - Failing to format `CodexError::HomeKept { dir, reason }` to `io.stderr` on teardown hides credential recovery paths.
  - Leaving `"gateway"` in `--help`, `--version`, or any error string trips D12 and `noko-archtest` `GatewayBan`.
  - If `tests/cli_and_usage.rs` grows near 900 lines, convert it cleanly into `tests/cli_and_usage/main.rs` + submodules (deleting `tests/cli_and_usage.rs`) so every `.rs` file stays strictly `< 1000` lines and `--test cli_and_usage` stays intact.
- **Required Test Cases (`crates/ai-agents/noko-ai-agents/tests/cli_and_usage[.rs|/main.rs]` and `bins/noko-ai-agents/tests/cli_binary.rs`)**:
  - `MultiVendorExecutor` -> dispatches all 9 `Vendor` variants distinctly (total & injective).
  - `subscription_usage` -> Claude Code `control_request: get_usage` and Codex `account/rateLimits/read` over mock stdio scripts classify `300m` `FiveHour`, `10080m` `Weekly`, `Other`, `limitHit`, `nextResetAt`; non-usage vendors return `-32040`; zero credential/network access.
  - `cli::run` `client` flag parser (`proptest` + unit):
    - `--permissions ask --agent /bin/true` AND `--agent /bin/true --permissions ask` -> BOTH exit `2` with `UsageError: --permissions cannot be combined with --agent` and ZERO spawns/sessions.
    - `--permission allow --agent <mock>` -> valid.
    - `--prompt-blocks -` overrides co-supplied `--prompt`/`--image`; empty/non-array JSON -> exit `2`; `--prompt -` invalid UTF-8 -> exit `2`.
    - Embedded `--session-id` emits `agentGateway.vendorSessionId` on v1 and `io.github.tacogips/agentGateway.vendorSessionId` on v2; external `--agent` omits `vendorSessionId`.
    - `--acp-version 2` negotiates v2, handles v2 embedded `state_update(idle, stopReason: "error", error: { code, message })` by printing `agent error <code>: <message>` to `stderr` + exit `1`, handles `stopReason: "cancelled"` -> exit `1` with no `agent error`, and falls back cleanly to v1 against v1-only peer.
    - Raw incoming NDJSON frames echoed verbatim to `stdout` in arrival order; diagnostics, `agent error <code>: <message>`, and unwrapped `CodexError::HomeKept` go strictly to `stderr`; cancellation executes bounded teardown.
  - Subcommands (`server`, `readiness`, `models`, `subscription-usage`, `transcribe`, `decide`) exercised through `cli::run_with_executor`.
  - Compiled binary test (`bins/noko-ai-agents/tests/cli_binary.rs`): runs `env!("CARGO_BIN_EXE_noko-ai-agents")` for `--help` (exit `0`, zero `"gateway"`), `--version` (exit `0`, matches `VERSION`, zero `"gateway"`), `--permissions ask --agent /nonexistent` & `--agent /nonexistent --permissions ask` (both exit `2`), and `readiness --vendor openai` with explicit env (exit `0` when key set, exit `1` when unset).

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`; Wave 2 runs alone so package-level + `noko-archtest` gates are safe):
- `CARGO_TERM_QUIET=true cargo fmt -p noko-ai-agents -p noko-ai-agents-cli -- --check`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true cargo clippy -p noko-ai-agents -p noko-ai-agents-cli --all-targets --locked -- -D warnings`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-ai-agents -p noko-ai-agents-cli --locked`
- `CARGO_NET_OFFLINE=true CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-archtest --locked`

### Completion Criteria

- [x] `utilities::usage`, `driver::dispatch`, `cli`, and `bins/noko-ai-agents/src/main.rs` implemented with zero `clap`/`reqwest`/`async-trait`, zero `std::env` in library `src/`, zero `"gateway"` in user-facing output, and every `.rs` file `< 1000` lines.
- [x] All library and compiled-binary integration tests pass under `--locked` (including end-to-end v2 embedded error frame rendering via `p2-05` and Codex stdio usage via `p2-09`) and `noko-archtest` passes with 0 violations.
- [x] All 4 verification commands exit `0`; Progress Log updated below.

---

## 6. Progress Log

### Session: 2026-11-29
- **Status**: Planned (Wave 4 final integration child plan authored for `IMPL-02`).
- **Notes**: Completes Phase 2 AI Agents library and standalone CLI binary.

### Session: 2026-11-29 — Step 4 plan normalization (`IMPL-02-CONT-v2`)
- **Status**: Ready (Wave 2 after Wave 1 `p2-05-agent-inproc` and `p2-09-codex-driver`).
- **Notes**: Normalized against accepted `design-docs/specs/design-aiagents-acp.md` §§1.1, 5.3, 5.5, and 8.1; narrowed `dependsOn` to active Wave 1 plans (`p2-05-agent-inproc`, `p2-09-codex-driver`), pinned consumption of `p2-05` v2 `V2StateUpdate`/`AcpError` rendering and `p2-09` `CodexDriver::new` + `appserver::read_rate_limits`, and added `crates/ai-agents/noko-ai-agents/tests/cli_and_usage` to `writePaths` in case test splitting is needed to stay `< 1000` lines.

### Session: 2026-11-29 — Step 6 implementation
- **Status**: In progress; formal review and completion remain pending.
- **Notes**: Implemented usage, nine-vendor dispatch, CLI and binary entry points, and initial integration tests. The four scoped verification commands passed on the current Rust source: formatting, Clippy, 200 package tests, and 13 architecture tests (logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-10-usage-dispatch-cli-bin/check-agent-{fmt,clippy,nextest,archtest}-02.log`). Additional required CLI behavioral coverage and review of option and image handling remain outstanding; completion criteria remain unchecked.

### Session: 2026-11-29 — Step 6 final verification
- **Status**: Implementation submitted for downstream review; completion criteria remain pending formal review.
- **Notes**: Added CLI edge-case, usage, dispatch, and binary regressions, corrected image and prompt-block handling and chronological reset ordering. Final scoped formatting and Clippy passed; package nextest passed 215 tests and architecture nextest passed 13 tests. Complete logs are `tmp/impl-02-cont-v2-p2-aiagents/p2-10-usage-dispatch-cli-bin/check-agent-{fmt,clippy,nextest,archtest}-09.log`. Earlier runs recorded transient Codex timeouts (`check-agent-nextest-04.log`) and a mock-startup timeout (`check-agent-nextest-07.log`); the latter test startup allowance was corrected, with bounded teardown retained. Formal test-integrity, adversarial, and combined-tree integration review remain downstream.

### Session: 2026-11-29 — Test-integrity repairs
- **Status**: Repairs submitted for independent re-review.
- **Notes**: P210-TI-001 replaces the nonportable permission test with an external ACP mock verifying allow, reject, and cancel replies. P210-TI-002 asserts the Claude-specific dispatch flag; P210-TI-003 checks the compiled version against `VERSION`, the binary name, and Rust identifier. Final formatting and Clippy passed; package nextest passed 215 tests and architecture nextest passed 13 tests. Complete logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-10-usage-dispatch-cli-bin/ti-repair-final-{focused,fmt,clippy,nextest,archtest}.log`. An initial focused run exposed invalid mock options; adding required option names corrected the fixture (`ti-repair-focused.log`).

### Session: 2026-11-29 — Adversarial EOF repair
- **Status**: P210-ADV-001 repaired; independent re-review pending.
- **Notes**: Client echo transport signals EOF and read/output errors, and the v2 update loop drains queued updates before failing on EOF. Two external-peer regressions cover premature EOF and idle immediately followed by EOF. The pre-fix regression reproduced the hang (`tmp/impl-02-cont-v2-p2-aiagents/p2-10-usage-dispatch-cli-bin/adv001-prefixed-reproduction.log`). Post-fix focused tests passed 2/2, formatting and Clippy passed, package nextest passed 217/217, and architecture nextest passed 13/13. Complete logs: `tmp/impl-02-cont-v2-p2-aiagents/p2-10-usage-dispatch-cli-bin/adv001-final-{focused,fmt,clippy,nextest,archtest}.log`.

### Session: 2026-11-29 — Step 8 completion alignment (`IMPL-02-CONT-v2`)
- **Status**: Completed. Accepted through test-integrity, adversarial, and combined-tree integration review (`wave-009`; full-workspace verification logs in `tmp/impl-02-cont-v2-p2-aiagents/reconcile-wave-009/{fmt-workspace,clippy-workspace,nextest-workspace,nextest-noko-archtest}.log`). Ready for archive to `impl-plans/completed/p2-10-usage-dispatch-cli-bin.md`.
