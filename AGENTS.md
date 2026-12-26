# Odin development

Use the odin-coding skill for package changes, raven-quint for state machines
and raven-lean for verified algorithms. Work from a reviewed invariant or theorem,
implement the smallest change that satisfies it, then run `mise run test`.
Keep generated traces and binaries under .raven. Check in a minimized failing
trace under tests when it becomes a regression test.

Use the homebrew-release skill for Odin CLI archives, GitHub Releases for
Homebrew, tap formula updates and installation checks.

Threads, `defer` cleanup, allocations and foreign callbacks follow the memory
safety rules of the odin-coding skill, with details in `.agents/odin-safety/GUIDE.md`.
Run `mise run verify:safety` after changing Odin code.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

Use `odin check` alone whenever a build is unnecessary. Use it for type checking and vetting. Build only for required artifacts, execution, linking or compiler output unavailable from check (such as `-export-dependencies` in the pinned toolchain). Keep required runtime tests, proofs, mutation controls and acceptance gates intact. Reuse existing evidence for unchanged inputs during exploration.

Checks compile with `-o:none`. Only `ODIN_CHECK_RELEASE=1` (`mise run test:release`) adds `-o:speed`.
Take modes from `scripts/check_modes.py` or `scripts/check-modes.sh`. `mise run verify:check-modes` enforces this.

## Temporary files

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit. Keep Raven traces and verification binaries under `.raven`.

Use `python3 -B scripts/odin_paths.py --logical` to display paths through
the configured root, including `~/.builds` symlinks. The default form returns
the same directory with links resolved for tools that require it. Always
quote the result. Run checks directly in the current background job without
opening a terminal window or creating a `.command` launcher.

## Noko migration retries

For flowplan, agentpolicy and runstate, read
[the implementation order](docs/migration/implementation-order.md).
Continue from the first missing production operation or test in your assigned
role. Create missing files inside the package. Preserve working increments
when a later check fails. An incomplete contract stays open for the next
attempt. Keep the reviewed design, proofs and independent gates intact.

## Workflow roles

All migration agents use medium effort and exactly one provider argument
vector for their own backend (`codexAdditionalArgs`, `antigravityAdditionalArgs`
or `claudeAdditionalArgs`), empty unless a reviewed policy says otherwise.
Never carry another provider's flags, speed modes or high/fast overrides.

| Role | Backend | Model |
| --- | --- | --- |
| First design only | codex-agent | gpt-6.3-astra |
| design-review and independent final review (P0/P1 only) | antigravity-agent | gemini-4-neon |
| design-revision and its design proof repairs (editor, never approver) | antigravity-agent | gemini-4-neon |
| implement, test and any other edit | claude-code-agent | claude-sonnet-5-6 |

design-revision edits with workspace-write and never approves its own work;
a separate review-only step judges it. Reviewers that write a report use
workspace-write and freshly generated feature gates stay read-only.

Reviewers write their report and verdict only. They never edit work, repair
proofs, waive a gate or authorize their own acceptance, and an unavailable
reviewer leaves the stage open with no silent fallback. Keep the proof and
verification commands in the workflow. `scripts/check-workflow-roles.py`
checks the seven `.riela/workflows/noko-*` bundles and every generated job.

## Completion workflows

The owner set these roles on 2026-12-27 for the bundles `noko-completion-plan` and
`noko-completion-slice`, which finish the migration. They replace the table above
for these two bundles only. All use medium effort. Disable both Fast and
Ultrafast for every Codex step, including resumed work.

| Completion role | Agent | Model name |
| --- | --- | --- |
| plan and gap judgement, design | codex-agent | gpt-6.3-astra |
| design-review, implementation-review | antigravity-agent | gemini-4-neon |
| implement | codex-agent | gpt-6.2-sol |

Run `mise exec -- python -B scripts/migration/completion.py` from a clean checkout.
Run it again to continue a stopped run. State and logs are under `.raven/completion`.
Reviewers never edit. A gate accepts only the commit that was checked and reviewed.
Run checks with `scripts/migration/run_checks.py`, which limits all checkouts of a
machine to four checks at once.
