# Odin development

Use the odin-coding skill for package changes, raven-quint for state machines
and raven-lean for verified algorithms. Work from a reviewed invariant or theorem,
implement the smallest change that satisfies it, then run `mise run test`.
Keep generated traces and binaries under .raven. Check in a minimized failing
trace under tests when it becomes a regression test.

Use the homebrew-release skill for Odin CLI archives, GitHub Releases for
Homebrew, tap formula updates and installation checks.

For Odin package boundaries and dependency checks, use the
[odin-package-design skill](.agents/skills/odin-package-design/SKILL.md).

## Temporary files

Resolve `root=$(python3 -B scripts/odin_paths.py)` before changing HOME.
This creates `$ODIN_BUILD_ROOT/<checkout>-<hash>`, where ODIN_BUILD_ROOT
defaults to `$HOME/.builds/odin`. The hash is the first 12 hexadecimal digits
of SHA-256 of the canonical absolute checkout path. Never hardcode a checkout
name in the build root. For isolated runs use `mktemp -d "$root/run.XXXXXXXX"`.
Point TMPDIR, TMP and TEMP at that private run directory and clean up only
that run on exit. Keep Raven traces and verification binaries under `.raven`.

## Noko migration retries

For flowplan, agentpolicy and runstate, read
[the implementation order](docs/migration/implementation-order.md).
Continue from the first missing production operation or test in your assigned
role. Create missing files inside the package. Preserve working increments
when a later check fails. An incomplete contract stays open for the next
attempt. Keep the reviewed design, proofs and independent gates intact.

## Codex defaults

Use medium reasoning effort for Codex workers. For migration workflows use
Astra 6.3 for design, Sol 6.2 for both independent reviews and Terra 6.1
for implementation and tests. Keep the proof and verification commands in
the workflow. The Noko worker sends medium effort for Codex turns only.
