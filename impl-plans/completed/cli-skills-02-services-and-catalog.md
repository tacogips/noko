# Implementation Plan: CLI-SKILLS-02 Services and Catalog Command Family Agent Skills

- **Plan ID**: `cli-skills-02-services-and-catalog`
- **Status**: `Completed`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-cli-skills.md` (§2.2, §3)
  - `design-docs/specs/command.md` (§1.1, §2, §3, §4)
  - `design-docs/specs/design-config-db-workflows.md` (§2, §4)
- **Write Paths**:
  - `skills/noko-plugin/SKILL.md`
  - `skills/noko-serve/SKILL.md`
  - `skills/noko-tui/SKILL.md`
  - `skills/noko-graphql/SKILL.md`
  - `skills/noko-gql/SKILL.md`
  - `skills/noko-events/SKILL.md`
  - `skills/noko-routine/SKILL.md`
  - `skills/noko-hook/SKILL.md`
  - `skills/noko-instance/SKILL.md`
  - `skills/noko-environment/SKILL.md`
  - `skills/noko-model/SKILL.md`
  - `skills/noko-provider/SKILL.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `[]`

## 1. Intent & Repository Context

Author all 10 Services-family and 2 Catalog-family per-command Agent Skills (`skills/noko-<command>/SKILL.md`, 12 files total) matching the live post-`D39` CLI parsers and `design-docs/specs/design-cli-skills.md` (including explicit coverage of all 13 shared routes on both `graphql` and `gql`). Sibling Wave 1 plans own the other 31 skill files; Wave 2 (`cli-skills-05`) embeds all 43 files via `include_str!`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any Rust source files, tests, `docs/`, `testdata/`, `.gitleaks.toml`, `testdata/audit/signoff.toml`, or `skills/` files owned by sibling plans.
- Do NOT omit any of the 5 shared manager routes from `skills/noko-gql/SKILL.md` (`CLI-SKILL-REVIEW-02`).
- Do NOT use emojis or prohibited terms (`gateway`, `riela`, `addon`, `kaiba`, `monja`, case-insensitive) anywhere in any `SKILL.md`.
- Do NOT document retired `serve pairing`, `--remote`, `--bot`, or removed `D39` path override flags as supported usage.

## 3. Target Files, Exact Schema & Authoritative Sources

Format contract: valid UTF-8, LF only, single trailing `\n`, YAML frontmatter on line 1 (`name: noko-<command>` and single-line `description`), followed by `# noko <command>`, post-`D39` usage, subcommands/options, examples, exit codes, and `--skill` / config-admission notes.

Derive exact subcommands, operands, options, defaults, and exit codes from live parsers + `crates/core/noko-surface/src/catalog_rows.rs` + `src/cli/positional_help.rs`:

1. `skills/noko-plugin/SKILL.md`: derive from `src/commands/plugin.rs` and `src/commands/plugin/*.rs` (`search`, `download`, `install`, `uninstall`, `update`, `link`, `unlink`, `trust`, `enable`, `disable`, `list`, `config-dir`, `config {show,deny,allow,set-auto-install,set-sandbox,set-egress}`, `action`, `exec` including `--` operand passthrough, `log`; note `D39` single `config.toml` and `D23`/`D24` sandbox defaults).
2. `skills/noko-serve/SKILL.md`: derive from `src/commands/services/serve.rs` (daemon host mode + one-shot probes `status`, `health`, `overview`, `graphql`; explicitly omit retired `pairing`).
3. `skills/noko-tui/SKILL.md`: derive from `src/commands/tui.rs` (terminal workspace attaching to `serve` or embedded local host).
4. `skills/noko-graphql/SKILL.md`: derive from `src/commands/services/graphql.rs` and `src/commands/services/graphql/{manager,schema,session}.rs` — document ALL **13** routes:
   - 8 core/session routes: `schema`, `execute`, `document`, `session`, `inspect-session`, `workflow-session`, `session-health`, `session-progress`.
   - 5 manager/communication routes: `manager-session`, `send-manager-message` (note `--message` accepts literal dash-prefixed text), `replay-communication`, `retry-communication-delivery`, `retry-communication`.
5. `skills/noko-gql/SKILL.md`: distinct file (`name: noko-gql`) for the `TopLevel::Gql` short alias. MUST explicitly identify ALL **13** routes shared with `noko graphql` (all 8 core/session routes AND all 5 manager/communication routes: `manager-session`, `send-manager-message`, `replay-communication`, `retry-communication-delivery`, `retry-communication`), explain shared parser/behavior, provide concise `noko gql` examples, and cross-reference `noko graphql --skill` for extended shared option/exit-code details.
6. `skills/noko-events/SKILL.md`: derive from `src/commands/services/events.rs` (`emit`, `list`, `replay`, `replies`, `validate`, `serve`, `schedules {list,inspect,cancel}`; note `paths.event_root` in `config.toml`, no `--event-root`).
7. `skills/noko-routine/SKILL.md`: derive from `src/commands/services/routine.rs` (`create`, `list`, `inspect`, `complete`, `delete`, `set-overlap-policy`, JSON output/error semantics).
8. `skills/noko-hook/SKILL.md`: derive from `src/commands/hook.rs` (`claude`, `codex`, `cursor`, `gemini`, `--dry-run`, file/stdin capture).
9. `skills/noko-instance/SKILL.md`: derive from `src/commands/services/instance.rs` (`create`, `list`, `show`, `update`, `remove`, `run`, `cancel`, `reload`, `executions`, `--server`).
10. `skills/noko-environment/SKILL.md`: derive from `src/commands/services/environment.rs` (`status`, `reload`, `--server`).
11. `skills/noko-model/SKILL.md`: derive from `src/commands/catalog.rs` (`list`, `show`).
12. `skills/noko-provider/SKILL.md`: derive from `src/commands/catalog.rs` (`list`, `show`, `add`, `update`, `remove`, `refresh`, `save`).

## 4. Key Pitfalls & What Not To Do

- Do NOT miss `manager-session`, `send-manager-message`, `replay-communication`, `retry-communication-delivery`, or `retry-communication` in `skills/noko-gql/SKILL.md` — `tests/cli_skill_option.rs` will assert all 5 route names appear in `noko gql --skill` output.
- Do NOT miss `hook gemini`, `model show`, or `provider save` (all supported live in `src/commands/`).
- Do NOT document removed `D39` flags (`--event-root`, `--session-store`, `--runtime-environment-file`) or legacy `~/.noko/config.toml` as user config path (user config is `~/.config/noko/config.toml` under `D39`).
- Never use `addon` in `skills/noko-plugin/SKILL.md` or `gateway`/`riela` anywhere.

## 5. Verification Commands & Expected Evidence

```sh
python3 -B -c '
import pathlib, re
expected = [
  "noko-plugin", "noko-serve", "noko-tui", "noko-graphql", "noko-gql", "noko-events",
  "noko-routine", "noko-hook", "noko-instance", "noko-environment", "noko-model", "noko-provider",
]
banned = ["gateway", "riela", "addon", "kaiba", "monja"]
mgr = ["manager-session", "send-manager-message", "replay-communication", "retry-communication-delivery", "retry-communication"]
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
    if name in ("noko-graphql", "noko-gql"):
        for route in mgr:
            assert route in text, f"missing {route} in {p}"
print("OK", len(expected))
'
```

Expected: exits `0`, prints `OK 12`. Also verify `git -c core.fsmonitor=false diff --check` exits `0`.

## 6. Completion Criteria

- [x] All 12 owned `SKILL.md` files created with valid YAML frontmatter, LF endings, single trailing `\n`, zero emojis, and zero prohibited terms.
- [x] Both `skills/noko-graphql/SKILL.md` and `skills/noko-gql/SKILL.md` explicitly cover all 13 shared routes (including all 5 manager routes).
- [x] All 12 skills accurately reflect post-`D39` live parsers (`src/commands/`).
- [x] Verification Python check and `git diff --check` exit `0`.

## 7. Progress Log

- Plan created: 2026-12-13 (Status: `Ready`).

- 2026-12-13: Authored the 12 assigned skills against the live parsers, including all 13 routes for both GraphQL names. The plan Python check and `git diff --check` passed on the shared working tree. Formal review and downstream integration remain pending.

- 2026-12-13: Addressed adversarial finding CLI-SKILLS-02-PLUGIN-SCOPE-POSITION by correcting plugin operation ordering and the exec command synopsis and options. Fresh static verification follows in plan-local evidence; independent re-review remains pending.
