# Final Review 1.0: Apple Plugins (`apple/osa`, `apple/native`, `apple/calendar`, `apple/cli`) Implementation Plan

**Status**: Ready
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
| T1 | `FR-15b` | `apple/osa/src/lib.rs`, `apple/native/src/platform/permissions.rs` | NOT_STARTED |
| T2 | `FR-14`, `CR-07` check | `apple/native/src/platform/calendar.rs`, `apple/calendar/src/lib.rs` | NOT_STARTED |
| T3 | `FR-21(a)`, `FR-23(c)` | `apple/cli/src/lib.rs`, `apple/cli/tests/dispatch.rs` | NOT_STARTED |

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

- [ ] `T1`..`T3` implemented with red-before/green-after regression tests (no live Calendar/TCC access).
- [ ] `CR-07` existing test verified green; `FR-15a` left deferred to 1.1.
- [ ] All touched `.rs` files `< 1000` lines; zero `std::env` in library crates.
- [ ] Focused `nextest` and `rustfmt --check` exit `0` and logs recorded under `target/IMPL-07/evidence/FINAL-REVIEW/`.
- [ ] Progress log updated below.

## 6. Progress Log

- _Pending implementation._
