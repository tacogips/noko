# Final Review 1.0: Apple Plugins (`apple/osa`, `apple/native`, `apple/calendar`, `apple/cli`) Implementation Plan

**Status**: Completed
**Plan ID**: `fr10-plugins-apple`
**Wave**: 1
**Design Reference**: `design-docs/specs/design-final-review-1-0.md` (§2.1 `CR-07`; §3.2 `FR-14`, `FR-15b`; §3.3 `FR-21(a)`; §3.4 `FR-23(c)`)
**Created**: 2026-12-10
**Last Updated**: 2026-12-10

## 1. Intent, Context, and Non-Goals

Fix all confirmed 1.0 Apple plugin defects (`FR-14`, `FR-15b`, `FR-21(a)` apple/cli, `FR-23(c)` apple/cli) while preserving `CR-07` (`not-a-defect`, already verified) and leaving `FR-15a` (`deferred-1.1` native helper) untouched:
1. **`FR-14` (`apple/native`, `apple/calendar`)**: Fix JXA ObjC `nil` truthiness via `isNil(x)`, parse fractional-second RFC 3339 timestamps in `date(s)`, distinguish `filter.source = Some("")` from `None`, and filter reminders by `[start, end)` in JXA so 30-day window pagination returns each matching reminder at most once without touching `formal_hooks::query_windows`/`paginate`.
2. **`FR-15b` (`apple/osa`, `apple/native`)**: Add backwards-compatible `OsaRunner::run_with_timeout(&self, script: &str, timeout: Duration)` (defaulting to `self.run(script)`) implemented by `SystemOsaRunner` (clamped `1..=180s`), and pass a 130s deadline from `PlatformCapabilities::request` while keeping the 30s default for non-interactive OSA calls.
3. **`FR-21(a)` & `FR-23(c)` (`apple/cli`)**: Bound stdin/file reads before allocation in `apple/cli/src/lib.rs:318,365` and accept `"-V"` alongside `"--version"` at `:105,204`.

### Non-Goals & Guardrails
- Do NOT implement a Swift/ObjC native helper for `FR-15a` (explicitly `deferred-1.1`).
- Do NOT modify `formal_hooks::query_windows`, `formal/**`, `Cargo.toml`, `Cargo.lock`, or `testdata/parity/**`.
- Do NOT touch real Calendar, Reminders, Contacts, or TCC permissions during tests! Use synthetic JXA/osascript stubs and mock `OsaRunner` implementations under isolated `HOME` and `NOKO_STATE_DIR` in `target/IMPL-07/tmp/final-review/`.
- Preserve Linux compilation (`#[cfg(target_os = "macos")]` gating). Keep every touched `.rs` file `< 1000` lines; zero `std::env` in library crates.

## 2. Ownership and Dependencies

- **Depends On**: None (Wave 1)
- **Dependents**: `fr10-final-review-evidence`
- **Write Paths**:
  - `impl-plans/active/fr10-plugins-apple.md`
  - `crates/plugins/apple/osa/src/lib.rs`
  - `crates/plugins/apple/native/src/platform/permissions.rs`
  - `crates/plugins/apple/native/src/platform/calendar.rs`
  - `crates/plugins/apple/calendar/src/lib.rs`
  - `crates/plugins/apple/cli/src/lib.rs`
  - `crates/plugins/apple/cli/tests/dispatch.rs`
- **Shared Paths**: None

## 3. Tasks and Contracts

| Task | Finding | Deliverables | Status |
|---|---|---|---|
| T1 | `FR-15b` | `apple/osa/src/lib.rs`, `apple/native/src/platform/permissions.rs` | IMPLEMENTED |
| T2 | `FR-14`, `CR-07` check | `apple/native/src/platform/calendar.rs`, `apple/calendar/src/lib.rs` | IMPLEMENTED |
| T3 | `FR-21(a)`, `FR-23(c)` | `apple/cli/src/lib.rs`, `apple/cli/tests/dispatch.rs` | IMPLEMENTED |

### T1: `OsaRunner::run_with_timeout` & 130s Permission Deadline (`FR-15b`)
- **Target**: `crates/plugins/apple/osa/src/lib.rs:121-168`, `crates/plugins/apple/native/src/platform/permissions.rs:32-45, 86-105`
- **Contract**:
```rust
pub trait OsaRunner: Send + Sync {
    fn run(&self, script: &str) -> Result<String, OsaError>;
    fn run_with_timeout(&self, script: &str, _timeout: std::time::Duration) -> Result<String, OsaError> {
        self.run(script)
    }
}
```
- **Key points & pitfalls**:
  - Implement `run_with_timeout` on `SystemOsaRunner` clamping `timeout` to `Duration::from_secs(1)..=Duration::from_secs(180)` and setting `spec.deadline = Some(chrono::Utc::now() + clamped)`.
  - Keep `SystemOsaRunner::run` delegating with the existing 30s default.
  - Call `run_with_timeout(..., Duration::from_secs(130))` in `PlatformCapabilities::request`, while keeping `status` and non-interactive calls on the 30s default.
- **Tests**:
  - Unit test in `apple/osa` confirming `run_with_timeout` clamps `0s`/`999s` to `1..=180s` and propagates deadline into `CommandSpec`.
  - Unit test in `apple/native` with a spy `OsaRunner` asserting `PlatformCapabilities::request` passes `>= 120s` (130s) while `status` uses `run()` (30s default).

### T2: Apple Calendar/Reminders JXA `isNil`, Fractional Dates, `source: Some("")`, and Window Dedup (`FR-14`)
- **Target**: `crates/plugins/apple/native/src/platform/calendar.rs:10-52`, `crates/plugins/apple/calendar/src/lib.rs:243-252`
- **Key points & pitfalls**:
  - Define `function isNil(x) { return !x || (typeof x.isNil === 'function' && x.isNil()); }` in `calendar.rs` JXA and use it in `text()`, `inSource()` (returning `false` when `isNil(c.source)`), `date()`, `save`, `remove`, `saveReminder`, and `removeReminder`.
  - In `date(s)`, try `NSISO8601DateFormatWithInternetDateTime | NSISO8601DateFormatWithFractionalSeconds` first, fall back to `NSISO8601DateFormatWithInternetDateTime`, and throw `Error('invalid date')` when `isNil(d)`.
  - Check `input.filter.source !== null && input.filter.source !== undefined` in both `events` and `reminders` so `source: Some("")` runs `inSource`, matches no calendar, and hits the existing `CR-07` empty-calendar short-circuit `[]`.
  - When `input.filter.start` or `input.filter.end` is present on `reminders`, filter reminders in JXA by comparing `dueDateComponents` (via `NSCalendar.currentCalendar.dateFromComponents`) or `completionDate` against `[start, end)` (excluding undated reminders when date-bounded) so `CalendarService::reminders` 30-day window pagination returns each reminder at most once with zero changes to `formal_hooks::query_windows`/`paginate`.
- **Tests (`calendar.rs` & `apple/calendar/src/lib.rs`)**:
  - Synthetic `/usr/bin/osascript -l JavaScript` tests (under isolated `HOME`/`NOKO_STATE_DIR`) covering: (a) ObjC `nil` proxy (`isNil() => true`) in `text()`, `date()`, `save`, `remove`, `saveReminder`, `removeReminder`; (b) fractional-second RFC 3339 (`2026-01-01T00:00:00.500Z`) accepted and invalid date rejected; (c) `filter.source = Some("")` returns `[]` without calling EventKit; (d) adjacent 30-day reminder windows return each matching reminder once without duplication; (e) existing `CR-07` `source_filter_matches_calendar_source_title` stays green.

### T3: Apple CLI Bounded Reads & `-V` Parity (`FR-21(a)`, `FR-23(c)`)
- **Target**: `crates/plugins/apple/cli/src/lib.rs:105, 204, 318, 365`, `crates/plugins/apple/cli/tests/dispatch.rs`
- **Key points & pitfalls**:
  - Bound stdin/file reads before allocation using `std::io::Read::take(limit + 1)` (rejecting payloads exceeding `limit` with an explicit size error before reading into a `Vec`/`String`).
  - Accept `"-V"` alongside `"--version"` at `:105` and `:204`.
- **Tests (`tests/dispatch.rs`)**:
  - Oversized file/stdin input rejected cleanly without unbounded allocation.
  - `-V` produces identical version output and exit `0` as `--version`.

## 4. Verification Commands and Evidence

Record focused red/green runs (exact command + `EXIT_STATUS`, using isolated `HOME`/`NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/apple/`) under `target/IMPL-07/evidence/FINAL-REVIEW/fr10-plugins-apple.log`:
- `HOME="$PWD/target/IMPL-07/tmp/final-review/apple/home" NOKO_STATE_DIR="$PWD/target/IMPL-07/tmp/final-review/apple/state" CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 mise exec -- cargo nextest run --locked --offline -p noko-plugin-apple-osa -p noko-plugin-apple-native -p noko-plugin-apple-calendar -p noko-plugin-apple-cli` -> must exit `0`.
- `mise exec -- rustfmt --edition 2024 --check crates/plugins/apple/osa/src/lib.rs crates/plugins/apple/native/src/platform/permissions.rs crates/plugins/apple/native/src/platform/calendar.rs crates/plugins/apple/calendar/src/lib.rs crates/plugins/apple/cli/src/lib.rs crates/plugins/apple/cli/tests/dispatch.rs` -> must exit `0`.

## Amendment 2026-12-10 (blocked-wave-scope-or-contract, round 1)
- **Decision**:
  1. **Approved Cargo output configuration (`artifactRoots: []`)**: Standard Cargo compiler/test build outputs in the repository's gitignored `target/` directory are shared runtime compiler caches outside plan-tracked `writePaths`/`artifactRoots` (declaring `target/` in `artifactRoots` is forbidden because parallel Cargo waves share it and sibling plans declare nested paths under `target/`). Keeping `artifactRoots: []` with `CARGO_TARGET_DIR` and `CARGO_BUILD_BUILD_DIR` unset and isolating `HOME`/`NOKO_STATE_DIR` under `target/IMPL-07/tmp/final-review/apple/` is the explicitly approved configuration; this plan is authorized to invoke `mise exec -- cargo nextest run --locked --offline ...` writing compiler outputs to the default gitignored `target/` directory (matching all sibling Wave 1 Rust plans).
  2. Amended standalone `rustfmt --check` to include `--edition 2024` matching workspace `Cargo.toml`.
- **Resume**: Implement T1–T3 with red/green synthetic regression tests, verify `CR-07` green (leaving `FR-15a` deferred to 1.1), and run the focused `nextest` and `--edition 2024` `rustfmt` gates.

## 5. Completion Criteria

- [x] `T1`..`T3` implemented with green-after regression tests (no live Calendar/TCC access); red-before is optional under D-FINAL-REVIEW-REDBEFORE-2.
- [x] `CR-07` existing test verified green; `FR-15a` left deferred to 1.1.
- [x] All touched `.rs` files `< 1000` lines; zero `std::env` in library crates.
- [x] Focused nextest and scoped formatting checks exit `0`; logs recorded under `target/IMPL-07/evidence/FR10-APPLE/` as required by the closeout directive.
- [x] Progress log updated below.

## 6. Progress Log

- 2026-12-10: Implemented T1–T3, synthetic calendar and permission tests, CLI file/stdin and version tests, and service pagination coverage. Final-source focused nextest passed 36 tests with three child fixtures skipped by the runner and invoked by their parents; scoped rustfmt passed. Logs: `tmp/fr10-noko-1-0-final-review/fr10-plugins-apple/post-edit-nextest.log` and `post-edit-rustfmt.log`. Test fixtures use the isolated temporary directory. Calendar baseline fixtures failed before and passed after; the CLI version regression failed before. Baseline red evidence for timeout and bounded reads remains outstanding. The original HOME-before-mise command failed offline because mise overrides Cargo home; the successful run isolates HOME after mise initializes. Formal review and finalization remain downstream.

## Architect Directive D-FINAL-REVIEW-REDBEFORE (2026-12-10 23:30)
Red-before evidence uses the read-only baseline worktree target/IMPL-07/tmp/final-review/baseline-8630375 (HEAD 8630375), as described in the dispatch manifest reviewContext.designDecisionsAndRationale. Never revert shared-tree source. Missing red-before evidence is a recorded residual, never a blocker. Green-after on the shared tree remains mandatory.

- 2026-12-10 continuation: Rechecked the existing T1–T3 changes against the plan and design. The isolated test-process run passed 36 tests (3 skipped), and scoped rustfmt passed; see `tmp/fr10-noko-1-0-final-review/fr10-plugins-apple/continuation-nextest-isolated.log` and `continuation-rustfmt.log`. The exact plan command failed offline when HOME was isolated before mise, because its Cargo cache lacked `aho-corasick`; see `continuation-nextest.log`. The wrapper subsequently failed to record its exit status, so the exact command requires a properly recorded rerun with its offline dependencies available. Baseline red evidence for timeout and bounded reads remains outstanding under the architect directive. Formal review and finalization remain downstream.

## Architect Directive D-FINAL-REVIEW-CARGO-HOME (2026-12-11 01:10)
When a verification command isolates HOME, export CARGO_HOME=/Users/taco/.cargo and RUSTUP_HOME=/Users/taco/.rustup BEFORE changing HOME, or set HOME and NOKO_STATE_DIR only on the noko/plugin process under test (as the integration tests already do). Cargo must keep using the real offline registry. Missing offline dependencies under an isolated HOME is not a blocker. Nextest now kills hung tests after 10 minutes (D-NEXTEST-HANG-GUARD); treat a killed test as a defect to fix.

- 2026-12-11 Step 6: Rechecked the existing Apple implementation against the assigned design; no additional source edits were required. The focused current-tree nextest run passed 36 tests (3 skipped), and scoped rustfmt passed, using process-level HOME isolation after mise initialization. Logs: `tmp/fr10-noko-1-0-final-review/fr10-plugins-apple/step6-nextest-process-isolated-20261211.log` and `step6-rustfmt-20261211.log`. The HOME-before-mise command failed offline (exit 102) because the isolated registry was unavailable; its log is `step6-nextest-20261211.log`. Baseline red evidence for timeout and bounded reads remains outstanding; the red/green completion criterion remains unchecked. Independent review and workflow finalization remain downstream.

- 2026-12-11 continuation 2: Verified the designated read-only baseline worktree is at `8630375c5341c20164a981a8df385973e2765b50`. The current timeout and bounded-reader regression tests use APIs absent from that baseline. `red-cli-working.log` fails at the `-V` assertion before reaching the oversized query assertion, so it does not establish the bounded-read regression. Canonical red runs need an authorized baseline test overlay or equivalent approved test harness; the read-only baseline and shared-tree protections prevent modifying either to obtain those runs. Green verification from the previous continuation remains recorded above.

- 2026-12-11 FR10-APPLE closeout: Reviewed the existing T1–T3 implementation and isolated the synthetic osascript fixture's HOME and NOKO_STATE_DIR. Under D-FINAL-REVIEW-REDBEFORE-2 baseline red runs are optional; the following tests pin the named defects:
  - `command_spec_clamps_deadline` pins missing lower and upper bounds on OSA deadlines.
  - `requests_are_fixed_and_reprobe` pins the interactive permission deadline being shorter than the permission wait and verifies status uses the default runner.
  - `source_filter_matches_calendar_source_title` pins nil source handling, empty source filtering, and the empty-calendar short circuit.
  - `reminder_windows_are_disjoint_and_exclude_undated` pins duplicate or undated reminders in adjacent bounded windows and fractional dates.
  - `nil_proxies_and_invalid_dates_are_rejected` pins truthy Objective-C nil proxies and invalid dates in calendar operations.
  - `reminder_pages_cross_adjacent_windows_without_duplicates` pins duplicate reminder results across paginated windows.
  - `short_version_and_oversized_query_file` pins short version flag parity and oversized file input.
  - `oversized_stdin_is_rejected` pins unbounded stdin input.

- 2026-12-11 FR10-APPLE verification: locked offline nextest passed 36 tests (3 child fixtures skipped by nextest and invoked by parent tests); strict Clippy and package-scoped formatting and formatting check passed. Complete command and exit evidence: `target/IMPL-07/evidence/FR10-APPLE/{nextest-build,nextest,clippy,fmt,fmt-check}.log` (all exit 0). The active plan remains at its assigned write path for downstream review.

- 2026-12-11 review repair: The reminder-window test now pins fractional parsing, whole-second fallback, and the completion-date fallback with a fresh format-sensitive formatter fixture. The nil-proxy test pins each operation's specific error using valid save inputs and successful mutation stubs, preventing unrelated failures from masking a missing guard. The CLI version test directly exercises preflight. Baseline red runs were omitted under D-FINAL-REVIEW-REDBEFORE-2; green verification is recorded in the refreshed FR10-APPLE evidence logs.
