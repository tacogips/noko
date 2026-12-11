# Final Review 1.0: Foundation (`noko-acp`, `noko-procrun`, `noko-google-auth`, `noko-gitexec`) Implementation Plan

**Status**: In Progress
**Plan ID**: `fr10-foundation-procrun-acp-gitexec`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§3.2 `FR-10`; §3.3 `FR-18`, `FR-22`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Fix four independent correctness, cancellation, and subprocess-hygiene defects in core/SDK/foundation crates:
1. **`FR-18(a)` (`noko-acp`)**: Bound post-cancel `receiver.await` in `Conn::call_with_admission_cancel` with a 250ms grace timeout so a silent peer ignoring `$/cancel_request` cannot hang callers forever.
2. **`FR-18(b)` (`noko-procrun`)**: Drop parent copies of `spec.extra_files` immediately after `spawn`, kill `-pgid` on future drop before `ConfirmedStopped`, and cap `drain`'s `pending` line buffer when `on_line` is set with `output_limit: None`.
3. **`FR-10` (`noko-google-auth`)**: Accept `"hd"` and space-delimited (`%20`) `"scope"` values in OAuth loopback callbacks, ignore `conn.respond(400)` I/O errors from closed preconnect probes, and enforce one shared deadline across the 32-probe loop.
4. **`FR-22` (`noko-gitexec`)**: Bind validated single-file index staging via `GitPlumbing::stage_index_entry` using `update-index -z --index-info` so leading-`-` (`-notes.md`), comma (`notes,2026.md`), and combined (`-notes,2026.md`) filenames commit cleanly while keeping bare `["update-index", "-z", "--index-info"]` rejected by generic `GitPlumbing::try_from`.

### Non-Goals & Guardrails
- Do NOT modify `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, `.cargo/audit.toml`, `deny.toml`, `formal/**`, `testdata/parity/**`, or `impl-plans/records/p7-decisions.md`.
- Do NOT relax `GitPlumbing::try_from` to admit bare `["update-index", "-z", "--index-info"]` or weaken `commit::validate` / `prepare::oid` validation.
- Do NOT read `std::env` in any library crate. Preserve Linux compilation on `#[cfg(unix)]` code paths.
- Keep every touched `.rs` file strictly `< 1000` lines.

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-cli-commands-specialist-tui`
- **Write Paths**:
  - `impl-plans/active/fr10-foundation-procrun-acp-gitexec.md`
  - `crates/sdk/noko-acp/src/conn.rs`
  - `crates/sdk/noko-acp/tests/conn_races.rs`
  - `crates/foundation/noko-procrun/src/runner_unix.rs`
  - `crates/foundation/noko-procrun/tests/runner.rs`
  - `crates/foundation/noko-procrun/tests/shutdown_proof.rs`
  - `crates/sdk/noko-google-auth/src/callback.rs`
  - `crates/sdk/noko-google-auth/tests/callback.rs`
  - `crates/core/noko-gitexec/src/plumbing.rs`
  - `crates/core/noko-gitexec/src/process.rs`
  - `crates/core/noko-gitexec/src/prepare.rs`
  - `crates/core/noko-gitexec/tests/commit.rs`
  - `crates/core/noko-gitexec/tests/plumbing.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-18(a)` | `crates/sdk/noko-acp/src/conn.rs`, `tests/conn_races.rs` | NOT_STARTED |
| T2 | `FR-18(b)` | `crates/foundation/noko-procrun/src/runner_unix.rs`, `tests/runner.rs`, `tests/shutdown_proof.rs` | NOT_STARTED |
| T3 | `FR-10` | `crates/sdk/noko-google-auth/src/callback.rs`, `tests/callback.rs` | NOT_STARTED |
| T4 | `FR-22` | `crates/core/noko-gitexec/src/{plumbing,process,prepare}.rs`, `tests/{commit,plumbing}.rs` | NOT_STARTED |

### T1: `noko-acp` Post-Cancel Grace Timeout
- **Target**: `crates/sdk/noko-acp/src/conn.rs:229-250`, `tests/conn_races.rs`
- **Key points & pitfalls**:
  - After sending `$/cancel_request`, wrap `receiver.await` in `tokio::time::timeout(Duration::from_millis(250), receiver)`.
  - On timeout expiry, return `Err(cancelled_error())` and let `PendingGuard` remove the pending request ID without tearing down the whole connection.
- **Tests (`tests/conn_races.rs`)**:
  - `Conn::call` cancelled against a silent peer that ignores `$/cancel_request` -> returns cancelled error within `< 1s` without calling `Conn::close`.

### T2: `noko-procrun` Drop Guard, `extra_files` Close, and Bounded `on_line`
- **Target**: `crates/foundation/noko-procrun/src/runner_unix.rs:97-104, 130, 148-156, 220-248`, `tests/runner.rs`, `tests/shutdown_proof.rs`
- **Key points & pitfalls**:
  - Call `spec.extra_files.clear()` immediately after `spawn(&spec)?` succeeds so parent write/read ends close while the child is still running.
  - Attach a `Drop` guard holding `(pgid, child_handle, disarmed: bool)` that signals `-pgid` (`SIGKILL`) and calls `child.start_kill()` if dropped before `ConfirmedStopped`; disarm ONLY when `ConfirmedStopped` is reached OR ownership is explicitly transferred to `UnverifiedProcess`.
  - In `drain`, bound `pending` line buffer to `cap` (using `1024 * 1024` bytes default when both `cap` and `output_limit` are `None`), truncating/flushing safely so newline-free output cannot OOM.
- **Tests (`tests/runner.rs`, `tests/shutdown_proof.rs`)**:
  - Drop a running `SystemProcessRunner::run` future -> child and grandchild in process group terminate promptly.
  - Pipe FD passed in `extra_files` -> parent reader observes EOF as soon as child closes its FD while child keeps sleeping.
  - `on_line` with `stdout_limit` and `output_limit: None` against large newline-free stream -> memory stays bounded and process completes/truncates cleanly.

### T3: `noko-google-auth` OAuth Callback Validation & Probe Resilience
- **Target**: `crates/sdk/noko-google-auth/src/callback.rs:54-99`, `tests/callback.rs`
- **Key points & pitfalls**:
  - Add `"hd"` to the allowed query parameter key list in `validate_callback`.
  - Permit ASCII `32..=126` (allowing space `0x20` from decoded `%20`) ONLY for `"scope"`, keeping `33..=126` (no space, no control chars) for `"state"`, `"code"`, `"error"`, `"iss"`, `"authuser"`, `"prompt"`, and `"hd"`.
  - In `CallbackServer::accept`, compute `deadline = Instant::now() + timeout` ONCE before the 32-probe loop and compute remaining duration per iteration (`deadline.saturating_duration_since(Instant::now())`); ignore `io::Error` returned by `conn.respond(400, ...)` so browser speculative preconnects that close immediately do not abort login.
- **Tests (`tests/callback.rs`)**:
  - Multi-scope `%20`-delimited `scope` + `hd=example.invalid` -> returns `Ok(CallbackResult::Code(_))`.
  - Space or control character in `state`, `code`, or `hd` -> rejected (400).
  - Preconnect client connects and immediately closes before real callback -> `accept()` ignores 400 write error and returns the real callback code.
  - Repeated invalid probes -> obey single overall deadline rather than resetting timeout per probe.

### T4: `noko-gitexec` Bound `stage_index_entry` for Leading-`-` and Comma Filenames
- **Target**: `crates/core/noko-gitexec/src/plumbing.rs:10-48`, `process.rs:65-115`, `prepare.rs:49-87, 325-356`, `tests/commit.rs`, `tests/plumbing.rs`
- **Contract**:
```rust
impl GitPlumbing {
    pub fn stage_index_entry(mode: &str, oid: &str, hash_len: usize, path: &str) -> Result<Self, FsafeError>;
    pub(crate) fn stdin(&self) -> Option<&[u8]>;
}
```
- **Imitate**: Path rules in `crates/core/noko-gitexec/src/commit.rs:198-209` and object-ID validation in `prepare.rs:oid`.
- **Key points & pitfalls**:
  - Keep `GitPlumbing::try_from(&["update-index", "-z", "--index-info"])` **REJECTED** — never admit bare `--index-info` through generic argv parsing.
  - Store private `stdin: Option<Vec<u8>>` on `GitPlumbing`, populated ONLY by `stage_index_entry`: validate `mode` is `"100644" | "100755"`, `oid` has exact `hash_len` (`40` or `64`) lowercase ASCII hex digits, and `path` satisfies exact `commit::validate` rules (non-empty, not starting with `/` or `:`, no `\0`/`\r`/`\n`, no empty/`. `/`..` components, first component `!= ".git"`). Construct `format!("{mode} {oid}\t{path}\0").into_bytes()` with `arguments = ["update-index", "-z", "--index-info"]`.
  - In `GitInvocation::command` (`process.rs`), populate `spec.stdin` from `arguments.stdin()` whenever bound, and in `prepare::Session` execute `stage_index_entry` via an entrypoint that never lets caller-supplied stdin overwrite a bound `GitPlumbing` stdin while preserving `GIT_INDEX_FILE` custody.
- **Tests (`tests/commit.rs`, `tests/plumbing.rs`)**:
  - End-to-end commits staging `-notes.md`, `notes,2026.md`, and `-notes,2026.md` -> all three appear unchanged in the committed tree (`-notes.md` fails on baseline).
  - `GitPlumbing::try_from(&["update-index", "-z", "--index-info"])` -> rejected.
  - `GitPlumbing::stage_index_entry` rejects invalid modes (`"120000"`, `"100600"`), wrong-length/uppercase/non-hex OIDs, and disallowed paths (`""`, `"/abs"`, `":foo"`, `"../escape"`, `".git/config"`, embedded `\0`/`\r`/`\n`). Existing plumbing rejection tests remain green.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-foundation-procrun-acp-gitexec.log`:
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-acp --test conn_races -p noko-procrun --test runner --test shutdown_proof -p noko-google-auth --test callback -p noko-gitexec --test commit --test plumbing` -> must exit `0`.
- `mise exec -- rustfmt --edition 2024 --check crates/sdk/noko-acp/src/conn.rs crates/sdk/noko-acp/tests/conn_races.rs crates/foundation/noko-procrun/src/runner_unix.rs crates/foundation/noko-procrun/tests/runner.rs crates/foundation/noko-procrun/tests/shutdown_proof.rs crates/sdk/noko-google-auth/src/callback.rs crates/sdk/noko-google-auth/tests/callback.rs crates/core/noko-gitexec/src/plumbing.rs crates/core/noko-gitexec/src/process.rs crates/core/noko-gitexec/src/prepare.rs crates/core/noko-gitexec/tests/commit.rs crates/core/noko-gitexec/tests/plumbing.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**: Amended the scoped standalone `rustfmt` verification command to include `--edition 2024` matching workspace `Cargo.toml` (`edition = "2024"`). Do NOT create or modify `rustfmt.toml` or `Cargo.toml`.
- **Resume**: Complete T4 diagnosis/fix and rerun the focused `nextest` and amended `--edition 2024` `rustfmt` gates.

## 5. Completion Criteria

- [x] `T1`..`T4` implemented with green regression tests; incomplete red-before controls are recorded as residuals under D-FINAL-REVIEW-REDBEFORE.
- [x] All touched `.rs` files `< 1000` lines; zero `std::env` in touched library source files.
- [x] Focused `nextest` and `rustfmt --check` exit `0` and logs recorded under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-10: Implemented T1–T4 source and initial regression tests. T1–T3 focused run passed 23 tests; red controls are recorded under `tmp/fr10-noko-1-0-final-review/fr10-foundation-procrun-acp-gitexec/`. The combined focused run failed one T4 integration test (34 passed, 1 failed); fixture diagnostics were added afterward and require a fresh run. Exact-file rustfmt command failed because it assumes edition 2015 while this workspace uses edition 2024. The prescribed command needs an approved correction or an authorized configuration change. Final gate, exact revised process-drop negative control, and plan completion remain pending.
- 2026-12-10: Corrected the Git fixture to use synthetic empty-email identities and strengthened the process-drop test to wait for child readiness. On the moving shared tree the amended focused nextest passed 35 tests and scoped rustfmt passed; logs are in `tmp/fr10-noko-1-0-final-review/fr10-foundation-procrun-acp-gitexec/` and the required final-review log. The revised drop fixture needs a matching baseline negative control; separate baseline evidence for callback deadline and closed-preconnect cases remains unproven. Formal review and final integration remain downstream.
- 2026-12-10 continuation: The normal TCP close in the preconnect fixture does not ensure that the server's 400 write fails, so its error-handling regression remains unproven. The revised process-drop and callback deadline negative controls require a serial window: sibling Cargo runs are compiling shared production files, and temporarily restoring defective behavior would contaminate their builds. Resume by establishing an exclusive verification window, reproducing these controls, and exercising a reliably failed 400 write.

- 2026-12-10 fresh verification: The scoped nextest command passed 35 tests (one skipped), and the edition 2024 rustfmt check passed on the moving shared tree. Complete logs are in `tmp/fr10-noko-1-0-final-review/fr10-foundation-procrun-acp-gitexec/focused-nextest-agent-20261210-233112.log` and `final-rustfmt-06.log`, and appended to the required final-review log. All assigned Rust files are below 1000 lines and the touched library sources contain no `std::env`. The closed-preconnect fixture still does not prove the 400 write-error branch; baseline gaps remain residuals under the directive below. Formal review and stable integration verification are downstream.

- 2026-12-10 continuation 2: Added `reset_preconnect_write_failure_does_not_abort_callback`: an abortive loopback close causes a directly observed 400 response write error, and an identically reset preconnect is followed by a successful valid callback. Focused nextest passed 36 tests (one skipped) and scoped rustfmt passed on the moving shared tree; see `tmp/fr10-noko-1-0-final-review/fr10-foundation-procrun-acp-gitexec/final-nextest-04.log` and `final-rustfmt-07.log`, also appended to the final-review log. Missing exact baseline negative controls remain residuals under the directive. Formal review and stable integration remain downstream.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.
