# IMPL-00B Wave 2: noko-cron Implementation Plan

**Plan ID**: `p0-11-noko-cron`
**Status**: In Progress (implementation complete; review pending)
**Parent Umbrella**: `impl-plans/active/p0-foundation-cron-cliargs.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§3.1, §7.1); `design-docs/specs/design-lean-verification.md` (§4.5); `formal/NokoSpec/Foundation/Cron.lean`; `design-docs/specs/design-verification-cutover.md` (`F9`)

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-cron`, the six-field cron schedule parser, `every` shorthand converter, and timezone-aware `previous_occurrence` evaluator matching `formal/NokoSpec/Foundation/Cron.lean` and remediating upstream defect `F9` (`America/St_Johns` 2010 fall-back DST).

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `crates/foundation/noko-cron/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-cron/src`, `crates/foundation/noko-cron/tests`, `impl-plans/active/p0-11-noko-cron.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`) or ambient `std::env` reads in `src/`.
- Do NOT accept `"45s"` in `expression_every` (per `Cron.lean::validateEvery` and `design-lean-verification.md` §4.5 `IMPL-00B-DESIGN-02`, `60 % 45 = 15 != 0` MUST be rejected with `CronError::InvalidEveryShorthand`; `"15s"` succeeds).
- Do NOT return the integral cutoff instant itself (`t < before` is strict: `10:00:00Z -> 09:59:59Z`, while fractional `10:00:00.5Z -> 10:00:00Z`).
- Do NOT confuse `SEARCH_HORIZON_YEARS = 9` with `MAXIMUM_CATCH_UP_SECONDS = 3600`.

---

## 2. Repository Patterns to Follow

- Authoritative Lean model: `formal/NokoSpec/Foundation/Cron.lean:5-255` (`normalizeDow`, `validateEvery`, `matches`, `maxCandidateSec`, `minCandidateSec`, `previousOccurrence`).
- Pure-Rust Lean-governed foundation crate layout and proptest style: `crates/foundation/noko-retry/src/{lib.rs,policy.rs,jitter.rs}`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-cron/src/{lib.rs,error.rs,parse.rs,schedule.rs,previous.rs}` and integration/proptest tests under `crates/foundation/noko-cron/tests/`.

1. **`lib.rs`**:
   - `pub const MAXIMUM_CATCH_UP_SECONDS: u64 = 3600;`
   - `pub const SEARCH_HORIZON_YEARS: i32 = 9;`
   - Re-export `CronError`, `Schedule`, `expression_every`.
2. **`error.rs`**:
   - `#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)] pub enum CronError`: `InvalidFieldCount`, `InvalidFieldValue`, `InvalidRange`, `InvalidStep`, `InvalidEveryShorthand`.
3. **`parse.rs` & `schedule.rs`**:
   - `Schedule` stores six bitset fields: `seconds` (`u64`, bits `0..=59`), `minutes` (`u64`, bits `0..=59`), `hours` (`u32`, bits `0..=23`), `days_of_month` (`u32`, bits `1..=31`), `months` (`u16`, bits `1..=12`), `days_of_week` (`u8`, bits `0..=6` with `7 -> 0` normalization), plus `dom_restricted: bool` and `dow_restricted: bool` (`false` when field is unrestricted `*` or `*/1`? Check carefully: wildcard `*` or `*/n` without range restriction — follow standard cron: `dom_restricted` is `true` iff raw DOM field is not `"*"` and `dow_restricted` is `true` iff raw DOW field is not `"*"`).
   - `Schedule::parse(expr: &str) -> Result<Self, CronError>`: whitespace-split strictly 6 fields; each field is a comma-separated non-empty list of `*`, `*/n`, `v`, `a-b`, `a-b/n`, `a/n` (reject empty items, step `0`, `a > b`, out-of-bounds values; DOW allows `0..=7` with `7 -> 0` normalization; ranges like `5-7` normalize bit `7` to `0`).
   - `pub fn expression_every(shorthand: &str) -> Result<String, CronError>`:
     - Trim input; reject empty string.
     - Suffix `s`: parse `n: u32`, require `n > 0 && 60 % n == 0`, emit `*/n * * * * *` (or `0/n` / `*` when `n == 1` — ensure `Schedule::parse` parses the returned string back cleanly!).
     - Suffix `m` or bare integer: parse `n: u32`, require `n > 0 && 60 % n == 0`, emit `0 */n * * * *` (when `n == 1`: `0 * * * * *`).
     - Suffix `h`: parse `n: u32`, require `n > 0 && 24 % n == 0`, emit `0 0 */n * * *` (when `n == 1`: `0 0 * * * *`).
     - Any other unit (e.g., `d`), zero, negative, non-numeric, or non-divisor (including `"45s"`, `"7m"`, `"5h"`) -> `Err(CronError::InvalidEveryShorthand)`.
   - `Schedule::matches(&self, dt: chrono::DateTime<chrono_tz::Tz>) -> bool`: matches `Cron.lean::matches` (second, minute, hour, month must match; when both `dom_restricted` and `dow_restricted`, DOM OR DOW; when only one restricted, that field; when neither, any day).
4. **`previous.rs`**:
   - `Schedule::previous_occurrence(&self, before: chrono::DateTime<chrono::Utc>, zone: chrono_tz::Tz) -> Option<chrono::DateTime<chrono::Utc>>`:
     - Exact admissible UTC whole-second window matching `Cron.lean`:
       - `hi_sec = if before.timestamp_subsec_nanos() > 0 { before.timestamp() } else { before.timestamp() - 1 }`.
       - Compute calendar-relative 9-year lower bound `horizon_lower` in `zone`: take `before.with_timezone(&zone)`, subtract `SEARCH_HORIZON_YEARS` (9) from local year clamping Feb 29 -> Feb 28 on non-leap years, resolve local wall-clock time in `zone` (handling DST gap/fold deterministically: e.g., earliest valid local instant for fold, first post-gap instant for spring-forward gap), keeping subsec nanos from `before` so `lo_sec = if subsec_nanos == 0 { lower.timestamp() } else { lower.timestamp() + 1 }`.
       - If `hi_sec < lo_sec`, return `None`.
     - Fast descending search that is 100% EXACT across arbitrary DST transitions (both spring-forward gaps and fall-back repeated hours, including 30-minute offsets like `America/St_Johns`!):
       - CRITICAL (`F9`): naive wall-clock jumping can skip a repeated fall-back occurrence or jump past a 30-minute DST fold (`America/St_Johns` 2010)! Always verify candidate UTC instants via `zone.timestamp_opt(epoch_sec, 0)` / `DateTime::with_timezone(&zone)` and when jumping backward by month/day/hour/minute, ensure jumps NEVER skip any UTC second whose local projection in `zone` could match (e.g., step conservatively across days where UTC offset at start-of-day != UTC offset at end-of-day, or iterate all candidate UTC resolutions of each matching local wall-clock `(Y, M, D, h, m, s)` — `Single`, both `Earliest` and `Latest` of `Ambiguous`, skipping `None` — picking the greatest `t` in `[lo_sec, hi_sec]`!).
       - Checking BOTH `Latest` and `Earliest` of `LocalResult::Ambiguous` in descending local wall-clock order (taking the greatest `t <= hi_sec` that satisfies `t >= lo_sec && self.matches(t_in_zone)`) is BOTH fast (microseconds over 9 years!) AND mathematically guaranteed to match `Cron.lean::previousOccurrence` on every DST transition including `America/St_Johns` 2010!

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `IMPL-00B-DESIGN-02`: `"45s"` MUST return `Err(CronError::InvalidEveryShorthand)`; `"15s"` MUST return `Ok(...)`!
  - `F9` (`America/St_Johns` 2010 fall-back): Newfoundland fell back 1 hour at `2010-11-07 00:01:00` local time (UTC-2:30 -> UTC-3:30)! Verify `previous_occurrence` finds the exact greatest matching instant across the fold and NEVER answers a week early.
  - Fall-back ambiguity: when a local wall-clock time occurs TWICE (`Earliest` and `Latest`), if `before` is between `Earliest` and `Latest`, `previous_occurrence` MUST return `Earliest`; if `before` is after `Latest`, it MUST return `Latest`!
  - Spring-forward gap: a local wall-clock time that does not exist (`America/New_York` `2026-03-08 02:30:00`) MUST NOT match on `2026-03-08` and MUST step back to `2026-03-07 02:30:00` EST.
  - Leap-year 9-year horizon: `before = 2028-02-29T12:00:00Z` -> 9 years earlier clamps to `2019-02-28T12:00:00Z` without panicking!
- **Test cases (input -> expected)**:
  - `0 0 9 * * *` at `2026-10-27T12:00:00Z`: in `UTC` -> `Some(2026-10-27T09:00:00Z)`; in `Asia/Tokyo` -> `Some(2026-10-27T00:00:00Z)`.
  - `* * * * * *` in `UTC`: integral `2026-10-27T10:00:00Z` -> `Some(2026-10-27T09:59:59Z)`; fractional `2026-10-27T10:00:00.5Z` -> `Some(2026-10-27T10:00:00Z)`.
  - `America/New_York` spring-forward (`0 30 2 * * *` at `2026-03-08T12:00:00Z`) -> `Some(2026-03-07T07:30:00Z)` (skips non-existent 02:30 on Mar 8).
  - `America/New_York` fall-back (`0 30 1 * * *`): at `2026-11-01T06:00:00Z` (between EDT 01:30 = 05:30Z and EST 01:30 = 06:30Z) -> `Some(2026-11-01T05:30:00Z)`; at `2026-11-01T07:00:00Z` (after both) -> `Some(2026-11-01T06:30:00Z)`.
  - `F9` `America/St_Johns` 2010 fall-back (`0 0 0 * * 0` or `0 30 23 * * 6` across `2010-11-07` transition) -> exact greatest matching UTC second across the fold (asserted against brute-force reference oracle over the surrounding 48h window!).
  - Leap day (`0 0 0 29 2 *` at `2028-02-29T00:00:00Z`) -> `Some(2024-02-29T00:00:00Z)`; impossible (`0 0 0 31 2 *`) -> `None`.
  - DOM-OR-DOW: `0 0 9 1 10 2` matches Tuesday `2026-10-27T09:00:00Z` (DOW matches) AND Thursday `2026-10-01T09:00:00Z` (DOM matches); DOW `7` normalizes to Sunday `0`.
  - `expression_every` (`IMPL-00B-DESIGN-02`): `"15s"`, `"15m"`, `"6h"`, `"30"` succeed and parse cleanly; `"45s"`, `"7m"`, `"0m"`, `"5d"`, `""` return `Err(CronError::InvalidEveryShorthand)`.
  - `proptest`: differential check comparing fast `previous_occurrence` against brute-force second-by-second descending search over short horizons (including DST transition windows in `UTC`, `Asia/Tokyo`, `America/New_York`, `America/St_Johns`) -> 100% exact equality.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-cron --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-cron -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-cron --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-cron --locked` -> all parser, `15s`/`45s`, DST (`New_York` + `St_Johns`), leap-day, and proptest brute-force oracle checks pass.

### Completion Criteria

- [x] All modules (`lib`, `error`, `parse`, `schedule`, `previous`) implemented with `unsafe_code = "forbid"` and zero `std::env` in `src/`
- [x] Matches `formal/NokoSpec/Foundation/Cron.lean` including `15s` accepted / `45s` rejected (`IMPL-00B-DESIGN-02`), strict `< before`, DOM-OR-DOW, and `F9` `America/St_Johns` 2010 DST
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md`, `design-lean-verification.md` §4.5 (`IMPL-00B-DESIGN-02`), `Cron.lean`, and `p0-foundation-cron-cliargs.md`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented the six-field parser, divisor-validated shorthand, matching, and bounded timezone-aware previous occurrence search. UTC candidates are compared across local dates to handle folds crossing midnight.
- Added parser, cutoff, DST, leap-day, and brute-force property regression tests. All four scoped check, fmt, clippy, and nextest commands passed; nextest ran 4 tests. Evidence is in `tmp/impl-00b-p0-foundation-part-b/p0-11-noko-cron/`.
- Formal integrity, adversarial, and integration reviews and final commit remain downstream.

### Session: 2026-11-28 (Test Integrity Revision)
- Addressed p0-11-ti-01 with explicit St Johns cross-midnight fold cutoffs and 48-hour oracle comparisons, plus a multi-field property test with bounded witnesses across four zones and DST transitions.
- Addressed p0-11-ti-02 with exact shorthand outputs and matching controls, including negative DOM/DOW and 5-7 weekday range assertions. The 1s schedule matches every valid timestamp.
- Refreshed the four scoped verification gates: all exited 0; nextest passed 7 tests. Logs: `tmp/impl-00b-p0-foundation-part-b/p0-11-noko-cron/ti-{check,fmt,clippy,nextest}-2.log`. Independent review remains pending.
