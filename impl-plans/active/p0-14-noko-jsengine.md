# IMPL-00B Wave 2: noko-jsengine Implementation Plan

**Plan ID**: `p0-14-noko-jsengine`
**Status**: In Progress (Wave 2 — IMPL-00B Owner-Authorized)
**Parent Umbrella**: `impl-plans/active/p0-foundation-cron-cliargs.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§3.1, §7.1); `design-docs/specs/dependencies.md` (§2.2); `design-docs/specs/design-verification-cutover.md` (`P4`, `P10`)

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-jsengine`, the sandboxed pure-Rust JavaScript boolean filter evaluator over `boa_engine` hidden completely behind crate-owned types (`JsFilterEngine`, `BoaFilterEngine`, `JsLimits`, `JsError`), enforcing strict boolean return values, isolated per-call contexts, expression/variable byte caps, instruction/duration interruption budgets, and `CancellationToken` abort (`P4`, `P10`).

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `crates/foundation/noko-jsengine/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-jsengine/src`, `crates/foundation/noko-jsengine/tests`, `impl-plans/active/p0-14-noko-jsengine.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- NEVER expose `boa_engine` types in any public type, trait, error variant, or function signature.
- NEVER coerce truthy/falsy JS values (`1`, `"x"`, `null`, `undefined`, `{}`, `[]`) to `bool`; reject all non-booleans with `JsError::NonBoolean`.
- NEVER change the expression-only evaluator to accept raw statements just to make bare `while(true){}` execute: per `architecture.md` §3.1 (`IMPL-00B-DESIGN-04`), bare `while(true){}` MUST return `JsError::Syntax`, while syntactically valid nonterminating expression `(() => { while (true) {} })()` exercises `P10` interruption and MUST return `JsError::Interrupted`.
- Do NOT use `unsafe` (`unsafe_code = "forbid"`) or ambient `std::env` reads in `src/`.

---

## 2. Repository Patterns to Follow

- Check exact pinned `boa_engine` version and interruption API recorded in `impl-plans/active/p0-08-workspace-deps-scaffolds.md` Section 6 Progress Log.
- Pure-Rust crate layout & `thiserror` error enum: `crates/foundation/noko-redact/src/lib.rs`, `crates/foundation/noko-retry/src/lib.rs`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-jsengine/src/{lib.rs,error.rs,boa.rs}` and integration tests under `crates/foundation/noko-jsengine/tests/`.

1. **`error.rs`**:
   - `#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)] pub enum JsError`: `Syntax(String)`, `Exception(String)`, `NonBoolean { got: String }`, `Interrupted`, `ExpressionTooLarge`, `VariablesTooLarge`, `UnsupportedValue(String)`.
2. **`lib.rs`**:
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct JsLimits { pub max_duration: Duration, pub max_instructions: u64, pub max_expression_bytes: usize, pub max_variable_bytes: usize }`.
   - `Default` for `JsLimits`: `max_duration: Duration::from_secs(5)`, `max_instructions: 1_000_000` (bounded instruction/loop budget), `max_expression_bytes: 64 * 1024`, `max_variable_bytes: 8 * 1024 * 1024`.
   - `pub trait JsFilterEngine: Send + Sync { fn eval_bool(&self, expr: &str, vars: &serde_json::Map<String, serde_json::Value>, cancel: CancellationToken) -> Result<bool, JsError>; }`.
   - Re-export `BoaFilterEngine`, `JsError`, `JsFilterEngine`, `JsLimits`.
3. **`boa.rs`**:
   - `#[derive(Debug, Clone, Default)] pub struct BoaFilterEngine { limits: JsLimits }` with `BoaFilterEngine::new(limits: JsLimits) -> Self`, `limits(&self) -> JsLimits`, implementing `JsFilterEngine`:
     - Pre-execution checks (before building `boa_engine::Context`):
       1. If `cancel.is_cancelled()` -> `Err(JsError::Interrupted)`.
       2. If `expr.len() > limits.max_expression_bytes` -> `Err(JsError::ExpressionTooLarge)`.
       3. Measure serialized byte size of `vars` (via `serde_json::to_vec(vars)` or bounded counting writer): if `> limits.max_variable_bytes` -> `Err(JsError::VariablesTooLarge)`.
     - Build a **fresh isolated `boa_engine::Context`** per call (zero shared globals across calls, no filesystem/network/timer host functions, no `console`/`process`).
     - Configure execution limits (`RuntimeLimits`: loop iteration limit and recursion limit derived from `limits.max_instructions`, plus wall-clock `max_duration` and `cancel.is_cancelled()` check via `boa_engine` `HostHooks` / execution hook / `RuntimeLimits` — verify exact `boa_engine` API on the pinned version; if `boa_engine`'s `RuntimeLimits::set_loop_iteration_limit` handles tight loops and a wall-clock/cancellation hook or chunked loop limit handles `max_duration` and `CancellationToken`, ensure BOTH loop-budget exhaustion AND external `cancel` abort cleanly into `JsError::Interrupted`!).
     - Bind each entry `(k, v)` of `vars` onto the context global object by converting `serde_json::Value` cleanly into `boa_engine::JsValue` (e.g., `JsValue::from_json(&v, &mut ctx)`), rejecting invalid/unconvertible values with `JsError::UnsupportedValue`.
     - Wrap `<expr>` strictly in expression position: `format!("(function() {{ return ({expr}); }})()")`.
     - Distinguish parse/syntax errors (`SyntaxError` -> `JsError::Syntax`), runtime budget/cancellation errors (`RuntimeLimitError` or `cancel.is_cancelled()` -> `JsError::Interrupted`), and other JS exceptions (`JsError::Exception`).
     - Inspect the returned `JsValue`: ONLY `JsValue::Boolean(b)` returns `Ok(b)`; any other value (`Integer`, `Rational`, `String`, `Null`, `Undefined`, `Object`, `Symbol`, `BigInt`) returns `Err(JsError::NonBoolean { got })` with a clean type label (`"number"`, `"string"`, `"null"`, `"undefined"`, `"object"`, etc.).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `IMPL-00B-DESIGN-04`: Bare `while(true){}` inside `(function() { return (while(true){}); })()` is a JS `SyntaxError`! Test runaway interruption with `(() => { while (true) {} })()` (and also test recursive runaway `(() => { function f(){ return f(); } return f(); })()` -> `JsError::Interrupted`) under a small configured budget, while testing bare `while(true){}` separately to verify `JsError::Syntax`.
  - Distinguish `RuntimeLimitError` from ordinary JS exceptions (`throw new Error("boom")` -> `JsError::Exception`, whereas exceeding `max_instructions`/`max_duration` or firing `cancel` -> `JsError::Interrupted`).
  - Reject pre-cancelled `CancellationToken` immediately with `JsError::Interrupted`.
  - Ensure global mutation in call 1 (`(() => { globalThis.leaked = 42; return true; })()`) is completely absent in call 2 (`typeof globalThis.leaked === "undefined"` -> `Ok(true)`).
- **Test cases (input -> expected)**:
  - `true` -> `Ok(true)`; `false` -> `Ok(false)`.
  - Variable binding: `vars = { "count": 5, "tag": "prod", "nested": { "ok": true } }`, expr `count > 3 && tag === "prod" && nested.ok` -> `Ok(true)`.
  - Strict non-boolean rejection: `"1"`, `"\"x\""`, `"null"`, `"undefined"`, `"({})"`, `"[]"` -> each returns `Err(JsError::NonBoolean { .. })`.
  - **Runaway interruption (`IMPL-00B-DESIGN-04`, `P10`)**: `(() => { while (true) {} })()` with small limits (e.g. `max_instructions: 10_000`, `max_duration: Duration::from_millis(200)`) -> returns `Err(JsError::Interrupted)` promptly well within timeout.
  - **Malformed syntax separation (`IMPL-00B-DESIGN-04`)**: bare `"while(true){}"` and `"1 +"` -> each returns `Err(JsError::Syntax(_))` (distinct from `Interrupted`).
  - Runtime exception: `(() => { throw new Error("boom"); })()` -> `Err(JsError::Exception(_))`.
  - Pre-cancelled `CancellationToken`: `"true"` with cancelled token -> `Err(JsError::Interrupted)`.
  - Live `CancellationToken` abort (if supported via hook or wall-clock check): runaway expression cancelled from another thread after 20 ms -> `Err(JsError::Interrupted)` promptly.
  - Context isolation: call 1 sets `globalThis.leaked = 1` returning `true`; call 2 evaluates `typeof globalThis.leaked === "undefined"` -> `Ok(true)`.
  - Byte limits: `expr.len() > max_expression_bytes` -> `Err(JsError::ExpressionTooLarge)`; serialized `vars` exceeding `max_variable_bytes` -> `Err(JsError::VariablesTooLarge)`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-jsengine --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-jsengine -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-jsengine --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-jsengine --locked` -> all boolean, non-boolean, `P10` interruption, syntax, isolation, and byte-limit tests pass.

### Completion Criteria

- [x] All modules (`lib`, `error`, `boa`) implemented with `unsafe_code = "forbid"`, zero `std::env` in `src/`, and zero `boa_engine` types in public API
- [x] `(() => { while (true) {} })()` returns `JsError::Interrupted` under small budget and bare `while(true){}` returns `JsError::Syntax` (`IMPL-00B-DESIGN-04`)
- [x] Context isolation, strict boolean checking, and byte limits verified
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md` §3.1 (`IMPL-00B-DESIGN-04`), `p0-foundation-cron-cliargs.md`, and `P4`/`P10`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented isolated Boa expression evaluation, strict booleans, input caps, cooperative opcode budgets, and cancellation and deadline checks between execution yields.
- Scoped check, fmt, clippy, and nextest passed; nextest ran 4 tests. Logs: `tmp/impl-00b-p0-foundation-part-b/p0-14-noko-jsengine/`.
- Limitation: Boa 0.22 cannot preempt parsing, compilation, or a native built-in during a single execution step. Hard interruption across those operations requires an approved execution isolation or engine change. Formal review and integration remain downstream.
