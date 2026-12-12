# Implementation Plan: CLI-SKILLS-04 Extension Command Family Agent Skills

- **Plan ID**: `cli-skills-04-extensions`
- **Status**: `Completed`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-cli-skills.md` (§2, §3)
  - `design-docs/specs/command.md` (§1.1, §2, §3, §4.0)
  - `design-docs/specs/decisions.md` (`D12`, `D25`, `D38`, `D39`)
- **Write Paths**:
  - `skills/noko-send/SKILL.md`
  - `skills/noko-research/SKILL.md`
  - `skills/noko-topic/SKILL.md`
  - `skills/noko-drone/SKILL.md`
  - `skills/noko-mesh/SKILL.md`
  - `skills/noko-board/SKILL.md`
  - `skills/noko-knowledge/SKILL.md`
  - `skills/noko-search/SKILL.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `[]`

## 1. Intent & Repository Context

Author all 8 Extension-family per-command Agent Skills (`skills/noko-<command>/SKILL.md`) matching the live post-`D38`/`D39` CLI parsers (`src/commands/`). Sibling Wave 1 plans author the remaining 35 skill files; Wave 2 (`cli-skills-05`) embeds all 43 files via `include_str!`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any Rust source files, tests, `docs/`, `testdata/`, `.gitleaks.toml`, `testdata/audit/signoff.toml`, or `skills/` files owned by sibling plans.
- Do NOT use emojis or prohibited terms (`gateway`, `riela`, `addon`, `kaiba`, `monja`, case-insensitive) anywhere in any `SKILL.md` — specifically use user-facing names (`board`, `knowledge`) rather than internal/legacy names (`monja`, `kaiba`)!
- Do NOT document retired `--bot` or `--remote` flags or retired `ask`/`bot` commands as supported usage.

## 3. Target Files, Exact Schema & Authoritative Sources

Format contract: valid UTF-8, LF only, single trailing `\n`, YAML frontmatter on line 1 (`name: noko-<command>` and single-line `description`), followed by `# noko <command>`, post-`D39` usage, subcommands/options, examples, exit codes, and `--skill` / config-admission notes.

Derive exact subcommands, operands, options, defaults, and exit codes from live parsers + `crates/core/noko-surface/src/catalog_rows.rs` + `src/cli/positional_help.rs`:

1. `skills/noko-send/SKILL.md`: derive from `src/commands/send.rs` (`<instruction>`, `--topic`, `--detach`, `--local | --node`, `--workflow`, `--after` up to 8, `--working-dir`, `--output text|json|jsonl`; single `MainBot` host, no `--bot`).
2. `skills/noko-research/SKILL.md`: derive from `src/commands/research.rs` (`<question>` / `ask`, `show <thread>`, `close <thread>`, `promote <thread> --title <title>`, `--topic`, `--thread`, `--output text|json`).
3. `skills/noko-topic/SKILL.md`: derive from `src/commands/topic.rs` (`list`, `show <slug>`, `create <slug>`, `set-policy <slug>` with `--repo`, `--project`, `--allow-delegate-tag`, `--allow-node`, `--local-only`, `--sync-mode bundle|presynced`, `--preferred-workflow`).
4. `skills/noko-drone/SKILL.md`: derive from `src/commands/drone.rs` (`list`, `status <id> [--follow] [--export-workflow <dir>]`, `answer <id> --request <rid> (--option <id> | --text <text>)`, `cancel <id>`, `approve <proposal-id> [--reject]`).
5. `skills/noko-mesh/SKILL.md`: derive from `src/commands/mesh.rs` (`init`, `peer {add|remove|list}`, `serve`, `nodes`, `telemetry`, `delegate-policy {set|show}`).
6. `skills/noko-board/SKILL.md`: derive from `src/commands/board.rs` and `src/commands/board/parse.rs` (`list`, `show`, `create`, `move`, `locate`, `unlocate`, `status` with `--expected-revision`, `comment`, `promote`, `link`, `view`; describe as board task/folder/project store without using `monja`).
7. `skills/noko-knowledge/SKILL.md`: derive from `src/commands/knowledge.rs` and `src/commands/knowledge/parse.rs` (`add`, `show`, `list`, `search`, `link`, `attach`, `update` with `--expected-revision`; describe as knowledge library/notebook store without using `kaiba`).
8. `skills/noko-search/SKILL.md`: derive from `src/commands/search.rs` (`<query>`, `--scope all|knowledge|tasks`, `--topic`, `--class`, `--limit 1..=50`, `--jev-filter`, `--jev-threshold`, `--jev-mode noul|score`, `--output text|json`, `--` operand separator).

## 4. Key Pitfalls & What Not To Do

- Watch out for `kaiba` and `monja`! Both words appear in older design docs for `knowledge` and `board`, but they are **forbidden** on user-facing surfaces (`noko-surface/src/parity.rs`, `noko-archtest`, and `design-cli-skills.md` §3.3). Never include them in `skills/noko-board/SKILL.md`, `skills/noko-knowledge/SKILL.md`, or `skills/noko-search/SKILL.md`.
- Do NOT document `--bot` on `noko send` (retired and rejected with exit `2`).

## 5. Verification Commands & Expected Evidence

```sh
python3 -B -c '
import pathlib, re
expected = [
  "noko-send", "noko-research", "noko-topic", "noko-drone",
  "noko-mesh", "noko-board", "noko-knowledge", "noko-search",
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

Expected: exits `0`, prints `OK 8`. Also verify `git -c core.fsmonitor=false diff --check` exits `0`.

## 6. Completion Criteria

- [x] All 8 owned `SKILL.md` files created with valid YAML frontmatter, LF endings, single trailing `\n`, zero emojis, and zero prohibited terms (`gateway`, `riela`, `addon`, `kaiba`, `monja`).
- [x] All 8 skills accurately match live post-`D38`/`D39` parsers in `src/commands/`.
- [x] Verification Python check and `git diff --check` exit `0`.

## 7. Progress Log

- Plan created: 2026-12-13 (Status: `Ready`).

- 2026-12-13: Authored eight extension skills against live parsers. Hygiene and diff checks passed; formal review and embedding remain downstream.
