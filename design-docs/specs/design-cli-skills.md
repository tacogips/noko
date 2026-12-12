# Noko CLI Agent Skills and `--skill` Option Design

This specification defines the Agent Skill markdown suite (`skills/noko*/SKILL.md`), compile-time embedding module (`src/skills.rs`), and `--skill` CLI dispatch contract for `noko` under the post-`D39` architecture.

---

## 1. Overview and Scope

Agents and operators need deterministic, offline, self-contained documentation for `noko` itself and every public top-level command family without triggering runtime initialization, configuration admission, database creation, or network access.

This design covers:

1. **Authoritative Agent Skill Files (43 total)**: `skills/noko/SKILL.md` plus `skills/noko-<command>/SKILL.md` for every command in `TopLevel::ALL` (`src/cli/toplevel.rs`, 42 commands).
2. **Compile-Time Embedding (`src/skills.rs`)**: Zero-I/O inclusion of all 43 `SKILL.md` files via `include_str!` with compile-time exhaustiveness over `TopLevel`.
3. **Pre-Dispatch `--skill` CLI Option (`src/cli/mod.rs`)**: Exact argument precedence, `--` operand terminator handling, retired-command rejection, and guaranteed zero side effects.
4. **Help, Surface, and Contract Hygiene (`src/cli/help.rs`, `testdata/contracts/`, `docs/commands/noko.md`, `tests/cli_skill_option.rs`)**: Global help documentation, `noko-surface` boundary, and automated bijection/isolation verification.

---

## 2. Authoritative Command Inventory and File Bijection

### 2.1 `TopLevel::ALL` as Single Source of Truth

`TopLevel::ALL` in `src/cli/toplevel.rs` (42 commands, mirrored in `design-docs/specs/command.md` §1.1 and enforced by `tests/cli_inventory.rs`) is the sole authoritative set of public post-`D39` top-level commands:

| Family | Commands (`TopLevel::ALL`) | Count |
|--------|----------------------------|------:|
| Workflow | `run`, `workflow`, `package`, `node`, `rrun`, `session`, `loop`, `task`, `specialist`, `call-step`, `workflow-call` | 11 |
| Services | `plugin`, `serve`, `tui`, `graphql`, `gql`, `events`, `routine`, `hook`, `instance`, `environment` | 10 |
| Catalog | `model`, `provider` | 2 |
| Maintenance & Config | `config`, `memory`, `cache`, `doctor`, `storage`, `gc`, `setup`, `voice` | 8 |
| Security & Metadata | `auth`, `sandbox`, `version` | 3 |
| Extension | `send`, `research`, `topic`, `drone`, `mesh`, `board`, `knowledge`, `search` | 8 |
| **Total** | | **42** |

### 2.2 Resolution of Non-Top-Level Names and Aliases

- **Non-top-level capabilities (`exec`, `chat`, `monitor`)**: These are not top-level commands in `TopLevel::ALL`. They map to existing command families (`noko plugin exec`, `noko session monitor`, and `noko send` / `noko research` / `noko tui`). No standalone `skills/noko-exec/`, `skills/noko-chat/`, or `skills/noko-monitor/` directories are created, because doing so would break the strict 1:1 CLI-to-disk bijection. Instead, `skills/noko/SKILL.md` includes a task-intent routing guide pointing agents to those command families.
- **GraphQL short alias (`gql`)**: `TopLevel::Gql` is a first-class member of `TopLevel::ALL` alongside `TopLevel::Graphql`. Both aliases share the exact same parser (`src/commands/services/graphql.rs`) and support all **13** subcommands:
  - 8 core/session routes: `schema`, `execute`, `document`, `session`, `inspect-session`, `workflow-session`, `session-health`, `session-progress`.
  - 5 manager/communication routes: `manager-session`, `send-manager-message`, `replay-communication`, `retry-communication-delivery`, `retry-communication`.
  `skills/noko-gql/SKILL.md` exists as its own file (`name: noko-gql`) alongside `skills/noko-graphql/SKILL.md` (`name: noko-graphql`). It MUST explicitly identify all 13 routes (including all five manager routes and their shared behavior with `noko graphql`) and may link to `noko graphql --skill` for extended shared option and exit-code details.
- **Strict Bijection Invariant**: The set of `SKILL.md` directories under `skills/` MUST equal `{"noko"} U {"noko-" + cmd.name() | cmd in TopLevel::ALL}` (exactly 43 files: 1 root + 42 top-level commands). Zero orphan skill directories and zero uncovered `TopLevel::ALL` commands are permitted.

---

## 3. Agent Skill File Schema and Content Rules

### 3.1 File Path, Encoding, and YAML Frontmatter

Every skill file lives at `skills/noko/SKILL.md` or `skills/noko-<command>/SKILL.md` and MUST satisfy:

- Valid UTF-8 text with LF (`\n`) line endings and a single trailing `\n`.
- YAML frontmatter starting on line 1 (`---`) and closed by `---`, containing:
  - `name`: exact directory name (`noko` or `noko-<command>`, matching `^[a-z0-9]+(-[a-z0-9]+)*$`).
  - `description`: concise single-line description of command scope and when an agent should select it.

```markdown
---
name: noko-workflow
description: Manage and inspect DB-backed compact-JSON workflows in noko.
---

# noko workflow
...
```

### 3.2 Required Content Structure

- **Root Skill (`skills/noko/SKILL.md`)**:
  1. Post-`D39` overview of `noko` (single-config runtime paths, DB-only compact-JSON workflows, manifest-and-subprocess plugins, single-bot `MainBot` + Drones).
  2. Global flags (`--help`/`-h`, `--version`/`-V`, `--skill`, `--` operand separator) and invocation patterns (`noko --skill`, `noko <command> --skill`, `noko <command> <subcommand> --skill`).
  3. `D39` configuration model: single `~/.config/noko/config.toml` (`$XDG_CONFIG_HOME/noko/config.toml` or `$HOME/.config/noko/config.toml`, mode `0600`) managed via `noko config {path,show,init,validate,set}`; explicit statement that legacy per-command path override flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`) and removed path env vars are unsupported.
  4. `D39` DB-only compact-JSON workflow model: durable workflows live exclusively in SQLite (`paths.database`), validated atomically on write, stored as compact JSON, pretty-printed by `noko workflow show` (or raw compact JSON with `--compact`), with zero loose filesystem workflow discovery.
  5. Complete exit code table (`0`, `1`, `2`, `3`, `4`, `5`, `125`).
  6. Categorized index of all 42 top-level command families with `noko <command> --skill` pointers plus quick intent routing (e.g., plugin CLI execution -> `noko plugin exec`, session monitoring -> `noko session monitor`, interactive messaging/research/TUI -> `noko send`, `noko research`, `noko tui`).
- **Per-Command Skills (`skills/noko-<command>/SKILL.md`)**:
  1. Purpose and post-`D39` operational summary (noting config/DB admission behavior, e.g., `config` and `version` bypass Stage B config admission while operational commands fail closed with exit `2` on invalid `config.toml`).
  2. Accurate post-`D39` usage syntax and subcommand/option tables aligned with live parsers in `src/commands/`, `src/cli/positional_help.rs`, and `noko-surface`.
  3. Concrete post-`D39` examples (using registered workflow IDs and `noko config`, never removed path flags).
  4. Command-relevant exit codes and cross-references to related command skills.

### 3.3 Terminology and Hygiene Invariants

Every `skills/noko*/SKILL.md` file MUST obey:

- **No emojis** anywhere in the file.
- **No prohibited legacy or internal terms**: case-insensitive ban on `gateway`, `riela`, `addon`, `kaiba`, and `monja` (consistent with `D12`, `D20`, `D25`, `tests/cli_help.rs`, `noko-surface/src/parity.rs`, and `noko-archtest`).
- **No retired commands or removed `D39` flags documented as supported**: never present `ask`, `remote`, `bot`, `worker`, `serve pairing`, `--remote`, `--bot`, or removed `D39` path override flags as valid invocations.

---

## 4. Compile-Time Embedding Architecture (`src/skills.rs`)

Add `pub mod skills;` to `src/lib.rs`, implemented in `src/skills.rs` (`#![forbid(unsafe_code)]`, strictly under 1000 lines, zero `std::env` usage, zero runtime filesystem access):

```rust
pub struct SkillEntry {
    pub name: &'static str,
    pub command: Option<TopLevel>,
    pub rel_path: &'static str,
    pub content: &'static str,
}

pub const ROOT_SKILL: &str = include_str!("../skills/noko/SKILL.md");
pub const ALL: &[SkillEntry] = &[ /* root + 42 TopLevel entries */ ];

pub const fn root() -> &'static str { ROOT_SKILL }
pub const fn for_command(top: TopLevel) -> &'static str { /* exhaustive match */ }
```

Key boundaries:

- **Compile-time exhaustiveness**: `for_command(top: TopLevel)` uses an exhaustive `match` with no wildcard arm so adding or renaming a `TopLevel` variant fails compilation until its `SKILL.md` is embedded.
- **Zero runtime I/O**: `include_str!` embeds exact UTF-8 contents into the binary at build time. Runtime execution never reads `skills/` from disk, works from any working directory, and remains valid when `noko` is installed outside the source tree.
- **Exact byte fidelity**: CLI output uses `print!("{}", content)` (not `println!`) so stdout matches the on-disk `SKILL.md` byte-for-byte without injecting a double trailing newline.

---

## 5. `--skill` CLI Dispatch, Precedence, and Zero-Side-Effect Boundary

### 5.1 Pre-Dispatch Control Flow and Argument-Aware Recognition (`src/cli/mod.rs`)

All `--skill` handling executes inside `src/cli/mod.rs::main_entry` **before** `crate::commands::parse(...)`, **before** `crate::composition::env::capture()`, and **before** `composition.runtime_config()`, using pure syntactic token checks plus static command-path metadata (never invoking an operational parser to decide):

```text
argv[1..]
  ├─ empty                          -> root help (exit 0)
  ├─ __noko-*                       -> hidden worker if len == 1, else exit 2
  ├─ -h | --help | help             -> root help (exit 0)
  ├─ -V | --version                 -> version if len == 1, else exit 2
  ├─ --skill                        -> if len == 1: print!(skills::root()), exit 0
  │                                    else if help_follows_flags: root help (exit 0)
  │                                    else: stderr usage error (exit 2)
  ├─ "intent"                       -> intent_compat::reject (exit 2; help -> exit 0)
  ├─ superseded::diagnostic(args)   -> retired command/flag diagnostic (exit 2)
  ├─ TopLevel::from_word(word)
  │    ├─ None                      -> if help_after_flags && word.starts_with('-'): root help (0)
  │    │                               else: stderr "unknown command" (exit 2; no echo)
  │    └─ Some(top)
  │         ├─ help before "--"     -> existing help path (exit 0; unknown subcmd --help -> parse -> exit 2)
  │         ├─ is_standalone_skill_request(args)
  │         │                       -> print!(skills::for_command(top)), exit 0
  │         └─ otherwise            -> commands::parse -> composition::env::capture -> runtime_config -> execute
```

**Argument-aware exact token-slice recognition rule (`is_standalone_skill_request(args)`):**

To distinguish a genuine `--skill` request from tokens consumed as option values or positional operands by existing command grammars (for example, `noko graphql send-manager-message --workflow fixture --execution <id> --message '--skill'`, `noko gql send-manager-message ... --message '--skill'`, `noko routine complete <id> --note '--skill'`, `noko search query --topic '--skill'`, `noko config set <key> '--skill'`, or child arguments after `--`) AND to avoid false matches from wildcard help fallbacks or whitespace-flattened multiword tokens (for example, `noko workflow definition typo --skill` or `noko workflow 'definition history' --skill`), `is_standalone_skill_request(args)` returns `true` **if and only if** all of the following hold:

1. `args.len() >= 2` and `args.last().map(String::as_str) == Some("--skill")`.
2. Let `prefix = &args[..args.len() - 1]`. Every token in `prefix` is non-empty, does **not** start with `'-'`, and contains **no** ASCII whitespace (rejects preceding option flags, `--option '--skill'` value pairs, the `--` operand separator, trailing tokens after `--skill`, and quoted multiword single tokens such as `"definition history"`).
3. Either:
   - `prefix.len() == 1` (`noko <top> --skill`), **or**
   - `prefix.len() >= 2` (`noko <top> <subcommand...> --skill`) and `prefix` matches a **known command token slice** via exact element-wise slice comparison (NEVER flattening `prefix` with `.join(" ")` and NEVER consulting wildcard formatting fallbacks such as `positional_help::operands`). Specifically, test `prefix` (plus exact token-level alias normalizations `["gql", rest @ ..]` -> `["graphql", rest @ ..]` and `["workflow", "package", rest @ ..]` with non-empty `rest` -> `["package", rest @ ..]`) against:
     - **Implemented CLI catalog token slices (`inventory::cli_inventory()`)**: for each implemented `Binding::Cli { path, .. }`, split `path` on ASCII whitespace, drop the leading `"noko"`, take leading command tokens before any token starting with `'-'` (e.g. `"noko workflow versions --before-snapshot"` -> `["workflow", "versions"]`), and check whether the candidate slice equals that exact token slice or any non-empty strict prefix slice of it (exact element-wise comparison, covering full leaf routes and intermediate groups such as `["events", "schedules"]`, `["loop", "baseline"]`, `["package", "registry"]`, `["plugin", "config"]`, `["sandbox", "container"]`, `["workflow", "definition"]`, `["workflow", "manifest"]`, `["workflow", "version"]`, `["mesh", "peer"]`, `["mesh", "delegate-policy"]`), **or**
     - **Explicit exact non-catalogued parser-supported routes (`NON_CATALOGUED_SKILL_PATHS: &[&[&str]]`)**: exact element-wise match against `&[&["sandbox", "run"], &["package", "registry", "remove"], &["hook", "gemini"], &["model", "show"], &["provider", "save"]]`, covering `noko sandbox run` (dispatched at `src/commands/sandbox.rs:33-34` while `sandbox.run` stays `Availability::Blocked` in `noko-surface`), `noko package registry remove` (explicitly supported outside the catalog at `src/commands/work/package.rs:51-79` and reachable via both `package` and `workflow package` normalization), and the remaining uncatalogued live parser leaves without relying on wildcard help strings.
   - **Original command family output selection**: Alias normalization (`gql` -> `graphql`, `workflow package` -> `package`) is used solely for route membership checking; emitted Markdown is ALWAYS selected by the **original** `top = TopLevel::from_word(args[0])` (`skills::for_command(top)`), so `noko package registry remove --skill` emits `skills/noko-package/SKILL.md` and `noko workflow package registry remove --skill` emits `skills/noko-workflow/SKILL.md`.

Because `prefix` is compared strictly as a slice of single-word non-flag tokens against exact route token slices (excluding `positional_help::operands` wildcards), no operational flag, option value (`--message '--skill'`), extra positional operand (`config set <key> '--skill'`), wildcard typo (`workflow definition typo --skill`), or quoted multiword token (`workflow 'definition history' --skill`) can ever falsely trigger skill output, while every parser-supported nested route (including `sandbox run` and all 13 `gql` routes) succeeds offline without invoking any operational parser.

### 5.2 Precedence and Edge-Case Rules

| Invocation | Result | Exit Code | Rationale |
|------------|--------|----------:|-----------|
| `noko --skill` | Prints `skills/noko/SKILL.md` to stdout; empty stderr | `0` | Root skill |
| `noko --skill extra` / `noko --skill workflow` | Usage error on stderr; empty stdout | `2` | Mirrors `--version` / `-V` strict arity; avoids silently printing root skill for typos |
| `noko --skill --help` / `noko --help --skill` | Root help on stdout | `0` | `--help`/`-h` uniformly takes precedence over `--skill` |
| `noko <top> --skill` | Prints `skills/noko-<top>/SKILL.md` to stdout; empty stderr | `0` | Top-level command skill (all 42 `TopLevel::ALL` commands) |
| `noko <top> <subcommand...> --skill` | Prints `skills/noko-<top>/SKILL.md` to stdout; empty stderr | `0` | Standalone nested subcommand skill request for any exact known command token slice (e.g. `noko workflow show --skill`, `noko workflow definition history --skill`, `noko config set --skill`, `noko routine list --skill`, `noko board create --skill`, `noko hook gemini --skill`) |
| `noko sandbox run --skill` | Prints `skills/noko-sandbox/SKILL.md` to stdout; empty stderr | `0` | Parser-supported route explicitly listed in `NON_CATALOGUED_SKILL_PATHS` (works offline even under malformed `config.toml`) |
| `noko package registry remove --skill` | Prints `skills/noko-package/SKILL.md` to stdout; empty stderr | `0` | Parser-supported route explicitly listed in `NON_CATALOGUED_SKILL_PATHS`; emits `package` skill offline even under malformed `config.toml` |
| `noko workflow package registry remove --skill` | Prints `skills/noko-workflow/SKILL.md` to stdout; empty stderr | `0` | `["workflow", "package", rest..]` normalizes to `["package", "registry", "remove"]` in `NON_CATALOGUED_SKILL_PATHS` and emits the original `workflow` command family skill offline even under malformed `config.toml` |
| `noko graphql send-manager-message --skill` | Prints `skills/noko-graphql/SKILL.md` to stdout; empty stderr | `0` | Standalone nested skill request on `graphql` alias (works offline even under malformed `config.toml`) |
| `noko gql send-manager-message --skill` | Prints `skills/noko-gql/SKILL.md` to stdout; empty stderr | `0` | Standalone nested skill request on `gql` alias (`["gql", rest..]` normalizes to `["graphql", rest..]`; works offline even under malformed `config.toml`) |
| `noko graphql send-manager-message --workflow fixture --execution <id> --message '--skill'` | Normal manager-message delivery with literal message `"--skill"` | `0` (on live session) | Flags precede `--skill`; `is_standalone_skill_request` returns `false`, preserving literal `--message` delivery |
| `noko gql send-manager-message --workflow fixture --execution <id> --message '--skill'` | Normal manager-message delivery with literal message `"--skill"` | `0` (on live session) | Same argument-aware exclusion on the `gql` alias; never hijacks message delivery |
| `noko config set <key> '--skill'` | Normal `config set` parsing/validation with `<value> = "--skill"` | `2` (or `1` on invalid config) | `["config", "set", "<key>"]` is not a known command token slice; `<value>` operand is not hijacked |
| `noko workflow definition typo --skill` | Falls through to `workflow` parser usage error; empty stdout | `2` | `["workflow", "definition", "typo"]` is not an exact known route; wildcard `positional_help::operands` is never consulted |
| `noko workflow 'definition history' --skill` | Falls through to `workflow` parser usage error; empty stdout | `2` | Quoted multiword argument stays a single token (`["workflow", "definition history"]`), never flattened to `["workflow", "definition", "history"]` |
| `noko board unknown --skill` | Falls through to `board` parser usage error | `2` | Unknown subcommand is not a known command token slice (mirrors `noko board unknown --help` -> exit `2`) |
| `noko <top> --skill extra` / `noko <top> <subcommand> --skill extra` | Falls through to parser usage error | `2` | `--skill` is not the sole trailing option after the command path |
| `noko <top> --help --skill` / `noko <top> --skill --help` / `noko <top> <subcommand> --help --skill` | Prints help on stdout | `0` | `--help`/`-h` before `--` takes precedence over `--skill` |
| `noko board unknown --help --skill` | Falls through to parser usage error | `2` | Preserves existing invalid-subcommand `--help` rejection |
| `noko plugin exec reader -- --skill` / `noko <top> ... -- --skill` | `--skill` forwarded intact as literal child/passthrough operand | child/command-defined | `--` starts with `'-'` and terminates Noko option scanning; `is_standalone_skill_request` returns `false` and argv after `--` is untouched |
| `noko -- --skill` | `unknown command` on stderr | `2` | `--` is not a valid top-level command |
| `noko unknown --skill` | `unknown command` on stderr (token not echoed) | `2` | Preserves `D12` no-echo rule; never falls back to root skill |
| `noko ask --skill` / `noko serve pairing --skill` / `noko run --remote --skill` | Superseded diagnostic on stderr | `2` | `superseded::diagnostic` runs before `TopLevel` skill dispatch (`D12`/`D25`) |
| `noko __noko-node-worker --skill` / `noko intent --skill` | Rejected as usage error | `2` | Hidden workers and `intent` compat reject extra/unsupported flags before `TopLevel` |

### 5.3 Zero-Side-Effect Guarantee

Because `--skill` returns before `composition::env::capture()` and `composition.runtime_config()`:

- Performs **zero** filesystem reads, creates, or writes.
- Performs **zero** SQLite database opens, WAL creation, lock creation, or migrations.
- Performs **zero** network calls.
- Succeeds with exit `0` even when `HOME` is unset or points to an empty isolated directory, `XDG_CONFIG_HOME` is unset/empty/relative/invalid, or `$XDG_CONFIG_HOME/noko/config.toml` is missing, malformed TOML, or has insecure permissions (`0644`).

---

## 6. CLI Help, `noko-surface`, and Contract Snapshots

### 6.1 Global Help (`src/cli/help.rs`)

Update `src/cli/help.rs::print()` to document the global pre-dispatch flags cleanly without introducing prohibited terms or tokens colliding with `TopLevel::from_word` or `children()` in `tests/contract_surface/cli.rs`:

```text
Usage: noko <command> [arguments]

Options:
  -h, --help     Show help
  -V, --version  Show version
  --skill        Show embedded Agent Skill (SKILL.md) for noko or <command>

Commands:
  run
  ...
```

### 6.2 `noko-surface` Boundary

`--skill` is **not** added to per-operation `Binding::Cli { options }` arrays in `crates/core/noko-surface/src/catalog_rows.rs`.

Rationale:

- `noko-surface` `Binding::Cli { options }` stores operation-specific flags only and intentionally omits global pre-dispatch flags (`--help`, `-h`, `--version`, `-V`).
- Command parsers (`src/commands/maintenance.rs`, `src/commands/session.rs`, `src/commands/services/graphql.rs`, `src/commands/workflow/definition.rs`) and `noko_surface::cli_option_arity()` consume catalog option lists directly (defaulting non-allowlisted flags to `CliOptionArity::Value`), and `crates/core/noko-surface/tests/parity.rs` asserts exact per-operation option lists.
- Keeping `--skill` as a global pre-dispatch CLI flag avoids catalog bloat, preserves `cli_option_arity` and `noko-surface` parity tests unchanged, and matches `--help` and `--version`.

### 6.3 Help Contract and Command Reference Synchronization

`tests/contract_surface/cli.rs::cli_help_tree_contract` hashes live `--help` stdout against `testdata/contracts/cli-help-tree.txt`, and `tests/cli_docs_drift.rs::command_reference_matches_live_help` compares live `--help` against `docs/commands/noko.md`.

Note that `testdata/contracts/cli-help-tree.txt` and `docs/commands/noko.md` on the branch currently predate `D39` (commit `8630375`, before `TopLevel::Config` and D39 help updates). When `src/cli/help.rs` is updated to document `--skill`, both `testdata/contracts/cli-help-tree.txt` and `docs/commands/noko.md` (and `testdata/contracts/gaps.toml` only if required by live tree drift, never touching `.gitleaks.toml` or `testdata/audit/signoff.toml`) MUST be synchronized with live `--help` output so `tests/cli_help.rs`, `tests/cli_inventory.rs`, `tests/contract_surface.rs`, and `tests/cli_docs_drift.rs` all pass.

---

## 7. Verification Strategy

### 7.1 Unit Tests (`src/cli/mod.rs`, `src/skills.rs`)

- Verify `is_standalone_skill_request` accepts `["workflow", "--skill"]`, `["workflow", "show", "--skill"]`, `["workflow", "definition", "history", "--skill"]`, `["workflow", "package", "install", "--skill"]`, `["package", "registry", "remove", "--skill"]`, `["workflow", "package", "registry", "remove", "--skill"]`, `["sandbox", "run", "--skill"]`, `["graphql", "send-manager-message", "--skill"]`, `["gql", "send-manager-message", "--skill"]`, and `["config", "set", "--skill"]`, and rejects option-value/operand/wildcard/quoted-token/passthrough shapes (`["graphql", "send-manager-message", "--workflow", "w", "--execution", "e", "--message", "--skill"]`, `["gql", "send-manager-message", "--workflow", "w", "--execution", "e", "--message", "--skill"]`, `["config", "set", "paths.database", "--skill"]`, `["workflow", "definition", "typo", "--skill"]`, `["workflow", "definition history", "--skill"]`, `["board", "unknown", "--skill"]`, `["workflow", "show", "--skill", "extra"]`, `["plugin", "exec", "reader", "--", "--skill"]`).
- Verify `skills::ALL.len() == 1 + TopLevel::ALL.len()` (43) and every `TopLevel::ALL` variant resolves via `skills::for_command(top)` to its matching `skills::ALL` entry.

### 7.2 Integration and Contract Tests (`tests/cli_skill_option.rs`)

1. **Exact Match, Frontmatter, and `gql` Manager Route Coverage**: Run `noko --skill` and `noko <cmd> --skill` for all 42 `TopLevel::ALL` commands; assert exit `0`, empty stderr, byte-for-byte equality with `skills/noko/SKILL.md` or `skills/noko-<cmd>/SKILL.md`, and valid YAML frontmatter with exact `name` and non-empty `description`. Confirm the emitted `noko gql --skill` output explicitly documents all five shared manager routes (`manager-session`, `send-manager-message`, `replay-communication`, `retry-communication-delivery`, `retry-communication`).
2. **Nested Subcommands (Including Non-Catalogued `sandbox run` and `package registry remove`)**: Verify representative 2-level, 3-level, and 4-level subcommands (`workflow show`, `workflow definition history`, `workflow package install`, `workflow package registry remove`, `package registry add`, `package registry remove`, `events schedules list`, `plugin config set-sandbox`, `sandbox container list`, `sandbox run`, `config set`, `routine list`, `board create`, `graphql send-manager-message`, `gql send-manager-message`, `gql manager-session`, `hook gemini`, `model show`, `provider save`) with trailing `--skill` exit `0`, empty stderr, and match their original top-level command's `SKILL.md` verbatim (`package registry remove --skill` -> `skills/noko-package/SKILL.md`; `workflow package registry remove --skill` -> `skills/noko-workflow/SKILL.md`).
3. **Zero Side Effects and Config Independence**:
   - Run `noko --skill`, `noko workflow --skill`, `noko workflow show --skill`, `noko sandbox run --skill`, `noko package registry remove --skill`, `noko workflow package registry remove --skill`, `noko graphql send-manager-message --skill`, `noko gql send-manager-message --skill`, `noko run --skill`, and `noko config --skill` in a fresh empty `HOME` and `XDG_CONFIG_HOME` (and with invalid relative `XDG_CONFIG_HOME`); assert exit `0`, exact embedded `SKILL.md` stdout, empty stderr, and zero created files/directories/DBs inside the isolated temp root.
   - Run with malformed TOML and insecure-mode (`0644`) `config.toml` (including standalone `noko sandbox run --skill`, `noko package registry remove --skill`, `noko workflow package registry remove --skill`, `noko graphql send-manager-message --skill`, and `noko gql send-manager-message --skill`); assert exit `0`, exact embedded `SKILL.md` stdout for the original top-level command, empty stderr, and `config.toml` remains unchanged.
4. **Precedence, Argument-Aware Disambiguation, Wildcard/Quoted-Token Rejection, Observable Forwarding After `--`, and Rejection**:
   - **Literal `--message '--skill'` regression (both `graphql` and `gql`)**: Using the existing manager-session fixture pattern (`tests/cli_graphql.rs::graphql_send_manager_message_wakes_launched_session`), invoke `noko graphql send-manager-message --workflow fixture --execution <id> --message '--skill'` and `noko gql send-manager-message --workflow fixture --execution <id> --message '--skill'`; assert exit `0`, valid JSON manager-delivery response (NOT `SKILL.md` Markdown), and confirmed delivery of the literal `"--skill"` message. Contrast with separate exact-output assertions for standalone `noko graphql send-manager-message --skill` and `noko gql send-manager-message --skill` under malformed `config.toml` (exit `0`, exact `SKILL.md`, zero config failure).
   - **Observable literal `--skill` forwarding after `--` (local linked plugin fixture)**: Following the local linked plugin fixture and distinctive-exit pattern in `tests/cli_plugin.rs::plugin_exec_child_exit_passthrough`, link an offline fixture whose `bin/run` verifies it received **exactly one** operand equal to literal `"--skill"` (`[ "$#" -eq 1 ] && [ "$1" = "--skill" ]`) and exits with distinctive code `37` (otherwise exiting `42`). Run `noko plugin exec reader -- --skill` and assert exit code `37` and stdout does NOT equal `skills/noko-plugin/SKILL.md` (distinguishing intact forwarding from both interception (`0` + Markdown) and argument loss (`42`)).
   - **Wildcard and quoted-token false-match rejection**: Assert `noko workflow definition typo --skill` and `noko workflow 'definition history' --skill` (passed as the single argv element `"definition history"`) both exit `2` with empty stdout (no skill Markdown emitted), proving `positional_help::operands` wildcards are never used for route membership and multiword tokens are never flattened across token boundaries.
   - **Precedence & rejection**: `noko --skill extra`, `noko board unknown --skill`, `noko workflow show --skill extra`, `noko unknown --skill`, `noko -- --skill`, `noko __noko-node-worker --skill`, `noko intent --skill`, and all `SUPERSEDED` command shapes + `--remote`/`--bot` with `--skill` exit `2`. `noko --skill --help`, `noko workflow --help --skill`, `noko workflow --skill --help`, and `noko workflow show --help --skill` exit `0` with help text.
5. **Disk-to-CLI Bijection and Hygiene**:
   - Walk `skills/` on disk and assert exact set equality with `{"noko"} U {"noko-" + top.name() | top in TopLevel::ALL}` (43 files, zero orphans, zero missing).
   - Assert every `SKILL.md` has zero prohibited terms (`gateway`, `riela`, `addon`, `kaiba`, `monja`), zero emojis, and a single trailing `\n`.

### 7.3 Required Verification Gates

Run with `CARGO_TERM_QUIET=true`, `NOKO_SCCACHE=0`, `TMPDIR=$HOME/.noko-tmp`:

- Scoped nextest for `-p noko` (including `cli_skill_option`, `cli_help`, `cli_inventory`, `cli_superseded`, `cli_routine`, `cli_docs_drift`, `contract_surface`, plus unit tests in `src/cli/mod.rs` and `src/skills.rs`) and any touched crates.
- `cargo fmt --check`
- `cargo clippy -p noko --all-targets -- -D warnings` (and any touched crates)
- `noko-archtest` (verifying `< 1000`-line limit, `#![forbid(unsafe_code)]`, env isolation, cutover wording, and `D39` removed flag/env rules).

---

## 8. References

- [command.md](command.md) — `noko` CLI command dispatch, global conventions, and exit codes
- [design-config-db-workflows.md](design-config-db-workflows.md) — `D39` config-only paths and DB-only compact-JSON workflow registry
- [decisions.md](decisions.md) — Binding owner rulings (`D12`, `D20`, `D25`, `D38`, `D39`)
