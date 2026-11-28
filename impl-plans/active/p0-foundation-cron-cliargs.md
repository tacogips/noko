# P0 Foundation: noko-cron, noko-routine, noko-cliargs, noko-jsengine, and noko-regexpx Implementation Plan

**Plan ID**: `p0-foundation-cron-cliargs`
**Status**: Ready (IMPL-00B Owner-Authorized — Delegated to Child Plans `p0-08`, `p0-11`, `p0-12`, `p0-13`, `p0-14`, `p0-15`)
**Design Reference**: `design-docs/specs/architecture.md#31-layer-0-foundation-crates`, `#71-binding-global-d17--d21-production-start-gate`; `design-docs/specs/dependencies.md#22-filesystem-locking-process-and-storage`; `design-docs/specs/design-lean-verification.md#45-foundationcronlean`, `#46-foundationroutinelean`, `#47-foundationcliargslean`
**Created**: 2026-11-28
**Last Updated**: 2026-11-28

---

## 1. Intent, Context, and Scoped IMPL-00B Authorization

This umbrella plan specifies the remaining five pure-Rust Foundation crates: `noko-cron`, `noko-routine` (SQLite-free overlap policy and routine domain types), `noko-cliargs`, `noko-jsengine`, and `noko-regexpx`, governed by `formal/NokoSpec/Foundation/{Cron,Routine,CliArgs}.lean`.

**Scoped Owner Authorization (`IMPL-00B`)**: Per `design-docs/specs/architecture.md` §7.1, the project owner's scoped `IMPL-00B` authorization **supersedes the Wave 1 Global D17/D21 gate wording** for the enumerated `IMPL-00B` deliverables while `GATE-0` and `W8-REC-06` remain open and tracked separately. Execution is decomposed into focused child plans: `p0-08-workspace-deps-scaffolds` (Wave 1) and parallel Wave 2 plans `p0-11-noko-cron`, `p0-12-noko-routine`, `p0-13-noko-cliargs`, `p0-14-noko-jsengine`, and `p0-15-noko-regexpx`.

### Authoritative Design Corrections Incorporated from Step 3 Review

- **Task 1 (`noko-cron`)**: Under `Cron.lean::validateEvery`, `"15s"` succeeds (`60 % 15 == 0`) while `"45s"` MUST be rejected with `InvalidEveryShorthand` (`60 % 45 == 15`); include `America/St_Johns` 2010 fall-back DST (`F9`).
- **Task 2 (`noko-routine`)**: `RoutineRecord` fields match `design-docs/specs/command.md` Section 4.10 (correcting the Section 4.9 typo below) using `noko_clock::InstantUtc`.
- **Task 3 (`noko-cliargs`)**: `Token::ShortFlag(String)` supersedes `ShortFlag(char)` below, preserving the full suffix after `-` and `scanAll_length`; test `["-ab", "-h", "--", "-ab"] -> [ShortFlag("ab"), ShortFlag("h"), Terminator, Positional("-ab")]` with `is_help_token` true only on `ShortFlag("h")`.
- **Task 4 (`noko-jsengine`)**: `(() => { while (true) {} })()` is the authoritative `P10` runaway-interruption expression returning `JsError::Interrupted` under a small execution limit; bare `while(true){}` in expression position is separately asserted to return `JsError::Syntax`.

### Scope

- **Included**: `crates/foundation/{noko-cron, noko-routine, noko-cliargs, noko-jsengine, noko-regexpx}` — all five inherit `[lints] workspace = true` (`unsafe_code = "forbid"`).
- **Excluded**: Routine SQLite persistence (`noko-store`, Phase 4); workflow input-filter binding (`noko-workflow`, Phase 4); full `noko` subcommand routing (`bins/noko`, Phase 7).

### Non-Goals and Pitfalls to Avoid

- Do NOT link `noko-sqlitex` into `noko-routine` (keeps `noko-workflow` model crates SQLite-free).
- Do NOT expose `boa_engine` or `fancy-regex` types in public crate APIs (wrap behind crate-owned types so backends stay swappable).
- Do NOT return the integral cutoff itself from `Schedule::previous_occurrence` (`t < before` is strict: `10:00:00Z -> 09:59:59Z`, while fractional `10:00:00.5Z -> 10:00:00Z`).
- Do NOT confuse the 9-calendar-year `previous_occurrence` search horizon with `MAXIMUM_CATCH_UP_SECONDS = 3600`.

---

## 2. Deliverables and Module Specifications

### Task 1: `noko-cron` — Six-Field Cron Parser and Timezone-Aware `previous_occurrence`

- **Files**: `crates/foundation/noko-cron/Cargo.toml`, `crates/foundation/noko-cron/src/{lib.rs,error.rs,parse.rs,schedule.rs,previous.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/Cron.lean` (`Schedule`, `normalizeDow`, `validateEvery`, `matches`, `previousOccurrence`).
- **Public API**:
  - Constants `pub const MAXIMUM_CATCH_UP_SECONDS: u64 = 3600` and `pub const SEARCH_HORIZON_YEARS: i32 = 9`.
  - Enum `CronError` (`thiserror::Error`): `InvalidFieldCount`, `InvalidFieldValue`, `InvalidRange`, `InvalidStep`, `InvalidEveryShorthand`.
  - Struct `Schedule` (six bitset fields: second `0..59`, minute `0..59`, hour `0..23`, day-of-month `1..31`, month `1..12`, day-of-week `0..6` with `7 -> 0` normalization; `dom_restricted: bool`, `dow_restricted: bool`).
  - Functions:
    - `Schedule::parse(expr: &str) -> Result<Self, CronError>` (supports `*`, `*/n`, `v`, `a-b`, `a-b/n`, `a/n`, comma lists)
    - `expression_every(shorthand: &str) -> Result<String, CronError>` (`Ns`/`Nm` divisor of 60, `Nh` divisor of 24, bare number = minutes)
    - `Schedule::matches(&self, dt: chrono::DateTime<chrono_tz::Tz>) -> bool` (DOM-OR-DOW rule when both restricted)
    - `Schedule::previous_occurrence(&self, before: chrono::DateTime<chrono::Utc>, zone: chrono_tz::Tz) -> Option<chrono::DateTime<chrono::Utc>>` (descending wall-clock search with month/day/hour/minute jumps inside the calendar-relative 9-year lower bound in `zone` clamping Feb 29 -> Feb 28; returns greatest matching whole-second instant strictly `< before`, or `None` iff no admissible candidate exists).

### Task 2: `noko-routine` — Event Overlap Policy and Routine Domain Types

- **Files**: `crates/foundation/noko-routine/Cargo.toml`, `crates/foundation/noko-routine/src/{lib.rs,error.rs,overlap.rs,record.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/Routine.lean` (`OverlapPolicy`, `resolveOverlap`, `OverlapState`, `admit`, `completeOne`, `recordRunCompletion`).
- **Public API**:
  - Enum `OverlapPolicy { Skip, CancelRunning, Queue, Concurrent }` (serde `camelCase`: `skip`, `cancelRunning`, `queue`, `concurrent`)
  - Enum `OverlapSource { Binding, Workflow, Default }`
  - Struct `OverlapSettings { pub policy: Option<String>, pub max_queued_runs: Option<i64>, pub max_concurrent_runs: Option<i64> }`
  - Struct `ResolvedOverlap { pub policy: OverlapPolicy, pub source: OverlapSource, pub max_queued_runs: Option<u32>, pub max_concurrent_runs: Option<u32> }`
  - Function `resolve_overlap(binding: Option<&OverlapSettings>, workflow: Option<&OverlapSettings>) -> Result<ResolvedOverlap, RoutineError>` (binding wins; default `Skip`; caps `< 1` rejected; mismatched caps ignored; `Queue` defaults `max_queued_runs = Some(1)`).
  - Struct `OverlapState { pub active: u32, pub queued: u32 }` and `OverlapDecision { StartNow, SkipRun, CancelAndStart, Enqueue, RejectQueueFull }` with `admit(&mut self, resolved: &ResolvedOverlap) -> OverlapDecision` and `complete_one(&mut self, resolved: &ResolvedOverlap) -> bool`.
  - Struct `RoutineRecord` (fields matching `command.md` Section 4.10 including optional `bot_id`, using `noko_clock::InstantUtc`), `RoutineStatus { Active, Disabled, Completed }`, `RoutineFilter` (`limit: 1..=1000`), and `record_run_completion(record: &mut RoutineRecord, at: InstantUtc)` (never moves `last_run_at` backward; increments `run_count` by 1).

### Task 3: `noko-cliargs` — Flag Scanner Primitives and Remote Selector Validation

- **Files**: `crates/foundation/noko-cliargs/Cargo.toml`, `crates/foundation/noko-cliargs/src/{lib.rs,error.rs,scanner.rs,remote.rs,common.rs}`
- **Lean Contract**: `formal/NokoSpec/Foundation/CliArgs.lean` (`Token`, `Scanner`, `nextToken`, `consumeValue`, `RemoteSelector`, `validateRemoteSelector`).
- **Public API**:
  - Enum `Token`: `LongFlag(String)`, `ShortFlag(String)` (preserving full short-flag suffix matching `CliArgs.lean`), `AttachedValue { flag: String, value: String }`, `Terminator`, `Positional(String)`.
  - Struct `Scanner<'a>` over `&'a [String]`: `next_token(&mut self) -> Option<Token>`, `peek(&self) -> Option<Token>`, `consume_value(&mut self, reject_leading_dash: bool) -> Result<String, CliArgsError>`, `rest(&mut self) -> Vec<String>` (everything after `--` returned verbatim as positionals, never flags or help).
  - Shared CLI enums: `OutputFormat { Jsonl, Json, Text, Table }`, `Scope { Auto, Project, User, All }` (rejecting `"direct"`).
  - Enum `RemoteSelector { Local, Named(String), AllRemotes }` and `validate_remote_selector(remote: Option<&str>, all_remotes: bool) -> Result<RemoteSelector, CliArgsError>` (rejects mutual conflict, empty name, and `"*"`).

### Task 4: `noko-jsengine` — Sandboxed Pure-Rust JS Boolean Filter Evaluator

- **Files**: `crates/foundation/noko-jsengine/Cargo.toml`, `crates/foundation/noko-jsengine/src/{lib.rs,error.rs,boa.rs}`
- **Public API**:
  - Enum `JsError` (`thiserror::Error`): `Syntax(String)`, `Exception(String)`, `NonBoolean { got: String }`, `Interrupted`, `ExpressionTooLarge`, `VariablesTooLarge`, `UnsupportedValue(String)`.
  - Struct `JsLimits { pub max_duration: Duration, pub max_instructions: u64, pub max_expression_bytes: usize, pub max_variable_bytes: usize }` (defaults: `5s`, bounded instruction budget, `64 KiB`, `8 MiB`).
  - Trait `JsFilterEngine: Send + Sync` (`fn eval_bool(&self, expr: &str, vars: &serde_json::Map<String, serde_json::Value>, cancel: CancellationToken) -> Result<bool, JsError>`).
  - Struct `BoaFilterEngine` implementing `JsFilterEngine`: fresh isolated `boa_engine::Context` per call (no I/O, no timers, no shared globals), evaluates `(function() { return (<expr>); })()`, enforces strict JS boolean return (rejecting truthy/falsy `1`, `"x"`, `null`, `undefined`).

### Task 5: `noko-regexpx` — Bounded Lookaround Regex Engine

- **Files**: `crates/foundation/noko-regexpx/Cargo.toml`, `crates/foundation/noko-regexpx/src/{lib.rs,error.rs,scan.rs}`
- **Public API**:
  - Struct `RegexOptions { pub case_insensitive: bool, pub multiline: bool, pub dot_all: bool, pub backtrack_limit: usize }` (default `1_000_000`).
  - Enum `RegexError` (`thiserror::Error`): `Syntax { pattern: String, message: String }`, `UnsupportedIcuConstruct { pattern: String, detail: String }`, `BacktrackLimitExceeded`.
  - Struct `Regexpx` (thread-safe wrapper over `fancy_regex::Regex`): `compile(pattern, opts)`, `as_str()`, `is_match(s)`, `find_byte_range(s)`, `captures(s)`, plus `quote_meta(literal: &str) -> String`.
  - Pre-scan rejects known divergent ICU-only constructs explicitly with `UnsupportedIcuConstruct` rather than matching silently differently.

---

## 3. Invariants and Required Test Cases

- **`noko-cron`**:
  - `0 0 9 * * *` at `2026-10-27T12:00:00Z` -> `2026-10-27T09:00:00Z` in `UTC`, `2026-10-27T00:00:00Z` in `Asia/Tokyo`.
  - `* * * * * *` in `UTC`: integral `2026-10-27T10:00:00Z` -> `09:59:59Z`; fractional `2026-10-27T10:00:00.5Z` -> `10:00:00Z`.
  - `America/New_York` DST spring-forward missing time (`2026-03-08 02:30`), fall-back repeated time (`2026-11-01 01:30`), and `America/St_Johns` 2010 fall-back DST (`F9`).
  - Leap day (`0 0 0 29 2 *` at `2028-02-29T00:00:00Z` -> `2024-02-29T00:00:00Z`); impossible `0 0 0 31 2 *` -> `None`.
  - `expression_every`: `"15s"`, `"15m"`, `"6h"`, `"30"` succeed; `"45s"`, `"7m"`, `"0m"`, `"5d"`, `""` fail (`InvalidEveryShorthand`).
- **`noko-routine`**:
  - Binding overrides workflow; omitted defaults to `Skip`; cap `0` or `-1` fails; `max_queued_runs` ignored under `Skip`; `Queue` defaults `max_queued_runs = Some(1)`.
  - `OverlapState` never exceeds `max_concurrent_runs` or `max_queued_runs`; `complete_one` drains queued run losslessly.
  - `record_run_completion` with earlier timestamp preserves later `last_run_at` and still increments `run_count`.
- **`noko-cliargs`**:
  - Four-token short-flag/help/terminator regression: `["-ab", "-h", "--", "-ab"]` -> `[ShortFlag("ab"), ShortFlag("h"), Terminator, Positional("-ab")]` (length 4; `is_help_token` true only on `ShortFlag("h")`).
  - Tokens after `--` always classified as `Positional` (never `--help` or flag).
  - `--opt=-val` succeeds; `--opt -val` fails when `reject_leading_dash = true`.
  - `validate_remote_selector`: `(--remote foo, all_remotes=true)` -> error; `(--remote "*", false)` -> error; `(--remote "", false)` -> error; `(--remote foo, false)` -> `Named("foo")`.
- **`noko-jsengine`**:
  - `true`/`false` pass; `1`, `"x"`, `null`, `undefined` -> `JsError::NonBoolean`; syntactically valid nonterminating expression `(() => { while (true) {} })()` -> `JsError::Interrupted` within small budget; malformed bare `while(true){}` -> `JsError::Syntax`; global mutation in call 1 is absent in call 2.
- **`noko-regexpx`**:
  - Positive/negative lookahead, lookbehind, backreferences, multi-byte UTF-8 byte-offset accuracy, catastrophic backtracking pattern `(a+)+b` -> `BacktrackLimitExceeded`.

---

## 4. Module Status and Dependencies

| Task / Module | Target Path | Depends On | Status |
|---------------|-------------|------------|--------|
| `noko-cron` | `crates/foundation/noko-cron/` | `p0-foundation-workspace`, `Foundation/Cron.lean` | NOT_STARTED |
| `noko-routine` | `crates/foundation/noko-routine/` | `p0-foundation-workspace`, `Foundation/Routine.lean` | NOT_STARTED |
| `noko-cliargs` | `crates/foundation/noko-cliargs/` | `p0-foundation-workspace`, `Foundation/CliArgs.lean` | NOT_STARTED |
| `noko-jsengine` | `crates/foundation/noko-jsengine/` | `p0-foundation-workspace` | NOT_STARTED |
| `noko-regexpx` | `crates/foundation/noko-regexpx/` | `p0-foundation-workspace` | NOT_STARTED |

---

## 5. Verification Commands and Completion Criteria

Executed only after the global D17 gate is satisfied:

- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-cron -p noko-routine -p noko-cliargs -p noko-jsengine -p noko-regexpx` -> all unit and DST/backtracking/sandbox tests pass.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-cron -p noko-routine -p noko-cliargs -p noko-jsengine -p noko-regexpx --all-targets -- -D warnings` -> exits `0`.
- `CARGO_TERM_QUIET=true cargo nextest run -p noko-archtest` -> confirms `unsafe_code = "forbid"` and zero upward/SQLite dependencies.

### Completion Criteria

- [ ] Global D17 cross-domain gate satisfied before execution
- [ ] All five crates implemented without exposing third-party engine types in public APIs
- [ ] `noko-cron`, `noko-routine`, and `noko-cliargs` match their `NokoSpec.Foundation` Lean contracts
- [ ] All tests, clippy, and archtest pass on macOS and Linux

---

## 6. Progress Log

### Session: 2026-11-28 (Wave 1 Planning)
**Tasks Completed**: Plan authored against accepted design docs (`architecture.md`, `dependencies.md`, `design-lean-verification.md`).
**Blockers**: Execution gated by Global D17 Prerequisite.

## Related Plans

- **Depends On**: `p0-foundation-workspace.md`, `w1-lean-cron-routine.md`, `w1-lean-cliargs.md`, Global D17 gate
- **Next**: `p0-release-supply-chain.md`
