# Implementation Plan: CLI-SKILLS-06 Integration and Contract Tests (`tests/cli_skill_option.rs`)

- **Plan ID**: `cli-skills-06-skill-integration-tests`
- **Status**: `Completed`
- **Wave**: `3`
- **Depends On**:
  - `cli-skills-05-embed-and-cli-dispatch`
- **Design References**:
  - `design-docs/specs/design-cli-skills.md` (§5, §7.2, §7.3)
- **Write Paths**:
  - `tests/cli_skill_option.rs`
  - `target/cli-skills-build/cli-skills-06-skill-integration-tests`
- **Shared Paths**: `[]`
- **Artifact Roots**:
  - `target/cli-skills-build/cli-skills-06-skill-integration-tests`

## 1. Intent & Repository Context

Author the comprehensive integration and contract test binary `tests/cli_skill_option.rs` proving every acceptance criterion and all five design-review regression guarantees for `skills/noko*/SKILL.md` and `--skill`. Runs in parallel in Wave 3 alongside `cli-skills-07-help-contract-and-docs-sync` using disjoint `writePaths` and a dedicated `CARGO_TARGET_DIR` artifact root.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify `src/`, `crates/`, `skills/`, `docs/`, `testdata/`, `tests/cli_graphql.rs`, `tests/cli_plugin.rs`, `.gitleaks.toml`, or `testdata/audit/signoff.toml`.
- Keep `tests/cli_skill_option.rs` strictly under `1000` lines with `#![forbid(unsafe_code)]`.
- All temporary homes, configs, DBs, and linked plugin fixtures MUST live in `tempfile::tempdir()` / `IsolatedNokoEnv::new()` (under `TMPDIR`), never creating files inside the repository tree.

## 3. Target Files, Exact Symbols & Test Matrix

Patterns to imitate: `tests/cli_help.rs` (binary invocation with `env!("CARGO_BIN_EXE_noko")`), `tests/cli_graphql.rs:graphql_send_manager_message_wakes_launched_session`, `tests/cli_plugin.rs:linked_plugin` and `tests/cli_plugin.rs:plugin_exec_child_exit_passthrough`, `tests/common/config_db.rs:IsolatedNokoEnv`.

File: `tests/cli_skill_option.rs` (`#![forbid(unsafe_code)]`, `mod common; use common::config_db::IsolatedNokoEnv;`).

Required test cases (`input or situation -> expected outcome`):

1. **`root_and_all_top_level_commands_emit_exact_embedded_skill_and_valid_frontmatter`**:
   - `noko --skill` -> exit `0`, empty stderr, stdout bytes equal `skills/noko/SKILL.md` verbatim, valid `---` YAML frontmatter with `name: noko` and non-empty `description`.
   - For all 42 `top` in `TopLevel::ALL`: `noko <top> --skill` -> exit `0`, empty stderr, stdout bytes equal `skills/noko-<top>/SKILL.md` verbatim, valid YAML frontmatter with `name: noko-<top>` and non-empty `description`.
   - Assert `noko gql --skill` stdout contains all 5 shared manager route names (`manager-session`, `send-manager-message`, `replay-communication`, `retry-communication-delivery`, `retry-communication`).
2. **`nested_subcommands_emit_original_command_family_skill`**:
   - Representative 2-, 3-, and 4-level subcommands (`workflow show`, `workflow definition history`, `workflow package install`, `workflow package registry remove`, `package registry add`, `package registry remove`, `events schedules list`, `plugin config set-sandbox`, `sandbox container list`, `sandbox run`, `config set`, `routine list`, `board create`, `graphql send-manager-message`, `gql send-manager-message`, `gql manager-session`, `hook gemini`, `model show`, `provider save`) + trailing `--skill` -> exit `0`, empty stderr, exact byte match against original `top`'s `skills/noko-<top>/SKILL.md` (specifically verifying `package registry remove --skill` -> `skills/noko-package/SKILL.md` and `workflow package registry remove --skill` -> `skills/noko-workflow/SKILL.md`).
3. **`skill_has_zero_side_effects_in_empty_and_malformed_environments`**:
   - Empty isolated `HOME` and empty `XDG_CONFIG_HOME` (and also `XDG_CONFIG_HOME="relative/bad"` with `HOME` unset): invoke `noko --skill`, `workflow --skill`, `workflow show --skill`, `sandbox run --skill`, `package registry remove --skill`, `workflow package registry remove --skill`, `graphql send-manager-message --skill`, `gql send-manager-message --skill`, `run --skill`, `config --skill` -> exit `0`, exact embedded `SKILL.md` stdout, empty stderr, and isolated temp directory remains completely empty (zero files/subdirs/DBs created).
   - Malformed TOML and mode-`0644` `XDG_CONFIG_HOME/noko/config.toml`: same invocations (explicitly including `sandbox run --skill`, `package registry remove --skill`, `workflow package registry remove --skill`, `graphql send-manager-message --skill`, `gql send-manager-message --skill`) -> exit `0`, exact `SKILL.md`, empty stderr, and `config.toml` bytes remain unchanged.
4. **`graphql_and_gql_literal_message_skill_delivers_normally`**:
   - Replicate the live manager-session fixture from `tests/cli_graphql.rs::graphql_send_manager_message_wakes_launched_session` for BOTH `alias in ["graphql", "gql"]`: run `noko <alias> send-manager-message --workflow fixture --execution <id> --message --skill`.
   - Assert exit `0`, stdout parses as JSON (NOT `SKILL.md` Markdown), and delivery succeeds with literal message `"--skill"` (verify persisted communication / JSON response reflects delivery rather than Markdown).
   - Contrast with standalone `noko <alias> send-manager-message --skill` under malformed `config.toml` -> exit `0`, exact `skills/noko-<alias>/SKILL.md` bytes, empty stderr.
5. **`plugin_exec_forwards_literal_skill_operand_after_separator`** (`#[cfg(target_os = "macos")]` matching `tests/cli_plugin.rs::plugin_exec_child_exit_passthrough`):
   - Link an offline local plugin fixture (`bin/run` script: `#!/bin/sh\n[ "$#" -eq 1 ] && [ "$1" = "--skill" ] || exit 42\nexit 37\n`).
   - Run `noko plugin exec reader -- --skill` -> assert exit code `Some(37)` (not `0`, not `42`) and stdout does NOT equal `skills/noko-plugin/SKILL.md`.
6. **`wildcard_quoted_token_precedence_and_retired_command_rejections`**:
   - `noko workflow definition typo --skill` -> exit `2`, empty stdout.
   - `noko workflow "definition history" --skill` (single argv token `"definition history"`) -> exit `2`, empty stdout.
   - `noko --skill extra`, `noko board unknown --skill`, `noko workflow show --skill extra`, `noko unknown-cmd --skill`, `noko -- --skill`, `noko __noko-node-worker --skill`, `noko intent --skill` -> exit `2`, empty stdout (except `intent` JSON compat which is NOT skill markdown).
   - Every `SUPERSEDED` shape + `--skill`, plus `noko run --remote --skill` and `noko send --bot x --skill` -> exit `2`, empty stdout.
   - `noko --skill --help`, `noko --help --skill`, `noko workflow --help --skill`, `noko workflow --skill --help`, `noko workflow show --help --skill` -> exit `0`, stdout contains usage help (NOT `SKILL.md` frontmatter).
7. **`disk_to_cli_bijection_and_skill_hygiene`**:
   - Walk `skills/` on disk: assert directory set equals `{"noko"} ∪ {"noko-" + top.name() | top in TopLevel::ALL}` (exact count 43, zero orphans, zero missing, zero stray files in `skills/`).
   - Assert `noko::skills::ALL` matches all 43 on-disk files byte-for-byte.
   - Assert every `SKILL.md` has LF endings, single trailing `\n`, zero emojis (`c as u32 < 0x1F300`), and zero prohibited terms (`gateway`, `riela`, `addon`, `kaiba`, `monja`, case-insensitive).

## 4. Key Pitfalls & What Not To Do

- Do NOT weaken the plugin forwarding test to an unknown plugin command — it MUST execute a linked local fixture script checking `[ "$#" -eq 1 ] && [ "$1" = "--skill" ]` so argument loss fails with exit `42`!
- Do NOT write any files under `target/` or the repository root inside test functions; always use `tempfile::tempdir()` or `IsolatedNokoEnv::new()`.
- In the `HOME` unset / malformed `XDG_CONFIG_HOME` test, explicitly use `.env_remove("HOME")` and `.env("XDG_CONFIG_HOME", "relative/bad")` on `Command` so ambient host `HOME` cannot leak into the test!

## 5. Verification Commands & Expected Evidence

```sh
mkdir -p "$HOME/.noko-tmp"
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" \
  CARGO_TARGET_DIR="$PWD/target/cli-skills-build/cli-skills-06-skill-integration-tests" \
  CARGO_BUILD_BUILD_DIR="$PWD/target/cli-skills-build/cli-skills-06-skill-integration-tests/build" \
  NEXTEST_STATUS_LEVEL=fail NEXTEST_FAILURE_OUTPUT=immediate-final NEXTEST_HIDE_PROGRESS_BAR=1 \
  mise exec -- cargo nextest run -p noko -E 'binary(=cli_skill_option) | test(=graphql_send_manager_message_wakes_launched_session) | test(=graphql_manager_commands_validate_arguments)'
CARGO_TERM_QUIET=true mise exec -- cargo fmt -p noko -- --check
CARGO_TERM_QUIET=true NOKO_SCCACHE=0 TMPDIR="$HOME/.noko-tmp" \
  CARGO_TARGET_DIR="$PWD/target/cli-skills-build/cli-skills-06-skill-integration-tests" \
  CARGO_BUILD_BUILD_DIR="$PWD/target/cli-skills-build/cli-skills-06-skill-integration-tests/build" \
  mise exec -- cargo clippy -p noko --test cli_skill_option -- -D warnings
```

Expected: all 3 commands exit `0`, every test in `cli_skill_option` plus the GraphQL manager regressions passes, zero clippy warnings.

## 6. Completion Criteria

- [x] `tests/cli_skill_option.rs` implements all 7 test groups covering exact match, YAML frontmatter, `gql` 5 manager routes, nested routes (including `sandbox run` and both registry-remove spellings), zero side effects, literal `--message '--skill'` on both aliases, observable linked-plugin forwarding after `--`, wildcard/quoted-token rejection, precedence/retired rejection, and 43-file bijection + hygiene.
- [x] File is `< 1000` lines with `#![forbid(unsafe_code)]`.
- [x] All verification commands exit `0`.

## 7. Progress Log

- Plan created: 2026-12-13 (Status: `Ready`).

- 2026-12-13: Implemented the seven integration test groups in `tests/cli_skill_option.rs` (367 lines, unsafe forbidden). Formal reviews and finalization remain downstream.
- Verification: scoped nextest passed 9/9; `cargo fmt -p noko -- --check` and scoped clippy passed. Evidence: `tmp/noko-cli-skills/cli-skills-06-skill-integration-tests/` (nextest-agent-1.log, fmt-agent-1.log, clippy-agent-1.log). Formal review remains downstream.
