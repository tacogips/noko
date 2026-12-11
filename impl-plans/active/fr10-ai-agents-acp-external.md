# Final Review 1.0: AI Agents (`noko-ai-agents`) Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-ai-agents-acp-external`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§3.2 `FR-11`; §3.3 `FR-18`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Fix two concurrency/cancellation defects in `noko-ai-agents` while splitting `driver/acp_external/mod.rs` (currently 926 lines) so every touched `.rs` file stays strictly `< 1000` lines:
1. **`FR-11`**: Remove the hardcoded non-resetting 120s turn deadline from `AcpSession::prompt` (retaining 120s for `setup::establish` handshake only) so turn lifetime is governed by the caller's `cancel` token / D18 watchdog; move `opencode::permission` and `client.request_question` awaits in `Handler::on_request` out of `noko_acp::conn::read_loop` via `Disposition::Run(Box::pin(async move { ... }))`.
2. **`FR-18(c)`**: Add a `-pgid` drop guard in `driver/proc/spawn.rs` so dropping a streaming subprocess future mid-flight terminates its child process group cleanly.

### Non-Goals & Guardrails
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Do NOT run live vendor smokes (`*_live.rs`); use synthetic fake ACP/subprocess fixtures only.
- Keep every touched `.rs` file strictly `< 1000` lines. Zero `std::env` reads in `noko-ai-agents`.

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-final-review-evidence`
- **Write Paths**:
  - `impl-plans/active/fr10-ai-agents-acp-external.md`
  - `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs`
  - `crates/ai-agents/noko-ai-agents/src/driver/acp_external/handler.rs`
  - `crates/ai-agents/noko-ai-agents/src/driver/proc/spawn.rs`
  - `crates/ai-agents/noko-ai-agents/tests/acp_external.rs`
  - `crates/ai-agents/noko-ai-agents/tests/proc_lineexchange.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-11` | `driver/acp_external/mod.rs`, `driver/acp_external/handler.rs`, `tests/acp_external.rs` | IMPLEMENTED |
| T2 | `FR-18(c)` | `driver/proc/spawn.rs`, `tests/proc_lineexchange.rs` | IMPLEMENTED |

### T1: Split `acp_external/handler.rs`, Remove Hardcoded 120s Turn Timeout, and Unblock `read_loop`
- **Target**: `crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs:38, 208-338, 693-741`, new `handler.rs`, `tests/acp_external.rs`
- **Imitate**: Existing submodule split in `crates/ai-agents/noko-ai-agents/src/driver/acp_external/{setup,handoff,opencode}.rs` and `noko_acp::Disposition::Run`.
- **Key points & pitfalls**:
  - Move `Handler` implementation (`on_request`, `on_notification`, permission/question dispatch helpers) into `crates/ai-agents/noko-ai-agents/src/driver/acp_external/handler.rs` (`mod handler;`) so `mod.rs` stays well below 800 lines.
  - Keep `TIMEOUT` (120s) on `setup::establish` handshake; remove the hardcoded 120s `tokio::time::sleep(TIMEOUT)` branch from `AcpSession::prompt` (`mod.rs:693-741`) so active turns run until completion or caller `cancel` cancellation.
  - In `Handler::on_request`, keep synchronous validation/admission checks inline, then return `Disposition::Run(Box::pin(async move { ... }))` whenever delegating to `opencode::permission(...)` or `client.request_question(...)`, ensuring `Update::Denied` reporting and cancellation propagation happen inside the returned future rather than blocking `noko_acp::conn::read_loop`.
- **Tests (`tests/acp_external.rs`)**:
  - Fake ACP agent streaming chunks past 120s (using `tokio::time::pause()` + `tokio::time::advance(Duration::from_secs(125))`) without triggering `cancel` -> completes normally; triggering `cancel` aborts promptly.
  - Fake ACP agent sends `session/request_permission` (or `session/request_question`) that awaits operator input, then sends `$/cancel_request` for that request ID -> handler's cancellation token fires while awaiting input (proving `read_loop` is NOT blocked).

### T2: Process-Group Drop Guard in `driver/proc/spawn.rs` (`FR-18(c)`)
- **Target**: `crates/ai-agents/noko-ai-agents/src/driver/proc/spawn.rs:32, 104-144`, `tests/proc_lineexchange.rs`
- **Key points & pitfalls**:
  - Attach a `#[cfg(unix)]` `Drop` guard holding `(pgid, child, disarmed)` to the spawned process group so dropping `run_streaming_lines` / streaming execution mid-flight sends `SIGKILL` to `-pgid` and `child.start_kill()`, disarming only after the child is confirmed exited/reaped.
  - Keep non-Unix compilation clean with `#[cfg(unix)]`.
- **Tests (`tests/proc_lineexchange.rs`)**:
  - Spawn a child that forks a sleeping grandchild in its process group, drop the streaming future mid-flight -> both child and grandchild terminate promptly without leaking.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-ai-agents-acp-external.log`:
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-ai-agents --test acp_external --test proc_lineexchange` -> must exit `0`.
- `wc -l crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs crates/ai-agents/noko-ai-agents/src/driver/acp_external/handler.rs crates/ai-agents/noko-ai-agents/src/driver/proc/spawn.rs` -> every file `< 1000` lines.
- `mise exec -- rustfmt --edition 2024 --check crates/ai-agents/noko-ai-agents/src/driver/acp_external/mod.rs crates/ai-agents/noko-ai-agents/src/driver/acp_external/handler.rs crates/ai-agents/noko-ai-agents/src/driver/proc/spawn.rs crates/ai-agents/noko-ai-agents/tests/acp_external.rs crates/ai-agents/noko-ai-agents/tests/proc_lineexchange.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**: Amended the scoped standalone `rustfmt` verification command to include `--edition 2024` matching workspace `Cargo.toml` (`edition = "2024"`). Do NOT create or modify `rustfmt.toml` or `Cargo.toml`.
- **Resume**: Rerun the amended `--edition 2024` `rustfmt` gate and focused `nextest` check on current source (preserving existing T1–T2 edits) and finalize the completion checklist.

## 5. Completion Criteria

- [x] `T1` and `T2` implemented with regression tests and negative controls.
- [x] `acp_external/mod.rs` split with every touched `.rs` file `< 1000` lines; zero `std::env`.
- [x] Focused `nextest` and `rustfmt --check` exit `0` and logs recorded under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-10: Implemented FR-11 and FR-18(c), including handler extraction, asynchronous operator requests, deadline removal, and process-group drop cleanup. Focused nextest passed 48 tests; cancellation and legacy deadline negative controls failed as expected. Plan-local logs and per-edit intentions are in `tmp/fr10-noko-1-0-final-review/fr10-ai-agents-acp-external/`. The exact standalone rustfmt command failed because it defaults to edition 2015; the scoped check with `--edition 2024` passed. The exact-command criterion remains open pending correction of the verification contract or authorized configuration. Formal review and final integration remain downstream.
- 2026-12-10: Reran the amended scoped checks on current source: nextest passed 48 tests, edition-2024 rustfmt passed, and all five touched Rust files are under 1000 lines. The deadline regression uses a real 122-second wait. Complete logs are in the plan-local evidence directory and appended to `target/IMPL-07/evidence/FINAL-REVIEW/fr10-ai-agents-acp-external.log`. Formal review and final integration remain downstream.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.
