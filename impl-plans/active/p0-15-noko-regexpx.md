# IMPL-00B Wave 2: noko-regexpx Implementation Plan

**Plan ID**: `p0-15-noko-regexpx`
**Status**: In Progress (Wave 2 — IMPL-00B Owner-Authorized)
**Parent Umbrella**: `impl-plans/active/p0-foundation-cron-cliargs.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§3.1, §7.1); `design-docs/specs/dependencies.md` (§2.2); `design-docs/specs/design-verification-cutover.md` (`P1`)

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-regexpx`, the bounded lookaround and backreference regex engine wrapping `fancy-regex` behind crate-owned types (`Regexpx`, `RegexOptions`, `RegexError`, `MatchRange`, `Captures`) with configurable backtracking limits and explicit pre-scan rejection of known divergent ICU-only constructs (`P1`).

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `crates/foundation/noko-regexpx/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-regexpx/src`, `crates/foundation/noko-regexpx/tests`, `impl-plans/active/p0-15-noko-regexpx.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- NEVER expose `fancy_regex` or `regex` types in any public API signature or error variant.
- Do NOT implement JSON Schema validation (`noko-session`, Phase 4).
- Do NOT use `unsafe` (`unsafe_code = "forbid"`) or ambient `std::env` reads in `src/`.

---

## 2. Repository Patterns to Follow

- Pure-Rust foundation crate layout & `thiserror` error enum: `crates/foundation/noko-redact/src/lib.rs`, `crates/foundation/noko-retry/src/lib.rs`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-regexpx/src/{lib.rs,error.rs,scan.rs}` and tests under `crates/foundation/noko-regexpx/tests/`.

1. **`error.rs`**:
   - `#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)] pub enum RegexError`: `Syntax { pattern: String, message: String }`, `UnsupportedIcuConstruct { pattern: String, detail: String }`, `BacktrackLimitExceeded`.
2. **`scan.rs`**:
   - Pre-scan `validate_supported_dialect(pattern: &str) -> Result<(), RegexError>` walking pattern bytes/chars (respecting escaped sequences `\\`, `\Q...\E`, and character classes `[...]`) to explicitly reject known divergent ICU-only constructs with `RegexError::UnsupportedIcuConstruct` rather than matching silently differently:
     - Possessive quantifiers outside character classes (`*+`, `++`, `?+`, `{m,n}+`) if not supported identically or flagged per `P1` — wait: check `fancy-regex` support! Note `fancy-regex` does NOT support ICU `\X` (extended grapheme cluster), `\N{NAME}` (named Unicode character), `\G` (previous match end anchor), `\cX` (control char escape), `(?w)` (UWORD flag), or nested character-class set operations (`[[a-z]--[m-p]]`, `[[a-z]&&[m-p]]`) — reject each of those explicitly with `UnsupportedIcuConstruct`! (If possessive quantifiers are supported natively by the pinned `fancy-regex` version, verify via test; if unsupported, either reject explicitly or normalize cleanly — do NOT silently match differently.)
3. **`lib.rs`**:
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct RegexOptions { pub case_insensitive: bool, pub multiline: bool, pub dot_all: bool, pub backtrack_limit: usize }`.
   - `Default` for `RegexOptions`: `case_insensitive: false`, `multiline: false`, `dot_all: false`, `backtrack_limit: 1_000_000`.
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq)] pub struct MatchRange { pub start: usize, pub end: usize }`.
   - `#[derive(Debug, Clone, PartialEq, Eq)] pub struct Captures { groups: Vec<Option<MatchRange>> }` with `len()`, `is_empty()`, `get(index: usize) -> Option<MatchRange>`, `as_str<'a>(&self, index: usize, haystack: &'a str) -> Option<&'a str>`.
   - `#[derive(Debug, Clone)] pub struct Regexpx` (wrapping `fancy_regex::Regex` + original `pattern: String`):
     - `Regexpx::compile(pattern: &str, opts: RegexOptions) -> Result<Self, RegexError>`: runs `scan::validate_supported_dialect(pattern)?`, applies inline flag prefix `(?i)`/`(?m)`/`(?s)` as configured by `opts` via `fancy_regex::RegexBuilder::new(...)` with `.backtrack_limit(opts.backtrack_limit)` (and `case_insensitive`/`multi_line`/`dot_matches_new_line` if supported on `RegexBuilder`), maps compile errors to `RegexError::Syntax`.
     - `as_str(&self) -> &str`
     - `is_match(&self, haystack: &str) -> Result<bool, RegexError>`
     - `find_byte_range(&self, haystack: &str) -> Result<Option<MatchRange>, RegexError>`
     - `captures(&self, haystack: &str) -> Result<Option<Captures>, RegexError>`
     - Maps `fancy_regex::Error::RuntimeError(RuntimeError::BacktrackLimitExceeded | StackOverflow)` to `RegexError::BacktrackLimitExceeded`.
   - `pub fn quote_meta(literal: &str) -> String` (delegating to `regex::escape(literal)`).

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - Pre-scanner in `scan.rs` must NOT false-positive on escaped literal `\X` inside `\\X` (escaped backslash followed by literal `X`) or inside `\Q...\E` literal quotes!
  - Multi-byte UTF-8 byte offsets: `find_byte_range` and `Captures::get` MUST return valid UTF-8 byte boundaries (`haystack.is_char_boundary(start)` and `is_char_boundary(end)`).
  - Do NOT silently swallow `fancy_regex::Error::RuntimeError(BacktrackLimitExceeded)` as `Ok(false)` — MUST propagate `Err(RegexError::BacktrackLimitExceeded)`.
- **Test cases (input -> expected)**:
  - Positive lookahead `foo(?=bar)` on `"foobar"` -> `Ok(Some(MatchRange { start: 0, end: 3 }))`; on `"foobaz"` -> `Ok(None)`.
  - Negative lookahead `foo(?!bar)` on `"foobaz"` -> `Ok(true)`; on `"foobar"` -> `Ok(false)`.
  - Positive/negative lookbehind `(?<=@)\w+` on `"hi @noko"` -> `Ok(Some(MatchRange { start: 4, end: 8 }))`; `(?<!@)noko` on `"@noko"` -> `Ok(false)`.
  - Backreference `(\w+)-\1` on `"abc-abc"` -> `Ok(true)` with capture group 1 `"abc"`; on `"abc-def"` -> `Ok(false)`.
  - Multi-byte UTF-8 / CJK / accented text: pattern `(?<=日本語)\w+` on `"前日本語abc後"` -> exact byte range slicing to `"abc"` on valid UTF-8 char boundaries.
  - Catastrophic backtracking (`P1`): pattern `(a+)+b` with `RegexOptions { backtrack_limit: 10_000, ..Default::default() }` on `"a".repeat(30)` -> `Err(RegexError::BacktrackLimitExceeded)`.
  - ICU dialect rejection (`P1`): `\X`, `\N{LATIN SMALL LETTER A}`, `\Gfoo`, `(?w)\w+`, `[[a-z]--[m-p]]` -> `Err(RegexError::UnsupportedIcuConstruct { .. })`; escaped `\\X` -> compiles cleanly as literal `\X`.
  - Options: `case_insensitive`, `multiline`, `dot_all` each behave accurately.
  - `quote_meta("a.b[0](c)+?")` -> matches literal `"a.b[0](c)+?"` and rejects `"axb0c"`.
  - `proptest`: `quote_meta(s)` compiled via `Regexpx::compile` always matches `s` itself cleanly.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-regexpx --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-regexpx -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-regexpx --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-regexpx --locked` -> all lookaround, backreference, UTF-8, backtrack-limit, ICU-rejection, and proptest checks pass.

### Completion Criteria

- [ ] All modules (`lib`, `error`, `scan`) implemented with `unsafe_code = "forbid"`, zero `std::env` in `src/`, and zero `fancy_regex`/`regex` types in public API
- [ ] Backtracking cap (`P1`) and ICU dialect rejection verified
- [ ] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented the wrapper, dialect scanner, and behavioral tests in the assigned crate.
- The required `(a+)+b` limit assertion fails: the pinned engine delegates this expression to its linear matcher and returns `Ok(false)`. The exact acceptance requirement remains unresolved; verification results are recorded in plan-local evidence.
- Formal review and integration remain downstream.

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md` §3.1, `p0-foundation-cron-cliargs.md`, and `P1`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.
