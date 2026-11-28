# IMPL-00B Wave 2: noko-routine Implementation Plan

**Plan ID**: `p0-12-noko-routine`
**Status**: In Progress (implementation complete; review pending)
**Parent Umbrella**: `impl-plans/active/p0-foundation-cron-cliargs.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§3.1, §7.1); `design-docs/specs/command.md` (§4.10); `design-docs/specs/design-lean-verification.md` (§4.6); `formal/NokoSpec/Foundation/Routine.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-routine`, the SQLite-free event overlap policy resolver, bounded overlap state machine, and `RoutineRecord` domain model matching `formal/NokoSpec/Foundation/Routine.lean` and `design-docs/specs/command.md` Section 4.10.

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`, depending only on `noko-clock`, `chrono` with `features = ["serde"]`, `serde` with `features = ["derive"]`, and `thiserror`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `crates/foundation/noko-routine/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-routine/src`, `crates/foundation/noko-routine/tests`, `impl-plans/active/p0-12-noko-routine.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- Do NOT link `noko-sqlitex` or add SQLite persistence here (`noko-store`, Phase 4 owns persistence).
- Do NOT use `unsafe` (`unsafe_code = "forbid"`) or ambient `std::env` reads in `src/`.

---

## 2. Repository Patterns to Follow

- Authoritative Lean model: `formal/NokoSpec/Foundation/Routine.lean:5-180` (`OverlapPolicy`, `OverlapSource`, `selectSettings`, `resolveOverlap`, `OverlapState`, `admit`, `completeOne`, `recordRunCompletion`).
- Shared UTC timestamp type: `noko_clock::InstantUtc` (`crates/foundation/noko-clock/src/lib.rs:10`).
- Pure-Rust state-machine crate style: `crates/foundation/noko-retry/src/{lib.rs,policy.rs}`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-routine/src/{lib.rs,error.rs,overlap.rs,record.rs}` and tests under `crates/foundation/noko-routine/tests/`.

1. **`error.rs`**:
   - `#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)] pub enum RoutineError`: `InvalidPolicy(String)`, `InvalidMaxQueuedRuns(i64)`, `InvalidMaxConcurrentRuns(i64)`, `InvalidLimit(u32)`.
2. **`overlap.rs`** (1-to-1 with `Routine.lean`):
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")] pub enum OverlapPolicy { Skip, CancelRunning, Queue, Concurrent }` (parses `"skip"`, `"cancelRunning"`, `"queue"`, `"concurrent"`).
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")] pub enum OverlapSource { Binding, Workflow, Default }`.
   - `#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)] pub struct OverlapSettings { pub policy: Option<String>, pub max_queued_runs: Option<i64>, pub max_concurrent_runs: Option<i64> }`.
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)] pub struct ResolvedOverlap { pub policy: OverlapPolicy, pub source: OverlapSource, pub max_queued_runs: Option<u32>, pub max_concurrent_runs: Option<u32> }`.
   - `pub fn resolve_overlap(binding: Option<&OverlapSettings>, workflow: Option<&OverlapSettings>) -> Result<ResolvedOverlap, RoutineError>`:
     - Parse `policy: Option<String>` strictly (if `Some(raw)`, must parse to valid `OverlapPolicy`; unknown or empty string returns `Err(RoutineError::InvalidPolicy(raw))`).
     - Precedence matching `Routine.lean::selectSettings`: if `binding` specifies `policy: Some(_)`, use `(binding, OverlapSource::Binding)`; else if `workflow` specifies `policy: Some(_)`, use `(workflow, OverlapSource::Workflow)`; else `(default empty settings, OverlapSource::Default)` yielding `OverlapPolicy::Skip`.
     - Validate caps on the selected settings (reject `max_queued_runs <= 0` or `> u32::MAX` with `InvalidMaxQueuedRuns`; reject `max_concurrent_runs <= 0` or `> u32::MAX` with `InvalidMaxConcurrentRuns`).
     - Mismatched caps ignored on valid resolution: `max_queued_runs` is `Some(cap_or_1)` ONLY when `policy == Queue` (default `Some(1)`), else `None`; `max_concurrent_runs` is `Some(cap)` ONLY when `policy == Concurrent` and supplied, else `None`.
   - `#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)] pub struct OverlapState { pub active: u32, pub queued: u32 }`.
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub enum OverlapDecision { StartNow, SkipRun, CancelAndStart, Enqueue, RejectQueueFull }`.
   - `OverlapState::admit(&mut self, resolved: &ResolvedOverlap) -> OverlapDecision` (exact match to `Routine.lean::admit`: `Concurrent` uncapped increments `active` -> `StartNow`, capped increments iff `active < cap` else `SkipRun`; `CancelRunning` sets `active = 1` returning `StartNow` if `active == 0` else `CancelAndStart`; `Skip` sets `active = 1` -> `StartNow` if `active == 0` else `SkipRun`; `Queue` sets `active = 1` -> `StartNow` if `active == 0`, else increments `queued` -> `Enqueue` if `queued < max_queued`, else `RejectQueueFull`).
   - `OverlapState::complete_one(&mut self, resolved: &ResolvedOverlap) -> bool` (exact match to `Routine.lean::completeOne`: if `active > 0`, if `queued > 0` decrements `queued` and returns `true` to start the promoted run; else decrements `active` and returns `false`; if `active == 0`, no-op returning `false`).
3. **`record.rs`** (matching `design-docs/specs/command.md` §4.10):
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "camelCase")] pub enum RoutineStatus { Active, Disabled, Completed }`.
   - `#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)] pub struct RoutineRecord`: `id: String`, `name: String`, `task: String`, `schedule: String`, `workflow: String`, `bot_id: Option<String>`, `remote: Option<String>`, `completion_criteria: Option<String>`, `timezone: Option<String>`, `deactivate_workflow_on_completion: bool`, `overlap: Option<OverlapSettings>`, `instruction: Option<String>`, `status: RoutineStatus`, `last_run_at: Option<noko_clock::InstantUtc>`, `run_count: u64`, `created_at: noko_clock::InstantUtc`, `updated_at: noko_clock::InstantUtc`.
   - `#[derive(Debug, Clone, Default, PartialEq, Eq)] pub struct RoutineFilter { pub status: Option<RoutineStatus>, pub limit: Option<u32> }` with `RoutineFilter::validate(&self) -> Result<(), RoutineError>` enforcing `1..=1000` when `limit` is `Some`.
   - `pub fn record_run_completion(record: &mut RoutineRecord, at: noko_clock::InstantUtc)`: sets `last_run_at = Some(match record.last_run_at { None => at, Some(old) => old.max(at) })` and `run_count = record.run_count.saturating_add(1)` (never moves `last_run_at` backward; matches `Routine.lean::recordRunCompletion`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Serde spelling MUST be `camelCase`: `"cancelRunning"` (not `"cancel_running"`).
  - Under `selectSettings`, when binding supplies `policy: Some("skip")` and workflow supplies `policy: Some("queue")`, binding wins completely (workflow's `max_queued_runs` is NOT merged in).
  - Under `Queue` with `max_queued_runs: None`, resolved `max_queued_runs` MUST default to `Some(1)`.
  - `complete_one` when `active > 0 && queued > 0` MUST keep `active` unchanged, decrement `queued` by 1, and return `true`.
- **Test cases (input -> expected)**:
  - `resolve_overlap(None, None)` -> `Ok(ResolvedOverlap { policy: Skip, source: Default, max_queued_runs: None, max_concurrent_runs: None })`.
  - Binding `Skip` with `max_queued_runs = Some(3)` over workflow `Queue` -> `Ok` with `source = Binding`, `policy = Skip`, `max_queued_runs = None` (mismatched cap ignored).
  - `Queue` with `max_queued_runs = None` -> `Some(1)`; `max_queued_runs = Some(0)` or `Some(-1)` -> `Err(InvalidMaxQueuedRuns(_))`.
  - `Concurrent` with `max_concurrent_runs = Some(0)` or `Some(-1)` -> `Err(InvalidMaxConcurrentRuns(_))`.
  - Unknown policy `Some("bogus")` or `Some("")` -> `Err(InvalidPolicy(_))`.
  - `OverlapState` sequences & `proptest`: starting from `(0, 0)`, arbitrary sequences of `admit` and `complete_one` NEVER violate `active <= max_active` or `queued <= max_queued`, and `complete_one` with `queued > 0` drains queue losslessly (`true`).
  - `record_run_completion`: earlier timestamp `t0` after later `t1` preserves `last_run_at == Some(t1)` and increments `run_count` by 1.
  - `RoutineFilter::validate`: `Some(0)` and `Some(1001)` -> `Err(InvalidLimit(_))`; `Some(1)` and `Some(1000)` -> `Ok(())`.
  - Serde round-trip for `OverlapPolicy::CancelRunning` -> `"\"cancelRunning\""`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-routine --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-routine -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-routine --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-routine --locked` -> all unit and property tests pass.

### Completion Criteria

- [x] All modules (`lib`, `error`, `overlap`, `record`) implemented with `unsafe_code = "forbid"`, zero `std::env` in `src/`, and zero SQLite dependencies
- [x] Exact behavioral parity with `formal/NokoSpec/Foundation/Routine.lean` and `command.md` §4.10
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md`, `command.md` §4.10, `Routine.lean`, and `p0-foundation-cron-cliargs.md`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented overlap resolution, admission and queue promotion, routine records, and validation with unit and property coverage.
- Scoped check, fmt, clippy, and nextest gates passed; nextest ran 5 tests. Logs are under `tmp/impl-00b-p0-foundation-part-b/p0-12-noko-routine/`.
- The specified `u32` uncapped active counter saturates at `u32::MAX`; Lean uses unbounded naturals. Formal review and serial integration remain downstream.
