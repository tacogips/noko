# Implementation Plan: CLI-SKILLS-01 Root and Workflow Command Family Agent Skills

- **Plan ID**: `cli-skills-01-root-and-workflow`
- **Status**: `Completed`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-cli-skills.md` (§1, §2, §3)
  - `design-docs/specs/command.md` (§1.1, §2, §3, §4)
  - `design-docs/specs/design-config-db-workflows.md` (§1–§5)
- **Write Paths**:
  - `skills/noko/SKILL.md`
  - `skills/noko-run/SKILL.md`
  - `skills/noko-workflow/SKILL.md`
  - `skills/noko-package/SKILL.md`
  - `skills/noko-node/SKILL.md`
  - `skills/noko-rrun/SKILL.md`
  - `skills/noko-session/SKILL.md`
  - `skills/noko-loop/SKILL.md`
  - `skills/noko-task/SKILL.md`
  - `skills/noko-specialist/SKILL.md`
  - `skills/noko-call-step/SKILL.md`
  - `skills/noko-workflow-call/SKILL.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `[]`

## 1. Intent & Repository Context

Author the root `noko` Agent Skill (`skills/noko/SKILL.md`) and all 11 Workflow-family per-command Agent Skills (`skills/noko-<command>/SKILL.md`) so they accurately reflect the post-`D39` CLI surface (single `~/.config/noko/config.toml` config file, DB-only compact-JSON workflows in SQLite, zero runtime filesystem workflow discovery, and `--skill` pre-dispatch usage). Sibling Wave 1 plans (`cli-skills-02`, `cli-skills-03`, `cli-skills-04`) author the remaining 31 command-family skills in parallel; Wave 2 (`cli-skills-05`) embeds all 43 files via `include_str!` in `src/skills.rs`.

## 2. Non-Goals & Forbidden Changes

- Do NOT create or modify any Rust source files (`src/`, `crates/`, `tests/`), `Cargo.toml`, `Cargo.lock`, `docs/`, `testdata/`, `.gitleaks.toml`, `testdata/audit/signoff.toml`, or `skills/` files owned by sibling Wave 1 plans (`cli-skills-02`, `cli-skills-03`, `cli-skills-04`).
- Do NOT create orphan skill directories such as `skills/noko-exec/`, `skills/noko-chat/`, or `skills/noko-monitor/` (these are not in `TopLevel::ALL`; route them in `skills/noko/SKILL.md`).
- Do NOT use emojis or prohibited terms (`gateway`, `riela`, `addon`, `kaiba`, `monja`, case-insensitive) anywhere in any `SKILL.md`.
- Do NOT document retired `D12`/`D25` commands (`ask`, `remote`, `bot`, `worker`, `serve pairing`) or removed `D39` flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`) as supported usage.

## 3. Target Files, Exact Schema & Authoritative Sources

Format contract (every owned `SKILL.md` must match):

```markdown
---
name: noko-<command>
description: Single-line description of when an agent should use this command family.
---

# noko <command>
...
```

(Root uses `name: noko` and `# noko`.) All files MUST be valid UTF-8, LF (`\n`) line endings only, ending with a single trailing `\n`.

1. `skills/noko/SKILL.md`:
   - Post-`D39` overview: single `~/.config/noko/config.toml` (`$XDG_CONFIG_HOME/noko/config.toml` or `$HOME/.config/noko/config.toml`, mode `0600`) managed via `noko config {path,show,init,validate,set}`; DB-only compact-JSON workflows in SQLite (`paths.database`), pretty-printed by `noko workflow show` (or raw compact JSON with `--compact`), zero loose filesystem discovery; manifest-and-subprocess plugins; single-bot `MainBot` + Drones.
   - Global options: `-h`/`--help`, `-V`/`--version`, `--skill` (`noko --skill`, `noko <command> --skill`, standalone nested `noko <command> <subcommand> --skill`, zero side effects, `--` operand separator).
   - Explicitly note that removed `D39` per-command path override flags (`--session-store`, `--artifact-root`, `--workflow-definition-dir`, `--event-root`, `--runtime-environment-file`, `--from-registry`) are rejected with exit `2` (without framing them as valid options).
   - Full exit code table from `src/cli/exit.rs`: `0` (Success), `1` (Failure), `2` (Usage/Config), `3` (LoopGate), `4` (NoEvidence), `5` (HandoverSuspended), `125` (ContainerGuard).
   - Complete categorized index of all 42 `TopLevel::ALL` commands (`src/cli/toplevel.rs`) with one-line purpose and `noko <command> --skill` pointer, plus quick task-intent routing for non-top-level intents (`plugin exec`, `session monitor`, `send`/`research`/`tui`).
2. 11 Workflow-family skills (derive exact subcommands, operands, options, defaults, and exit codes from the live source files cited below and `crates/core/noko-surface/src/catalog_rows.rs` + `src/cli/positional_help.rs`):
   - `skills/noko-run/SKILL.md`: derive from `src/commands/run.rs` (note DB-registered workflow ID execution, `--var`, `--variables`, `--variables-file`, `--output`, `--endpoint`, stall-recovery flags, exit codes `0`/`1`/`2`/`5`).
   - `skills/noko-workflow/SKILL.md`: derive from `src/commands/workflow.rs` and `src/commands/workflow/*.rs` (`list`, `show` with `--compact`, `register`, `import`, `update`, `delete`, `validate` with `--file`, `export --dir`, `run`, `inspect`, `usage`, `status`, `activate`, `deactivate`, `checkout`, `create`, `consolidate`, `versions`, `version`, `restore`, `self-improve`, `definition`, `manifest`, `package` including `workflow package registry remove`).
   - `skills/noko-package/SKILL.md`: derive from `src/commands/work/package.rs` (`init`, `pack`, `validate`, `install`, `ci`, `list`, `search`, `status`, `update`, `remove`, `checkout`, `run`, `temp-run`, `publish`, `sync`, `registry {add,list,remove,index}`, noting DB sync and ephemeral SQLite tables for direct `run`/`temp-run`).
   - `skills/noko-node/SKILL.md`: derive from `src/commands/node.rs`.
   - `skills/noko-rrun/SKILL.md`: derive from `src/commands/rrun.rs` (single-node execution without mentioning prohibited terms).
   - `skills/noko-session/SKILL.md`: derive from `src/commands/session.rs` and `src/commands/session/*.rs` (include `monitor`, `list`, `latest`, `show`, `logs`, `progress`, `resume`, `rerun`, `continue`, `cancel`, `prune`, `reconcile`, etc., exit codes including `5`).
   - `skills/noko-loop/SKILL.md`: derive from `src/commands/session.rs` (`loop` dispatch) and `crates/core/noko-surface/src/catalog_rows.rs` (`list`, `start`, `status`, `history`, `gates`, `regress`, `findings`, `promote`, `recover`, `baseline {set,show,clear}`, exit codes `0`/`1`/`2`/`3`/`4`).
   - `skills/noko-task/SKILL.md`: derive from `src/commands/work/task.rs` (Work Runtime tasks, NOT board items; `list`, `show`, `handover`, `takeover`, `reconcile`, `serve`, etc.).
   - `skills/noko-specialist/SKILL.md`: derive from `src/commands/work/specialist.rs`.
   - `skills/noko-call-step/SKILL.md`: derive from `src/commands/call_step.rs` and `src/commands/exec/mod.rs`.
   - `skills/noko-workflow-call/SKILL.md`: derive from `src/commands/workflow_call.rs` and `src/commands/exec/mod.rs`.

## 4. Key Pitfalls & What Not To Do

- Do NOT copy pre-`D39` help lines from `docs/commands/noko.md` verbatim — `docs/commands/noko.md` predates `D39` and still mentions removed flags like `--session-store` and `--artifact-root`. Always verify against live `src/commands/` parsers and `crates/core/noko-surface/src/catalog_rows.rs`.
- In `skills/noko-workflow/SKILL.md`, do NOT document removed `workflow register --mutable`; document DB-backed `workflow register`, `import`, `show` (pretty default, `--compact` raw), `validate --file`, `export --dir`, and `delete`.
- Ensure every file ends with a single LF (`\n`), has zero CRLF, zero emojis, zero prohibited words (`gateway`, `riela`, `addon`, `kaiba`, `monja`), and valid frontmatter `name` matching its directory basename.

## 5. Verification Commands & Expected Evidence

Run a single read-only Python validation over all 12 owned files (no Cargo needed in Wave 1):

```sh
python3 -B -c '
import pathlib, re, sys
expected = [
  "noko", "noko-run", "noko-workflow", "noko-package", "noko-node", "noko-rrun",
  "noko-session", "noko-loop", "noko-task", "noko-specialist", "noko-call-step", "noko-workflow-call",
]
banned = ["gateway", "riela", "addon", "kaiba", "monja"]
for name in expected:
    p = pathlib.Path("skills") / name / "SKILL.md"
    raw = p.read_bytes()
    assert b"\r" not in raw, f"CRLF in {p}"
    text = raw.decode("utf-8")
    assert text.endswith("\n") and not text.endswith("\n\n"), f"trailing newline in {p}"
    m = re.match(r"^---\nname: ([a-z0-9-]+)\ndescription: (.+)\n---\n\n# ", text)
    assert m and m.group(1) == name and m.group(2).strip(), f"frontmatter mismatch in {p}"
    low = text.lower()
    for b in banned:
        assert b not in low, f"banned word {b} in {p}"
    assert all(ord(c) < 0x1F300 for c in text), f"emoji in {p}"
print("OK", len(expected))
'
```

Expected: exits `0`, prints `OK 12`. Also verify `git -c core.fsmonitor=false diff --check` exits `0`.

## 6. Completion Criteria

- [x] All 12 owned `SKILL.md` files created under `skills/` with valid YAML frontmatter (`name`, `description`), LF endings, and single trailing `\n`.
- [x] `skills/noko/SKILL.md` documents post-`D39` config/DB architecture, global options (`--skill`), all 7 exit codes, all 42 `TopLevel::ALL` commands, and intent routing for `plugin exec`, `session monitor`, and `send`/`research`/`tui`.
- [x] All 11 Workflow-family skills match live post-`D39` `src/commands/` parsers with zero removed flags, zero prohibited terms, and zero emojis.
- [x] Verification Python check and `git diff --check` exit `0`.

## 7. Progress Log

- Plan created: 2026-12-13 (Status: `Ready`).

- Implementation session 2026-12-13: authored the 12 owned skill files against the live parsers and catalog; corrected catalog entries contradicted by parser validation. Verification and formal review are recorded separately; embedding and dispatch remain downstream.

- Review revision 2026-12-13: corrected session and loop action-specific documentation for findings CS01-TI-01 and CS01-TI-02; independent re-review remains pending.
