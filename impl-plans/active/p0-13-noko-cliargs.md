# IMPL-00B Wave 2: noko-cliargs Implementation Plan

**Plan ID**: `p0-13-noko-cliargs`
**Status**: In Progress (Step 6 implemented; formal review pending)
**Parent Umbrella**: `impl-plans/active/p0-foundation-cron-cliargs.md`
**Depends On**: `p0-08-workspace-deps-scaffolds`
**Design Reference**: `design-docs/specs/architecture.md` (§3.1, §7.1); `design-docs/specs/command.md` (§2); `design-docs/specs/design-lean-verification.md` (§4.7); `formal/NokoSpec/Foundation/CliArgs.lean`

---

## 1. Intent, Context, and Ownership

Implement `crates/foundation/noko-cliargs`, the shared flag-grammar scanner primitives, `OutputFormat`/`Scope` CLI enums, and `--remote`/`--all-remotes` mutual-exclusion validator matching `formal/NokoSpec/Foundation/CliArgs.lean` verbatim.

`Cargo.toml` (`[lints] workspace = true`, `unsafe_code = "forbid"`) and `Cargo.lock` are pre-scaffolded and frozen by Wave 1 (`p0-08-workspace-deps-scaffolds`). This worker touches ONLY `crates/foundation/noko-cliargs/{src,tests}` and its own Progress Log.

### Write Ownership

- **writePaths**: `crates/foundation/noko-cliargs/src`, `crates/foundation/noko-cliargs/tests`, `impl-plans/active/p0-13-noko-cliargs.md`, `target`, `.mise/cache`
- **sharedPaths**: `[]`
- **artifactRoots**: `target`, `.mise/cache`

### Non-Goals and Forbidden Actions

- Do NOT touch `Cargo.toml`, `Cargo.lock`, `mise.toml`, `AGENTS.md`, `formal/NokoSpec/`, or any other crate.
- Do NOT use `ShortFlag(char)`: per `formal/NokoSpec/Foundation/CliArgs.lean:5,34` and `design-lean-verification.md` §4.7 (`IMPL-00B-DESIGN-03`), `Token::ShortFlag(String)` is authoritative and supersedes the draft `char` signature in `p0-foundation-cron-cliargs.md` Task 3 so multi-character short-flag suffixes (like `"-ab"`) preserve their full payload and `scanAll_length` holds.
- Do NOT implement full `noko` subcommand routing (`bins/noko`, Phase 7).
- Do NOT use `unsafe` (`unsafe_code = "forbid"`) or ambient `std::env` reads in `src/`.

---

## 2. Repository Patterns to Follow

- Authoritative Lean model: `formal/NokoSpec/Foundation/CliArgs.lean:3-179` (`Token`, `ScanState`, `isHelpToken`, `splitEquals`, `classifyArg`, `nextToken`, `consumeValue`, `scanAll`, `RemoteSelector`, `validateRemoteSelector`).
- Pure-Rust crate layout & `thiserror` error enum: `crates/foundation/noko-retry/src/{lib.rs,policy.rs}`.
- Coding standards: `.claude/skills/rust-coding-standards/SKILL.md` (every `.rs` file strictly `< 1000` lines).

---

## 3. Deliverables and Module Specifications

Files: `crates/foundation/noko-cliargs/src/{lib.rs,error.rs,scanner.rs,remote.rs,common.rs}` and tests under `crates/foundation/noko-cliargs/tests/`.

1. **`error.rs`**:
   - `#[derive(Debug, Clone, PartialEq, Eq, thiserror::Error)] pub enum CliArgsError`: `MissingValue`, `LeadingDashValue(String)`, `RemoteMutuallyExclusive`, `RemoteEmptyName`, `RemoteWildcardRejected`, `InvalidOutputFormat(String)`, `InvalidScope(String)`.
2. **`scanner.rs`** (1-to-1 with `CliArgs.lean`):
   - `#[derive(Debug, Clone, PartialEq, Eq)] pub enum Token`:
     - `LongFlag(String)`
     - `ShortFlag(String)` (**authoritative `String` payload**, preserving full suffix after single `-`)
     - `AttachedValue { flag: String, value: String }` (splits at FIRST `=` after `--`, keeping any subsequent `=` or leading `-` inside `value`)
     - `Terminator` (exact `"--"`)
     - `Positional(String)` (includes single `"-"`, non-dash tokens, and ALL tokens after `--`)
   - `Token::is_help_token(&self) -> bool`: `true` ONLY for `Token::LongFlag(s) if s == "help"` or `Token::ShortFlag(s) if s == "h"` (never `Positional`, never `ShortFlag("ab")`, never `ShortFlag("help")`).
   - `pub fn classify_arg(arg: &str) -> Token`: exact match to `CliArgs.lean::classifyArg` (`"--"` -> `Terminator`; `"--<rest>"` split on first `=` -> `AttachedValue` or `LongFlag`; `"-"` -> `Positional("-")`; `"-<rest>"` -> `ShortFlag(rest)`; else `Positional(arg)`).
   - `pub struct Scanner<'a>` over `&'a [String]` (storing cursor `index: usize` and `after_terminator: bool`):
     - `Scanner::new(args: &'a [String]) -> Self`
     - `next_token(&mut self) -> Option<Token>` (after terminator emits `Positional(arg)` verbatim; sets `after_terminator = true` upon emitting `Terminator`; always advances cursor by 1)
     - `peek(&self) -> Option<Token>` (pure preview without advancing cursor)
     - `consume_value(&mut self, reject_leading_dash: bool) -> Result<String, CliArgsError>` (returns `MissingValue` on EOF; if `reject_leading_dash && arg.starts_with('-')` returns `LeadingDashValue(arg)` without consuming or consuming? Match `CliArgs.lean::consumeValue`: on error returns `Err` without advancing cursor; on `Ok` advances cursor and preserves `after_terminator`)
     - `rest(&mut self) -> Vec<String>` (consumes and returns all remaining arguments verbatim as `Vec<String>`)
     - `scan_all(args: &[String]) -> Vec<Token>` (returns exact `args.len()` tokens matching `scanAll_length`).
3. **`common.rs`** (`command.md` §2):
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "lowercase")] pub enum OutputFormat { Jsonl, Json, Text, Table }` + `FromStr<Err = CliArgsError>`.
   - `#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)] #[serde(rename_all = "lowercase")] pub enum Scope { Auto, Project, User, All }` + `FromStr<Err = CliArgsError>` (explicitly rejecting `"direct"` with `InvalidScope`).
4. **`remote.rs`** (1-to-1 with `CliArgs.lean::validateRemoteSelector`):
   - `#[derive(Debug, Clone, PartialEq, Eq)] pub enum RemoteSelector { Local, Named(String), AllRemotes }`.
   - `pub fn validate_remote_selector(remote: Option<&str>, all_remotes: bool) -> Result<RemoteSelector, CliArgsError>`:
     - `(Some(_), true)` -> `Err(RemoteMutuallyExclusive)`
     - `(None, true)` -> `Ok(RemoteSelector::AllRemotes)`
     - `(None, false)` -> `Ok(RemoteSelector::Local)`
     - `(Some(""), false)` -> `Err(RemoteEmptyName)`
     - `(Some("*"), false)` -> `Err(RemoteWildcardRejected)`
     - `(Some(name), false)` -> `Ok(RemoteSelector::Named(name.to_owned()))`.

---

## 4. Key Pitfalls and Required Test Cases

- **Pitfalls**:
  - `IMPL-00B-DESIGN-03`: Do NOT truncate `"-ab"` to `'a'`, do NOT split `"-ab"` into two tokens, and do NOT classify `"-ab"` as `Positional` — `classify_arg("-ab")` MUST return `Token::ShortFlag("ab".into())`!
  - `classify_arg("-")` MUST return `Token::Positional("-".into())`, NOT `ShortFlag("")`.
  - `classify_arg("--opt=a=b")` splits on the FIRST `=`: `AttachedValue { flag: "opt", value: "a=b" }`; `classify_arg("--opt=-x")` yields `AttachedValue { flag: "opt", value: "-x" }`; `classify_arg("--opt=")` yields `AttachedValue { flag: "opt", value: "" }`.
  - After `--`, `"--help"` and `"-h"` MUST be `Positional` with `is_help_token() == false`.
- **Test cases (input -> expected)**:
  - **Four-token short-flag/help/terminator regression (`IMPL-00B-DESIGN-03`)**: `scan_all(&["-ab", "-h", "--", "-ab"])` -> `[ShortFlag("ab"), ShortFlag("h"), Terminator, Positional("-ab")]`, length `== 4`, and `tokens.iter().map(Token::is_help_token).collect::<Vec<_>>() == [false, true, false, false]`.
  - `scan_all(&["--output=json", "--", "--help", "-h"])` -> `[AttachedValue { flag: "output", value: "json" }, Terminator, Positional("--help"), Positional("-h")]`; none of the post-terminator tokens satisfy `is_help_token()`.
  - `classify_arg("-")` -> `Positional("-")`; `classify_arg("--opt=a=b")` -> `AttachedValue { flag: "opt", value: "a=b" }`; `classify_arg("--opt=-x")` -> `AttachedValue { flag: "opt", value: "-x" }`; `classify_arg("--opt=")` -> `AttachedValue { flag: "opt", value: "" }`.
  - `consume_value`: `["-val"]` with `reject_leading_dash = true` -> `Err(LeadingDashValue("-val"))` (cursor unchanged); with `reject_leading_dash = false` -> `Ok("-val")`; empty slice -> `Err(MissingValue)`.
  - `validate_remote_selector`: `(Some("prod"), true)` -> `Err(RemoteMutuallyExclusive)`; `(Some("*"), false)` -> `Err(RemoteWildcardRejected)`; `(Some("*"), true)` -> `Err(RemoteMutuallyExclusive)`; `(Some(""), false)` -> `Err(RemoteEmptyName)`; `(None, false)` -> `Ok(Local)`; `(None, true)` -> `Ok(AllRemotes)`; `(Some("prod"), false)` -> `Ok(Named("prod"))`.
  - `Scope::from_str("direct")` -> `Err(InvalidScope(_))`; valid `"auto"`, `"project"`, `"user"`, `"all"` succeed; `OutputFormat::from_str` accepts `"jsonl"`, `"json"`, `"text"`, `"table"` and rejects unknown strings.
  - `proptest`: for arbitrary `Vec<String>`, `scan_all(&args).len() == args.len()`, and every token after the first `"--"` is `Token::Positional` with `is_help_token() == false`.

---

## 5. Verification Commands and Completion Criteria

Run in foreground from repo root (all must exit `0`):
- `CARGO_TERM_QUIET=true cargo check -p noko-cliargs --lib --locked` -> library compiles cleanly without `[dev-dependencies]` unification.
- `CARGO_TERM_QUIET=true cargo fmt -p noko-cliargs -- --check` -> formatting clean.
- `CARGO_TERM_QUIET=true cargo clippy -p noko-cliargs --all-targets --locked -- -D warnings` -> zero warnings.
- `CARGO_TERM_QUIET=true NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 cargo nextest run -p noko-cliargs --locked` -> all scanner, 4-token `ShortFlag(String)`, remote-selector, scope/output, and property tests pass.

### Completion Criteria

- [x] All modules (`lib`, `error`, `scanner`, `remote`, `common`) implemented with `unsafe_code = "forbid"` and zero `std::env` in `src/`
- [x] `Token::ShortFlag(String)` matches `formal/NokoSpec/Foundation/CliArgs.lean` including the 4-token `["-ab", "-h", "--", "-ab"]` regression (`IMPL-00B-DESIGN-03`)
- [x] Every file strictly `< 1000` lines; check `--lib`, fmt, clippy `-D warnings`, and nextest `--locked` exit `0`; Progress Log updated

---

## 6. Progress Log

### Session: 2026-11-28 (Step 4 Plan Creation)
- Plan authored against accepted `architecture.md`, `design-lean-verification.md` §4.7 (`IMPL-00B-DESIGN-03`), `CliArgs.lean`, and `p0-foundation-cron-cliargs.md`.
- Pending Wave 2 execution after `p0-08-workspace-deps-scaffolds`.

### Session: 2026-11-28 (Step 6 Implementation)
- Implemented scanner, errors, common enums, and remote selection with Lean parity, including the four-token regression and property tests.
- Scoped library check, formatting, clippy, and nextest passed; nextest ran 7 tests with 0 failures. Logs: `tmp/impl-00b-p0-foundation-part-b/p0-13-noko-cliargs/final-{check,fmt,clippy,nextest}.log`.
- Formal integrity and adversarial reviews and integration remain downstream.
