# Implementation Plan: CLI-SKILLS-03 Maintenance, Config, and Security Command Family Agent Skills

- **Plan ID**: `cli-skills-03-maintenance-config-security`
- **Status**: `Completed`
- **Wave**: `1`
- **Depends On**: `[]`
- **Design References**:
  - `design-docs/specs/design-cli-skills.md` (§2, §3)
  - `design-docs/specs/design-config-db-workflows.md` (§2, §3)
  - `design-docs/specs/command.md` (§1.1, §2, §3, §4)
- **Write Paths**:
  - `skills/noko-config/SKILL.md`
  - `skills/noko-memory/SKILL.md`
  - `skills/noko-cache/SKILL.md`
  - `skills/noko-doctor/SKILL.md`
  - `skills/noko-storage/SKILL.md`
  - `skills/noko-gc/SKILL.md`
  - `skills/noko-setup/SKILL.md`
  - `skills/noko-voice/SKILL.md`
  - `skills/noko-auth/SKILL.md`
  - `skills/noko-sandbox/SKILL.md`
  - `skills/noko-version/SKILL.md`
- **Shared Paths**: `[]`
- **Artifact Roots**: `[]`

## 1. Intent & Repository Context

Author all 8 Maintenance & Config family skills and 3 Security & Metadata family skills (`skills/noko-<command>/SKILL.md`, 11 files total) matching the live post-`D39` CLI parsers (`src/commands/`). Sibling Wave 1 plans author the remaining 32 skills; Wave 2 (`cli-skills-05`) embeds all 43 files via `include_str!`.

## 2. Non-Goals & Forbidden Changes

- Do NOT modify any Rust source files, tests, `docs/`, `testdata/`, `.gitleaks.toml`, `testdata/audit/signoff.toml`, or `skills/` files owned by sibling plans.
- Do NOT use emojis or prohibited terms (`gateway`, `riela`, `addon`, `kaiba`, `monja`, case-insensitive) anywhere in any `SKILL.md`.
- Do NOT document removed `D39` per-command path flags (`--session-store`, `--artifact-root`, etc.) or removed env vars (`NOKO_WEB_AUTH_ROOT`, `NOKO_VOICE_HELPER_PATH`, `NOKO_DEFAULT_CONTAINER_*`, etc.) as supported usage.

## 3. Target Files, Exact Schema & Authoritative Sources

Format contract: valid UTF-8, LF only, single trailing `\n`, YAML frontmatter on line 1 (`name: noko-<command>` and single-line `description`), followed by `# noko <command>`, post-`D39` usage, subcommands/options, examples, exit codes, and `--skill` / config-admission notes.

Derive exact subcommands, operands, options, defaults, and exit codes from live parsers + `crates/core/noko-surface/src/catalog_rows.rs` + `src/cli/positional_help.rs`:

1. `skills/noko-config/SKILL.md`: derive from `src/commands/config.rs` and `src/composition/config.rs` (`path`, `show [--effective] [--output toml|json]`, `init [--force]`, `validate`, `set <key> <value>` with the exact 10 allowlisted dotted keys, `""` clearing optional overrides, `0600` private permissions, Stage A exit `2` vs Stage B `Invalid` handling).
2. `skills/noko-memory/SKILL.md`: derive from `src/commands/maintenance.rs` and `src/commands/maintenance/memory*`.
3. `skills/noko-cache/SKILL.md`: derive from `src/commands/maintenance.rs` and `src/commands/maintenance/cache*` (`configure`, `put`, `get`, `keys`, `protect`, `reconcile`, `maintain`, `delete`, `prune`).
4. `skills/noko-doctor/SKILL.md`: derive from `src/commands/maintenance.rs` and `src/commands/maintenance/doctor*` (`doctor`, `doctor storage`).
5. `skills/noko-storage/SKILL.md`: derive from `src/commands/maintenance.rs` and `src/commands/maintenance/storage*` (`compact`, `container`, etc.).
6. `skills/noko-gc/SKILL.md`: derive from `src/commands/maintenance.rs` and `src/commands/maintenance/gc*` (note single configured DB/artifact store from `config.toml`, `--dry-run`, no `--session-store`, exit codes `0`/`1`/`2`).
7. `skills/noko-setup/SKILL.md`: derive from `src/commands/sandbox.rs` (`setup container [--dry-run | --print-script | --yes | --open-installer]`).
8. `skills/noko-voice/SKILL.md`: derive from `src/commands/voice.rs` (note `tools.voice_helper_path` in `config.toml`, `--threshold-db` negative float option).
9. `skills/noko-auth/SKILL.md`: derive from `src/commands/security.rs` (`invite <name>`, `users [--output text|json]`, `revoke-user <name>`, `revoke-key <credential-id>`; note `paths.web_auth_root` in `config.toml`).
10. `skills/noko-sandbox/SKILL.md`: derive from `src/commands/sandbox.rs` AND `src/commands/sandbox/run.rs` (`sandbox container {list|register|remove|default|show}` AND `sandbox run [options] -- <exe> [args]`, noting `sandbox.default_container` in `config.toml`, exit `125` `ContainerGuard`, and `--` operand separator).
11. `skills/noko-version/SKILL.md`: derive from `src/commands/security.rs` and `src/cli/mod.rs` (`noko version`, equivalent to `--version`/`-V`, bypasses Stage B config admission, exit `0`/`2`).

## 4. Key Pitfalls & What Not To Do

- In `skills/noko-sandbox/SKILL.md`, cover BOTH `sandbox container ...` AND `sandbox run ... -- <exe> [args]` (including exit code `125` on unavailable backend / container guard failure).
- In `skills/noko-config/SKILL.md`, list the exact 10 allowlisted dotted keys from `src/composition/config.rs` and accurately state exit codes (`0`, `1` for invalid config in `validate`/`show`/`init`/`set`, `2` for usage or Stage A locator error).
- In `skills/noko-gc/SKILL.md`, never document multi-store `--session-store` (removed in `D39`).

## 5. Verification Commands & Expected Evidence

```sh
python3 -B -c '
import pathlib, re
expected = [
  "noko-config", "noko-memory", "noko-cache", "noko-doctor", "noko-storage",
  "noko-gc", "noko-setup", "noko-voice", "noko-auth", "noko-sandbox", "noko-version",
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

Expected: exits `0`, prints `OK 11`. Also verify `git -c core.fsmonitor=false diff --check` exits `0`.

## 6. Completion Criteria

- [x] All 11 owned `SKILL.md` files created with valid YAML frontmatter, LF endings, single trailing `\n`, zero emojis, and zero prohibited terms.
- [x] `skills/noko-config/SKILL.md` accurately documents all 5 subcommands, 10 allowlisted keys, and Stage A/B exit codes.
- [x] `skills/noko-sandbox/SKILL.md` covers both `sandbox container` and `sandbox run` (with exit `125`).
- [x] Verification Python check and `git diff --check` exit `0`.

## 7. Progress Log

- Plan created: 2026-12-13 (Status: `Ready`).

- 2026-12-13: Authored the 11 assigned skills against live parsers; hygiene check reported OK 11 and diff check passed. Formal review, embedding, and integration are downstream.
