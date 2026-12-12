# Implementation Plan: CLI-SKILLS-05 Compile-Time Skill Embedding, CLI `--skill` Dispatch, and Global Help

- **Plan ID**: `cli-skills-05-embed-and-cli-dispatch`
- **Status**: `Completed`
- **Wave**: `2`
- **Depends On**:
  - `cli-skills-01-root-and-workflow`
  - `cli-skills-02-services-and-catalog`
  - `cli-skills-03-maintenance-config-security`
  - `cli-skills-04-extensions`
- **Design References**:
  - `design-docs/specs/design-cli-skills.md` (§4, §5, §6.1, §6.2, §7.1)
  - `design-docs/specs/command.md` (§2)
- **Write Paths**:
  - `src/skills.rs`
  - `src/lib.rs`
  - `src/cli/mod.rs`
  - `src/cli/help.rs`
  - `target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch`

## 1. Intent & Repository Context

Create `src/skills.rs` embedding all 43 `skills/noko*/SKILL.md` files (created in Wave 1) at compile time via `include_str!`, export `pub mod skills;` from `src/lib.rs`, wire argument-aware exact token-slice `--skill` pre-dispatch into `src/cli/mod.rs::main_entry` strictly before command parsing, environment capture, config admission, DB open, or network calls, and document `--skill` in `src/cli/help.rs::print()`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `crates/core/noko-surface/` (`--skill` is a global pre-dispatch CLI flag like `--help`/`--version` and MUST NOT be added to per-operation `Binding::Cli` option lists).
- Do NOT modify `skills/`, `tests/`, `testdata/`, `docs/`, `Cargo.toml`, `Cargo.lock`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Do NOT invoke any operational command parser (`crate::commands::parse`), `crate::composition::env::capture()`, `composition.runtime_config()`, or `std::env` when handling `--skill`.
- Keep every touched `.rs` file strictly under `1000` lines with `#![forbid(unsafe_code)]`.

## 3. Target Files, Exact Symbols & Signatures

Patterns to imitate: `src/cli/toplevel.rs:TopLevel`, `src/cli/mod.rs:main_entry` (`--version` arity check, `superseded::diagnostic`, `help_follows_flags`, `requests_help`), `src/cli/help.rs:print`.

1. `src/skills.rs` (new file, `#![forbid(unsafe_code)]`, ~160 lines):
   ```rust
   use crate::cli::toplevel::TopLevel;

   pub const ROOT_SKILL_NAME: &str = "noko";
   pub const ROOT_SKILL_PATH: &str = "skills/noko/SKILL.md";
   pub const ROOT_SKILL: &str = include_str!("../skills/noko/SKILL.md");

   #[derive(Debug, Clone, Copy, PartialEq, Eq)]
   pub struct SkillEntry {
       pub name: &'static str,
       pub command: Option<TopLevel>,
       pub rel_path: &'static str,
       pub content: &'static str,
   }

   pub const ALL: &[SkillEntry] = &[ /* root + all 42 TopLevel::ALL entries */ ];

   #[must_use]
   pub const fn root() -> &'static str { /* ROOT_SKILL */ }

   #[must_use]
   pub const fn for_command(top: TopLevel) -> &'static str { /* exhaustive match over all 42 TopLevel variants, no wildcard arm */ }
   ```
   - Include unit tests verifying `ALL.len() == 1 + TopLevel::ALL.len()` (43), `root() == ROOT_SKILL`, and every `TopLevel::ALL` command resolves via `for_command(top)` to its matching `ALL` entry with exact `name == format!("noko-{}", top.name())` and `rel_path == format!("skills/noko-{}/SKILL.md", top.name())`.
2. `src/lib.rs`:
   - Export `pub mod skills;`.
3. `src/cli/mod.rs`:
   - Root `--skill` dispatch right after `-V | --version` (before `intent` and `superseded::diagnostic`):
     - If `word == "--skill"`:
       - If `args.len() == 1`: `print!("{}", crate::skills::root()); return ExitStatus::Success;`
       - If `help_follows_flags(args)`: `help::print(); return ExitStatus::Success;`
       - Else: `eprintln!("unexpected argument to {word}\n{USAGE_HINT}"); return ExitStatus::Usage;`
   - Top-level & nested `--skill` dispatch after `TopLevel::from_word(word)` and after existing `--help`/`-h` handling (lines 66-108), strictly BEFORE `crate::commands::parse(top, &args[1..])`:
     - Define `const NON_CATALOGUED_SKILL_PATHS: &[&[&str]] = &[&["sandbox", "run"], &["package", "registry", "remove"], &["hook", "gemini"], &["model", "show"], &["provider", "save"]];`.
     - Define `fn is_standalone_skill_request(args: &[String]) -> bool`:
       1. Require `args.len() >= 2` and `args.last().map(String::as_str) == Some("--skill")`.
       2. Let `prefix = &args[..args.len() - 1]`. Require every token in `prefix` is non-empty, `!token.starts_with('-')`, and `!token.chars().any(|c| c.is_ascii_whitespace())`.
       3. If `prefix.len() == 1`, return `true`.
       4. Otherwise (`prefix.len() >= 2`), compare `prefix` element-wise against known command token slices (plus exact token-level alias normalizations `["gql", rest @ ..]` -> `["graphql", rest @ ..]` and `["workflow", "package", rest @ ..]` with `!rest.is_empty()` -> `["package", rest @ ..]`):
          - Any implemented `Binding::Cli { path, .. }` in `inventory::cli_inventory()`: split `path` on ASCII whitespace, skip `"noko"`, take leading tokens before any token starting with `'-'`, and match if candidate equals that exact slice or any non-empty strict prefix slice of it.
          - Any exact slice in `NON_CATALOGUED_SKILL_PATHS`.
       5. NEVER flatten `prefix` with `.join(" ")` and NEVER consult `positional_help::operands`.
     - When `is_standalone_skill_request(args)` is `true`:
       - Emit `print!("{}", crate::skills::for_command(top));` (using ORIGINAL `top`, never normalized alias) and return `ExitStatus::Success`.
   - Add unit tests in `src/cli/mod.rs` covering all positive and negative `is_standalone_skill_request` cases from `design-cli-skills.md` §7.1.
4. `src/cli/help.rs`:
   - Update `print()` to include:
     ```text
     Usage: noko <command> [arguments]

     Options:
       -h, --help     Show help
       -V, --version  Show version
       --skill        Show embedded Agent Skill (SKILL.md) for noko or <command>

     Commands:
     ```
     followed by the `TopLevel::ALL` loop unchanged.

## 4. Key Pitfalls & What Not To Do

- Use `print!("{}", ...)` NOT `println!("{}", ...)` — every `SKILL.md` ends with a single `\n`, so `println!` would add a double newline and break byte-for-byte equality with on-disk files.
- NEVER flatten `args` with `.join(" ")` for route lookup (would falsely accept quoted multiword token `"definition history"`).
- NEVER call `positional_help::operands` for route membership (contains wildcard fallback `_ if path.starts_with("noko workflow definition ")`).
- Always select output via `skills::for_command(top)` using the **original** `top` (`noko gql send-manager-message --skill` -> `noko-gql`; `noko workflow package registry remove --skill` -> `noko-workflow`; `noko package registry remove --skill` -> `noko-package`).
- Do NOT introduce prohibited words (`gateway`, `riela`, `addon`, `kaiba`, `monja`) or retired tokens (`ask`, `remote`, `bot`, `worker`, `pairing`) in `src/cli/help.rs` or `src/skills.rs`.

## 5. Test Cases (`input -> expected outcome`)

- `is_standalone_skill_request(["workflow", "--skill"]) -> true`
- `is_standalone_skill_request(["workflow", "show", "--skill"]) -> true`
- `is_standalone_skill_request(["workflow", "definition", "history", "--skill"]) -> true`
- `is_standalone_skill_request(["workflow", "package", "install", "--skill"]) -> true`
- `is_standalone_skill_request(["package", "registry", "remove", "--skill"]) -> true`
- `is_standalone_skill_request(["workflow", "package", "registry", "remove", "--skill"]) -> true`
- `is_standalone_skill_request(["sandbox", "run", "--skill"]) -> true`
- `is_standalone_skill_request(["graphql", "send-manager-message", "--skill"]) -> true`
- `is_standalone_skill_request(["gql", "send-manager-message", "--skill"]) -> true`
- `is_standalone_skill_request(["config", "set", "--skill"]) -> true`
- `is_standalone_skill_request(["graphql", "send-manager-message", "--workflow", "w", "--execution", "e", "--message", "--skill"]) -> false`
- `is_standalone_skill_request(["gql", "send-manager-message", "--workflow", "w", "--execution", "e", "--message", "--skill"]) -> false`
- `is_standalone_skill_request(["config", "set", "paths.database", "--skill"]) -> false`
- `is_standalone_skill_request(["workflow", "definition", "typo", "--skill"]) -> false`
- `is_standalone_skill_request(["workflow", "definition history", "--skill"]) -> false`
- `is_standalone_skill_request(["board", "unknown", "--skill"]) -> false`
- `is_standalone_skill_request(["workflow", "show", "--skill", "extra"]) -> false`
- `is_standalone_skill_request(["plugin", "exec", "reader", "--", "--skill"]) -> false`
- `skills::ALL.len() == 43` and exhaustive `TopLevel::ALL` coverage.

## 6. Verification Commands & Expected Evidence

```sh
mkdir -p "$HOME/.noko-tmp"
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" \
  CARGO_TARGET_DIR="$PWD/target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch" \
  CARGO_BUILD_BUILD_DIR="$PWD/target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch/build" \
  NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 \
  mise exec -- cargo nextest run -p noko --lib -E 'test(skills::) | test(cli::)'
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" \
  CARGO_TARGET_DIR="$PWD/target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch" \
  CARGO_BUILD_BUILD_DIR="$PWD/target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch/build" \
  mise exec -- cargo clippy -p noko --lib --bins -- -D warnings
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" \
  CARGO_TARGET_DIR="$PWD/target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch" \
  CARGO_BUILD_BUILD_DIR="$PWD/target/cli-skills-build/cli-skills-05-embed-and-cli-dispatch/build" \
  NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 \
  mise exec -- cargo nextest run --locked --offline -p noko-archtest
```

Expected: all 4 commands exit `0`, zero clippy warnings, zero archtest violations, all `skills::` and `cli::` unit tests pass.

## 7. Completion Criteria

- [x] `src/skills.rs` embeds all 43 `SKILL.md` files via `include_str!` with exhaustive `for_command(TopLevel)`.
- [x] `src/lib.rs` exports `pub mod skills;`.
- [x] `src/cli/mod.rs` handles root `--skill` and exact token-slice `is_standalone_skill_request` before `parse`/`env::capture`/`runtime_config`, using `print!`.
- [x] `src/cli/help.rs` documents `--skill` cleanly without prohibited terms.
- [x] Scoped unit tests, `cargo fmt --check`, `clippy -D warnings`, and `noko-archtest` all pass.

## 8. Progress Log

- Plan created: 2026-12-13 (Status: `Ready`).

- 2026-12-13: Implemented compile-time embeddings, exact pre-dispatch routing, unit coverage, and global help. Scoped unit tests passed (7/7), formatting and Clippy passed, and architecture tests passed (45/45). Formal review and downstream integration remain pending.
